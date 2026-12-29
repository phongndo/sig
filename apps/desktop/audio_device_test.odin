package main

import bridge "../../src/monitor"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import ma "vendor:miniaudio"

@(test)
audio_output_offline_and_null_switch :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	defer audio_close(e)
	d := &e.outputs
	d.silent_test = true
	audio_open(e, AUDIO_OFFLINE, 76)
	testing.expect(t, !e.device && d.ctx == nil && d.frames == 256 && d.selected == -1)
	testing.expect_value(t, audio_preference(e), AUDIO_OFFLINE)
	if !testing.expect(t, audio_scan(e)) {return}
	testing.expect(t, d.ctx.backend == .null && d.count >= 2 && d.selected == -1)
	if !testing.expect(t, audio_choose(e, 0, 256), string(e.hint[:e.hint_size])) {return}
	testing.expect(t, e.device && d.selected == 0 && d.stream != nil)
	testing.expect(
		t,
		d.actual_rate == RATE && d.channels == 2 && d.actual_frames > 0 && d.periods > 0,
	)
	testing.expect(t, audio_backend(e) != "" && audio_current(e) != "")
	for frames in AUDIO_PERIODS {
		if !testing.expect(t, audio_choose(e, 1, frames)) {return}
		testing.expect(t, d.selected == 1 && d.frames == frames)
		testing.expect(
			t,
			d.stream.device.sampleRate == RATE && d.stream.device.playback.channels == 2,
		)
		testing.expect_value(t, audio_preference(e), audio_name(e, 1))
		testing.expect(t, audio_scan(e) && d.selected == 1)
	}
	old := d.stream
	transport_play(&e.rt)
	testing.expect(t, !audio_choose(e, 0, 256) && d.stream == old)
	transport_pause(&e.rt)
	testing.expect(t, !audio_choose(e, d.count, 64) && !audio_choose(e, 0, 7) && d.stream == old)
	e.browser.audition = true
	testing.expect(t, !audio_choose(e, 0, 256) && d.stream == old)
	e.browser.audition = false
	// Inject an open failure after shutdown. Restoration opens the actual
	// previous endpoint in our dedicated null-only backend.
	failed := output_switch(
		e,
		0,
		128,
		proc(e: ^Editor, index, frames: int) -> ma.result {return .NO_DEVICE},
	)
	testing.expect(t, !failed && e.device && d.selected == 1 && d.frames == 1024 && e.error)
	testing.expect(t, audio_choose(e, -1, 128) && d.stream == nil && !e.device)
	testing.expect(t, audio_scan(e) && d.selected == -1 && audio_preference(e) == AUDIO_OFFLINE)
}

@(test)
audio_output_restore_and_disconnect :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	defer audio_close(e)
	d := &e.outputs
	d.silent_test = true
	audio_open(e, "not-present", 512)
	if !testing.expect(t, e.device && d.selected == 0 && e.error) {return}
	testing.expect(t, audio_preference(e) == "" && d.frames == 512)
	event := ma.device_notification {
		pDevice = &d.stream.device,
		type    = .rerouted,
	}
	output_notice(&event)
	testing.expect(t, audio_poll(e) && !audio_poll(e))
	testing.expect(t, d.actual_rate == RATE && d.actual_frames > 0)
	event.type = .stopped
	output_notice(&event)
	testing.expect(t, audio_poll(e) && !e.device && d.selected == -1 && d.stream == nil)
	testing.expect(t, !audio_poll(e) && !transport_running(&e.rt))
	if !testing.expect(t, len(d.list) > 0) {return}
	audio_open(e, audio_name(e, 1), 128)
	testing.expect(t, d.selected == 1 && d.frames == 128 && e.device)
	audio_close(e)
	testing.expect(t, d.ctx == nil && d.list == nil)
	if !testing.expect(t, d.stream == nil) {return}
	// Never persist an arbitrary numeric index for duplicate device names.
	d.list = make([]Output_Item, 2)
	for &item in d.list {item.size = copy(item.name[:], "Identical")}
	testing.expect_value(t, output_match(d, "Identical"), -1)
	d.list[1].size = copy(d.list[1].name[:], "Other")
	testing.expect_value(t, output_match(d, "Other"), 2)
}

@(private = "file")
wait_output_midi :: proc(t: ^testing.T, e: ^Editor, notes: int) -> bool {
	before := sync.atomic_load(&e.rt.controller.clock)
	deadline := time.tick_add(time.tick_now(), time.Second)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		midi_tick(e)
		if !e.midi.awaiting_panic &&
		   e.take.count >= notes &&
		   sync.atomic_load(&e.rt.controller.clock) > before {return true}
		time.sleep(time.Millisecond)
	}
	return testing.expect(t, false, "MIDI did not reach the null output")
}

// Run inside midi_device_loopback after closing its input. PortMidi and
// its hardware-free driver have a single process-wide owner.
audio_output_loss_clears_midi :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-output-loss-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir, 128, 1024) {return}
	defer close_editor(e)
	midi_init(e)
	e.device = false
	e.outputs.silent_test = true
	audio_open(e)
	defer audio_close(e)
	if !testing.expect(t, e.device) {return}
	midi_scan(e)
	e.midi.menu = true
	midi_select(e, 0)
	input := &e.midi.input
	if !testing.expect(t, input.active) {return}
	port := (^Test_Midi_Stream)(input.stream)
	sink, data := input.sink, input.data
	note :: u32(0x90 | 60 << 8 | 100 << 16)
	sync.atomic_store(&port.message, note)
	if !wait_output_midi(t, e, 1) {return}
	testing.expect(t, e.take.notes[0].gated)
	// Device loss must join the poller, finish the recorded note and
	// retire its looping voice before another output can take ownership.
	sync.atomic_store(&e.outputs.stream.stopped, true)
	if !testing.expect(
		t,
		audio_poll(e) && !e.device && !input.active && input.worker == nil,
	) {return}
	testing.expect(t, !e.take.notes[0].gated && !e.midi.awaiting_panic && !e.midi.bound)
	testing.expect_value(t, e.rt.controller.active_voices, 0)
	// Simulate a delayed note and sustain message directly at the old
	// ingress. Reopening via preferences bypasses the manual switch path.
	sink(data, 0xb0 | 64 << 8 | 127 << 16)
	sink(data, note)
	audio_open(e)
	if !testing.expect(t, e.device) || !wait_output_midi(t, e, 1) {return}
	testing.expect(t, !input.active && e.take.count == 1)
	testing.expect(t, sync.atomic_load(&e.rt.peak[0]) == 0 && sync.atomic_load(&e.rt.peak[1]) == 0)
	e.midi.menu = true
	midi_select(e, 0)
	if !testing.expect(t, input.active) {return}
	port = (^Test_Midi_Stream)(input.stream)
	sync.atomic_store(&port.message, note)
	if !wait_output_midi(t, e, 2) {return}
	testing.expect(t, e.take.count == 2 && e.take.notes[1].gated)
	// A paused period switch keeps the port and drops events from the
	// device-open interval. No third note may leak into the take.
	if !testing.expect(t, output_switch(e, 0, 128, output_test_delay)) {return}
	if !wait_output_midi(t, e, 2) {return}
	testing.expect(t, input.active && e.take.count == 2 && !e.take.notes[1].gated)
	testing.expect(t, sync.atomic_load(&e.rt.peak[0]) == 0 && sync.atomic_load(&e.rt.peak[1]) == 0)
	testing.expect(t, audio_choose(e, -1, 128) && !input.active && !e.midi.awaiting_panic)
}

@(private = "file")
output_test_delay :: proc(e: ^Editor, index, frames: int) -> ma.result {
	port := (^Test_Midi_Stream)(e.midi.input.stream)
	before := sync.atomic_load(&e.rt.controller.event_write)
	sync.atomic_store(&port.message, 0x90 | 63 << 8 | 127 << 16)
	for _ in 0 ..< 1000 {
		if sync.atomic_load(&e.rt.controller.event_write) != before {
			return output_start(e, index, frames)
		}
		time.sleep(time.Millisecond)
	}
	return .NO_DEVICE
}

@(test)
monitor_output_periods :: proc(t: ^testing.T) {
	for p in ([][4]int{{64, 512, 48000, 512}, {256, 128, 48000, 256}, {256, 480, 48000, 512}, {512, 512, 44100, 1024}, {128, 441, 44100, 512}, {128, 512, 96000, 256}, {64, 1024, 8000, 6144}, {0, 2048, 0, 2048}}) {
		d := Audio_Devices {
			frames        = p[0],
			actual_frames = p[1],
			actual_rate   = p[2],
		}
		testing.expect_value(t, monitor_burst(&d), p[3])
	}
	// Exercise every intermediate position in a fixed callback. After
	// draining this device request, one full worker block is still ready.
	for block in AUDIO_PERIODS {
		for hz in ([]int{22050, 32000, 44100, 48000, 88200, 96000, 192000}) {
			for period in ([]int{32, 127, 128, 240, 255, 441, 480, 511, 512, 1024}) {
				d := Audio_Devices {
					frames        = block,
					actual_frames = period,
					actual_rate   = hz,
				}
				burst := monitor_burst(&d)
				need := (period * bridge.RATE + hz - 1) / hz
				for available in 0 ..< block {
					draw := 0
					for available + draw < need {draw += block}
					if draw > burst {
						testing.expectf(
							t,
							false,
							"%d engine / %d device at %d Hz",
							block,
							period,
							hz,
						)
						return
					}
				}
				testing.expect(t, burst < need + block && burst % block == 0)
			}
		}
	}
}

@(test)
monitor_output_handoff :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	job := new(Monitor_Job)
	defer free(job)
	p := new(bridge.Page)
	defer free(p)
	job.audition = true
	job.region.page = p
	p.lead = 512 + bridge.BLOCK
	e.monitor = {
		job   = job,
		ready = true,
	}
	e.outputs = {
		frames        = 512,
		actual_frames = 512,
		actual_rate   = 48000,
	}
	bridge.connect(&e.rt.audition, p)
	monitor_rerouted(e)
	testing.expect(t, e.monitor.ready && e.rt.audition.current == p && !p.stop)
	e.outputs.actual_rate = 44100
	monitor_rerouted(e)
	testing.expect(t, e.monitor.stopping && e.rt.audition.current == nil && p.stop)
	e.rt.audition.warm, e.rt.audition.last = bridge.RAMP, {0.75, 0.5}
	output_quiet(e, false)
	testing.expect(t, e.rt.audition.warm == 0 && e.rt.audition.last == {})
}
