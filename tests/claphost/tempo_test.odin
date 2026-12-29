package claphost_tests

import "../../src/files"
import "../../src/model"
import m "../../src/monitor"
import h "../../src/pluginhost"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

@(test)
tempo_instrument_clock :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	raw := [3][2]u32{{3, 60000}, {7, 150000}, {5280, 120000}}
	c, ok := h.instrument_clock(120000, raw[:])
	if !testing.expect(t, ok) {return}
	raw[0] = {7, 120000}
	_, bad_tick := h.instrument_clock(120000, raw[:])
	raw[0] = {3, max(u32)}
	_, bad_tempo := h.instrument_clock(120000, raw[:])
	testing.expect(t, !bad_tick && !bad_tempo && model.valid_clock(c))
	for sample in ([3]int{75, 275, 105735}) {
		testing.expect_value(t, h.tempo_span(c, sample - 1, 48000, 128), 1)
		testing.expect_value(t, h.tempo_span(c, sample, 48000, 128), 128)
	}
	changes := [][2]u32 {
		{3, 9 << 16 | 16},
		{4, 15 << 16 | 4},
		{7, 13 << 16 | 16},
		{5280, 9 << 16 | 8},
	}
	grid, valid := h.instrument_meters({13, 8}, changes)
	if !testing.expect(t, valid) {return}
	changes[0] = {4, 9 << 16 | 16}
	_, repeated := h.instrument_meters({13, 8}, changes)
	changes[0] = {3, 9 << 16 | 3}
	_, malformed := h.instrument_meters({13, 8}, changes)
	testing.expect(t, !repeated && !malformed && model.valid_meters(grid))
	for sample in ([?]int{75, 125, 275, 62675, 105735, 213735}) {
		testing.expect_value(t, h.tempo_span(c, sample - 1, 48000, 128, grid), 1)
	}
	testing.expect_value(t, h.tempo_span(c, 75, 48000, 128, grid), 50)
	// At 400 BPM and 8 kHz, a tick spans 5/4 frames. An entire map
	// of one-tick pickups must progress by one or two frames per call.
	dense := make([][2]u32, model.MAX_METER_POINTS + 1)
	for &point, i in dense {point = {u32(i + 1), u32(3 + i % 2) << 16 | 4}}
	_, overflow := h.instrument_meters({4, 4}, dense)
	testing.expect(t, !overflow)
	tiny, accepted := h.instrument_meters({4, 4}, dense[:model.MAX_METER_POINTS])
	if !testing.expect(t, accepted) {return}
	frame := 0
	for i in 1 ..= model.MAX_METER_POINTS {
		frame += h.tempo_span({base_milli = 400000}, frame, 8000, 1024, tiny)
		if !testing.expect_value(t, frame, (5 * i + 2) / 4) {return}
	}
}

// A live child receives the map once. The tempo change hits the same
// frame as CC1. The loop and change then recur mid-block. No device I/O.
@(private = "file")
tempo_child :: proc(
	t: ^testing.T,
	root, kind, path, id: string,
	bar_loop := false,
	mixed := false,
) {
	cli, ok := os.lookup_env("SIG_LISTEN_TEST_CLI", context.allocator)
	if !ok || cli == "" {return}
	meters: [][2]u32
	if mixed {meters = {{3, 9 << 16 | 16}, {4, 15 << 16 | 4}, {7, 13 << 16 | 16}, {5280, 9 << 16 | 8}}}
	region, created := m.create(
		128,
		120000,
		{{10, 0.25}},
		meter = {13 if mixed else 11, 8},
		meters = meters,
		tempos = {{3, 60000}, {7, 150000}, {5280, 120000}},
	)
	if !testing.expect(t, created) {return}
	defer m.close(&region)
	p := region.page
	port: m.Port
	m.connect(&port, p)
	if bar_loop {
		// Jump from 150 to 60 BPM on the mod-wheel sample. Both ends are
		// tempo points. The 120 BPM bar on the right is outside the loop.
		m.publish_motion(p, 0, {105687, 75, 105735, true, true})
	} else {
		m.publish_motion(p, 0, {27, 25, 208, true, true})
	}
	m.midi(&port, 0x7f3c9f, 100)
	m.midi(&port, 0x7f01bf, 101)
	m.midi(&port, 0x003c8f, 102)
	stage := fmt.aprintf("%s/unused.sigstate", root)
	child, err := os.process_start(
		{command = {cli, "_instrument", m.name(&region), kind, path, id, stage}},
	)
	if !testing.expect(t, err == nil) {return}
	start := time.tick_now()
	for sync.atomic_load(&p.phase) == .Opening && time.tick_since(start) < 5 * time.Second {
		sync.atomic_add(&p.heart, 1)
		time.sleep(time.Millisecond)
	}
	sync.atomic_store(&p.stop, true)
	state, result := os.process_wait(child, 2 * time.Second)
	if result != nil {
		_ = os.process_kill(child)
		_, _ = os.process_wait(child, 2 * time.Second)
	}
	if !testing.expect(t, result == nil && state.success && p.write == 256) {return}
	for x, i in p.samples[:256] {
		want: f32 = 0.25 if i < 48 else 1 if i < 96 else 0
		if !testing.expect_value(t, x[0], want) {return}
	}
}

@(private = "file")
tempo_rehearsal :: proc(t: ^testing.T, root, kind, path, id: string, mixed := false) {
	p := model.Project {
		name         = "Song",
		meter        = {11, 8},
		tempo_milli  = 120000,
		tempo_points = {
			{tick = 3, tempo_milli = 60000},
			{tick = 7, tempo_milli = 150000},
			{tick = 5280, tempo_milli = 120000},
		},
		tracks       = {{id = "lead", name = "Lead"}},
		samples      = {{id = "m", kind = model.SOUND_MIDI, name = "MIDI"}},
		patterns     = {
			{
				"p",
				"Pattern",
				20,
				{{"a", "m", 3, 60, 127, 1, ""}},
				{{"hold", "sustain", "before", 3, 127}, {"up", "sustain", "before", 7, 0}},
			},
		},
		clips        = {{"c", "lead", "p", 0, false}},
	}
	if mixed {
		p.meter = {13, 8}
		p.meter_points = {{3, 9, 16, 0}, {4, 15, 4, 0}, {7, 13, 16, 0}, {5280, 9, 8, 0}}
		testing.expect(t, model.index_meters(model.meter_map(&p)))
	}
	testing.expect(t, model.index_tempos(model.clock(&p)))
	s, issue := h.plan_rehearsal(&p, root, "lead", "m", 48000)
	if !testing.expect_value(t, issue, "") {return}
	p.tempo_points[0].tempo_milli = 0
	if mixed {p.meter_points[0].numerator = 1}
	inst, why := h.open(kind, path, id, live = true)
	if !testing.expect_value(t, why, "") {return}
	defer h.close(inst)
	problem := h.prepare_listener(s, inst, 128, {{10, 0.25}}, 1000)
	if !testing.expect_value(t, problem, "") || !testing.expect_value(t, s.frames, 535) {return}
	for at := 0; at < s.frames; {
		block: [2][]f32
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			block, problem = h.listen_block(s, nil, 1000)
		}
		if !testing.expect_value(t, problem, "") || !testing.expect(t, len(block[0]) > 0) {return}
		for x in block[0] {
			want: f32 = 0.25 if at >= 75 && at < 275 else 0
			if !testing.expect_value(t, x, want) {return}
			at += 1
		}
	}
	testing.expect_value(t, h.release_rehearsal(s), "")
}

// With an origin before the second 11/8 bar, the 150 -> 120 change
// lands exactly 60 frames into the render. Fixtures inspect every
// native call, including bar origin, phase, tempo and span boundaries.
@(test)
tempo_native_clock :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	root, err := os.mkdir_temp("", "sig-clock-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	score := fmt.aprintf("%s/notes.json", root)
	data := `{"version":3,"tempo_milli":120000,"meter":{"numerator":11,"denominator":8},"tempo_points":[{"tick":3,"tempo_milli":60000},{"tick":7,"tempo_milli":150000},{"tick":5280,"tempo_milli":120000}],"clip":"c","sample":"m","start_tick":5277,"length":10,"notes":[{"tick":3,"duration":4,"key":60,"velocity":127}]}`
	if !testing.expect(t, os.write_entire_file(score, transmute([]byte)data) == nil) {return}
	req := h.Request {
		score  = score,
		rate   = 48000,
		output = fmt.aprintf("%s/result.wav", root),
	}
	for kind in ([2]string{"clap", "vst3"}) {
		fh, ok := acquire_fixture(t, kind)
		if !ok {return}
		defer release_fixture(&fh)
		id := "dev.sig.test.tone" if kind == "clap" else "BA43010274724D0EA6ED32719D412F71"
		req.format, req.path, req.id = kind, fh.path, id
		writer: files.Writer
		defer files.discard(&writer)
		report, issue := h.stage_bounce(req, &writer)
		if !testing.expect_value(t, issue, "") {return}
		testing.expect_value(t, report.input_frames, 235)
		testing.expect(t, report.peak > 0)
		tempo_rehearsal(t, root, kind, fh.path, id)
		tempo_child(t, root, kind, fh.path, id)
		tempo_child(t, root, kind, fh.path, id, bar_loop = true)
		tempo_rehearsal(t, root, kind, fh.path, id, mixed = true)
		tempo_child(t, root, kind, fh.path, id, bar_loop = true, mixed = true)
	}
	invalid := `{"version":3,"tempo_milli":120000,"tempo_points":[{"tick":7,"tempo_milli":80000},{"tick":3,"tempo_milli":60000}]}`
	testing.expect(t, os.write_entire_file(score, transmute([]byte)invalid) == nil)
	req.path = ""
	writer: files.Writer
	defer files.discard(&writer)
	_, failure := h.stage_bounce(req, &writer)
	testing.expect_value(t, failure, "invalid score tempo map")
}
