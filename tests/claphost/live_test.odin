package claphost_tests

import c "../../src/claphost"
import h "../../src/pluginhost"
import v "../../src/vst3host"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

// Exercise both native ABIs against the same clock and exact samples, with
// allocation forbidden during every block (including rejected changes).
@(private)
block :: proc(
	p: ^h.Instance,
	output: [2][]f32,
	at: int,
	events: []h.Event = nil,
	settings: []h.Setting = nil,
	input: [2][]f32 = {},
	tempo: f64 = 123,
) -> bool {
	context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
	return h.process_live(p, input, output, events, settings, at, tempo)
}

@(private)
instrument :: proc(t: ^testing.T, kind, path, id: string) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, err := h.open(kind, path, id, live = true)
	if !testing.expect_value(t, err, "") {return}
	defer h.close(p)
	testing.expect(t, p.info.has_note_input && !p.info.has_audio_input)
	testing.expect(t, h.prepare_live(p, 48000, 0, nil) != "")
	testing.expect(t, h.prepare_live(p, 48000, 256, {{999, 1}}) != "")
	if !testing.expect_value(t, h.prepare_live(p, 48000, 256, {{10, 0.875}}), "") {return}
	testing.expect(t, h.prepare_live(p, 48000, 256, nil) != "")

	samples: [2][257]f32
	out := [2][]f32{samples[0][:128], samples[1][:128]}
	start := 96000
	// Reject malformed packets before advancing the plug-in's clock.
	testing.expect(t, !block(p, out, -1))
	testing.expect(t, !block(p, out, max(int)))
	testing.expect(t, !block(p, out, start, tempo = math.nan_f64()))
	testing.expect(t, !block(p, out, start, input = out))
	testing.expect(t, !block(p, {out[0], out[0]}, start))
	testing.expect(t, !block(p, {samples[0][:], samples[1][:]}, start))
	testing.expect_value(
		t,
		h.live_error_message(p.live_error),
		"Invalid live audio buffers or timing",
	)
	testing.expect(t, !block(p, out, start, settings = {{10, 0.2}, {10, 0.4}}))
	testing.expect_value(t, p.live_error, h.Live_Error.Bad_Parameter)
	for change in ([]h.Setting{{999, 0}, {10, -1}, {10, 2}, {10, math.nan_f64()}}) {
		testing.expect(t, !block(p, out, start, settings = {change}))
		testing.expect_value(t, p.live_error, h.Live_Error.Bad_Parameter)
	}
	for event in ([]h.Event{{offset = 128}, {note_id = 256}, {key = 128}, {velocity = 128}}) {
		testing.expect(t, !block(p, out, start, {event}))
	}
	testing.expect(t, !block(p, out, start, {{offset = 1, key = 60, velocity = 127}, {key = 60}}))
	full: [512]h.Event
	testing.expect(t, !block(p, out, start, full[:], {{10, 1}}))
	testing.expect_value(t, h.live_error_message(p.live_error), "Invalid live instrument events")

	// The first live edit replaces the prepared queue entry with the same
	// ID. Sustain across unequal block sizes, then release and retrigger.
	testing.expect(
		t,
		block(
			p,
			out,
			start,
			{
				{offset = 3, note_id = 7, key = 60, velocity = 127},
				{offset = 127, note_id = 8, key = 64, velocity = 127},
			},
			{{10, 0.25}},
		),
	)
	testing.expect_value(t, h.live_error_message(p.live_error), "")
	for left, i in out[0] {
		want: f32 = 0 if i < 3 else 0.25 if i < 127 else 0.5
		testing.expect_value(t, left, want)
		testing.expect_value(t, out[1][i], -want / 2)
	}
	testing.expect(t, !block(p, out, start))
	out = {samples[0][:256], samples[1][:256]}
	testing.expect(t, block(p, out, start + 128, settings = {{10, 0.125}}))
	testing.expect_value(t, out[0][0], f32(0.25))
	testing.expect_value(t, out[0][255], f32(0.25))
	out = {samples[0][:7], samples[1][:7]}
	testing.expect(
		t,
		block(
			p,
			out,
			start + 384,
			{
				{note_id = 7, key = 60},
				{note_id = 9, key = 60, velocity = 127},
				{offset = 2, note_id = 8, key = 64},
				{offset = 6, note_id = 9, key = 60},
			},
		),
	)
	for x, i in out[0] {
		want: f32 = 0.25 if i < 2 else 0.125 if i < 6 else 0
		testing.expect_value(t, x, want)
	}
	out = {samples[0][:1], samples[1][:1]}
	testing.expect(t, block(p, out, start + 391, tempo = 106))
	testing.expect_value(t, out[0][0], f32(0))

	controller_blocks(t, p, start + 392)
	controller_child(t, kind, path, id)
	if id != "dev.sig.test.midi" {controller_child(t, kind, path, id, true)}
	// A restart or structural rescan invalidates the prepared instance.
	message := "VST3 configuration changed. Reopen the plug-in."
	if kind == "clap" {
		host := &p.clap_instance.clap_host
		if id == "dev.sig.test.midi" {
			params := (^c.Host_Params)(host.get_extension(host, c.EXT_PARAMS))
			if !testing.expect(t, params != nil) {return}
			params.rescan(host, c.PARAM_RESCAN_ALL)
			message = "CLAP parameter definitions changed. Reopen the plug-in."
		} else {
			host.request_restart(host)
			message = "CLAP plug-in requested a restart. Reopen the plug-in."
		}
	} else {
		handler := &p.vst_instance.handler
		table := (^v.Handler_VTable)(handler.table)
		_ = table.restart(handler, 1 << 1)
	}
	testing.expect(t, !block(p, out, start + 648))
	testing.expect_value(t, h.live_error_message(p.live_error), message)
	testing.expect(t, !block(p, out, start + 648))
	testing.expect_value(t, h.live_error_message(p.live_error), message)
}

@(private)
effect :: proc(t: ^testing.T, kind, path, id: string, expect_nan := false) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, err := h.open(kind, path, id, live = true)
	if !testing.expect_value(t, err, "") {return}
	defer h.close(p)
	testing.expect_value(t, p.info.parameters[0].value, f64(1))
	if !testing.expect_value(t, h.prepare_live(p, 48000, 128, {{1, 0.5}}), "") {return}
	dry, wet: [2][128]f32
	dry[0][1], dry[1][1] = 0.5, -0.5
	input := [2][]f32{dry[0][:], dry[1][:]}
	output := [2][]f32{wet[0][:], wet[1][:]}
	dry[0][2] = math.nan_f32()
	testing.expect(t, !block(p, output, 0, input = input))
	dry[0][2] = 0
	testing.expect(t, !block(p, input, 0, input = input))
	testing.expect(t, !block(p, output, 0, {{key = 60, velocity = 127}}, input = input))
	testing.expect(t, block(p, output, 0, input = input))
	testing.expect_value(t, wet[1][1], f32(-0.25))
	if expect_nan {
		testing.expect(t, !block(p, output, 128, input = input))
		testing.expect_value(
			t,
			h.live_error_message(p.live_error),
			"Stopped the live instrument after invalid audio (NaN or infinity).",
		)
		testing.expect_value(t, wet, [2][128]f32{})
		testing.expect(t, !block(p, output, 128, input = input))
		return
	}
	// CLAP fixture requests a main-thread callback at 1.75 and fails its
	// next process call if the callback has not been dispatched.
	gain: f64 = 1.75 if kind == "clap" else 0.75
	testing.expect(t, block(p, output, 128, settings = {{1, gain}}, input = input))
	testing.expect(t, block(p, output, 256, input = input))
	testing.expect_value(t, wet[0][1], f32(gain / 2))
	// Both effect fixtures return a native process error at this gain.
	testing.expect(t, !block(p, output, 384, settings = {{1, 0.3125}}, input = input))
	testing.expect_value(t, wet, [2][128]f32{})
	want :=
		"CLAP plug-in failed to process live audio" if kind == "clap" else "VST3 plug-in failed to process live audio"
	testing.expect_value(t, h.live_error_message(p.live_error), want)
}

// This CLAP effect exposes controls but no state extension. A final
// queued edit must survive even when there is no native blob to reload.
@(private)
controls_only_save :: proc(t: ^testing.T, path: string) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	dir, err := os.mkdir_temp("", "sig-live-save-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(dir)
	dest := fmt.aprintf("%s/test.sigstate", dir)
	id := "dev.sig.test.separate"
	dry, wet: [2][128]f32
	dry[0][1] = 1
	input := [2][]f32{dry[0][:], dry[1][:]}
	output := [2][]f32{wet[0][:], wet[1][:]}
	{
		p, why := h.open("clap", path, id, live = true)
		if !testing.expect_value(t, why, "") {return}
		defer h.close(p)
		if !testing.expect_value(t, h.prepare_live(p, 48000, 128, {{1, 0.5}}), "") {return}
		testing.expect(t, block(p, output, 0, settings = {{1, 0.25}}, input = input))
		testing.expect_value(t, wet[0][1], f32(0.25))
		if !testing.expect_value(t, h.save_live(p, {{1, 0.75}}, dest), "") {return}
		testing.expect_value(t, h.save_live(p, nil, dest), "No running instrument to save")
		testing.expect(t, !block(p, output, 128, input = input))
	}
	q, why := h.open("clap", path, id, dest, live = true)
	if !testing.expect_value(t, why, "") {return}
	defer h.close(q)
	testing.expect_value(t, q.info.state_kind, "parameters")
	testing.expect_value(t, q.info.parameters[0].value, f64(0.75))
	if !testing.expect_value(t, h.prepare_live(q, 48000, 128, nil), "") {return}
	testing.expect(t, block(q, output, 0, input = input))
	testing.expect_value(t, wet[0][1], f32(0.75))
}

@(test)
live_native_blocks :: proc(t: ^testing.T) {
	for kind in ([]string{"clap", "vst3"}) {
		fh, ok := acquire_fixture(t, kind)
		if !ok {return}
		defer release_fixture(&fh)
		id := "dev.sig.test.tone" if kind == "clap" else "BA43010274724D0EA6ED32719D412F71"
		for rate in ([?]int{44001, 44003, 44005}) {instrument_delay(t, kind, fh.path, id, rate)}
		if kind == "vst3" {instrument_delay(t, kind, fh.path, id, 44001, true)}
		if kind == "clap" {
			effect(t, kind, fh.path, "dev.sig.test.separate")
			controls_only_save(t, fh.path)
			instrument(t, kind, fh.path, "dev.sig.test.tone")
			instrument(t, kind, fh.path, "dev.sig.test.midi")
		} else {
			effect(t, kind, fh.path, "")
			effect(t, kind, fh.path, "BA43010574724D0EA6ED32719D412F71", true)
			instrument(t, kind, fh.path, "BA43010274724D0EA6ED32719D412F71")
		}
	}
}

// Delay is discovered on first process, after activation. Keep the first
// note at its exact input offset plus delay. Never replay performed input.
@(private)
instrument_delay :: proc(t: ^testing.T, kind, path, id: string, rate: int, immediate := false) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, err := h.open(kind, path, id, live = true)
	if !testing.expect_value(t, err, "") {return}
	defer h.close(p)
	if !testing.expect_value(t, h.prepare_live(p, rate, 128, {{10, 0.25}}), "") {return}
	testing.expect_value(t, p.latency, 0)
	data: [2][128]f32
	out := [2][]f32{data[0][:], data[1][:]}
	// Malformed meter and an unsplit loop must be rejected before DSP.
	for invalid in ([]h.Song_Time{{meter = {4, 3}}, {meter = {4, 4}, playing = true, cycle = {0, 127}}}) {
		testing.expect_value(
			t,
			h.process_instrument(p, {}, out, nil, nil, 0, 120, invalid),
			"Invalid live audio buffers or timing",
		)
	}
	notes := [?]h.Event{{offset = 17, key = 60, velocity = 127}, {offset = 19, key = 60}}
	for block_index in 0 ..< 6 {
		at := block_index * 128
		song := h.Song_Time {
			frame   = at,
			playing = true,
			meter   = {4, 4},
		}
		packet := notes[:] if block_index == 1 || immediate else nil
		why: string
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			why = h.process_instrument(p, {}, out, packet, nil, at, 120, song)
		}
		if immediate || rate == 44003 && block_index == 1 {
			msg :=
				"Instrument latency changed. Reopen the instrument." if kind == "clap" else "VST3 configuration changed. Reopen the plug-in."
			testing.expect_value(t, why, msg)
			return
		}
		if rate == 44005 {
			testing.expect_value(t, why, "Instrument delay exceeds ten seconds")
			return
		}
		if !testing.expect_value(t, why, "") {return}
		testing.expect_value(t, p.latency, 512 if rate == 44001 else 0)
		for value, i in out[0] {
			want: f32 = 0.25 if at + i >= 657 && at + i < 659 else 0
			if !testing.expect_value(t, value, want) {return}
		}
	}
}
