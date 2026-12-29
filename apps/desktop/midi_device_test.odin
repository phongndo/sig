package main

import "../../src/midiin"
import bridge "../../src/monitor"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import pm "vendor:portmidi"
import s "vendor:sdl3"

// Exercise the real PortMidi poller and both lock-free rings, replacing only
// the hardware boundary. The worker owns reads, the test posts one event at a time.
@(private)
Test_Midi_Stream :: struct {
	message:   u32,
	unplugged: bool,
}

@(private)
test_midi_driver :: proc() -> midiin.Driver {
	return {
		init = proc() -> string {return ""},
		term = proc() {},
		count_devices = proc() -> int {return 2},
		device_info = proc(id: int) -> (midiin.Device_Info, bool) {
			return {"Loopback", "Mock", id == 1}, true
		},
		open_input = proc(id: int, buffer_size: i32) -> (pm.Stream, string) {
			if id != 1 {return nil, "wrong port"}
			return pm.Stream(new(Test_Midi_Stream)), ""
		},
		set_filter = proc(stream: pm.Stream, filters: i32) -> string {return ""},
		poll = proc(stream: pm.Stream) -> int {
			port := (^Test_Midi_Stream)(stream)
			if sync.atomic_load(&port.unplugged) {return -1}
			return 1 if sync.atomic_load(&port.message) != 0 else 0
		},
		read = proc(stream: pm.Stream, buf: []pm.Event) -> int {
			port := (^Test_Midi_Stream)(stream)
			buf[0].message = pm.Message(sync.atomic_exchange(&port.message, 0))
			return 1
		},
		close_stream = proc(stream: pm.Stream) {free((^Test_Midi_Stream)(stream))},
		error_text = proc(code: int, dst: []byte) -> int {return copy(dst, "test disconnect")},
	}
}

@(private = "file")
post_midi :: proc(t: ^testing.T, e: ^Editor, status, note, value: u32) -> bool {
	input := &e.midi.input
	if !testing.expect(t, input.active && midiin.running(input)) {return false}
	write := &e.rt.controller.event_write
	if e.monitor.ready {write = &e.monitor.job.region.page.midi.write}
	before := sync.atomic_load(write)
	port := (^Test_Midi_Stream)(input.stream)
	sync.atomic_store(&port.message, status | note << 8 | value << 16)
	deadline := time.tick_add(time.tick_now(), time.Second)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		if before != sync.atomic_load(write) {return true}
		time.sleep(time.Millisecond)
	}
	return testing.expect(t, false, "MIDI worker did not deliver an event")
}

// Replace only the hardware endpoint, then drive the actual polling
// thread, isolated plug-in, mixer and callback. Sustain must outlive note-off.
@(private)
plugin_midi_loopback :: proc(t: ^testing.T, e: ^Editor, level: f32) -> bool {
	driver := new(midiin.Driver)
	defer free(driver)
	driver^ = test_midi_driver()
	if !testing.expect(t, midiin.set_test_driver(driver)) {return false}
	defer testing.expect(t, midiin.set_test_driver(nil))
	midi_init(e)
	defer midi_close(e)
	if !plugin_timed_keys(t, e) {return false}
	midi_action(e, {op = .MidiDevice, delta = int(Midi_Command.Menu)})
	if !testing.expect(
		t,
		e.midi.menu && len(e.midi.devices) == 1 && midi_key(e, {key = s.K_RETURN}),
	) {return false}
	// A newly placed take may be much larger than the playable bank
	// budget. Never decode it on the UI thread while the live route owns MIDI.
	midi_tick(e)
	if !testing.expect(t, !e.midi.bound && e.rt.controller.bound_bank == nil) {return false}
	if !post_midi(t, e, 0x93, 60, 100) {return false}
	if _, ok := plugin_test_level(t, e, level); !ok {return false}
	if !post_midi(t, e, 0xb3, 64, 127) || !post_midi(t, e, 0x83, 60, 0) {return false}
	for _ in 0 ..< 10 {
		if _, ok := plugin_test_level(t, e, level); !ok {return false}
	}
	if !post_midi(t, e, 0xb3, 64, 0) {return false}
	_, ok := plugin_test_level(t, e, 0)
	return ok && testing.expect(t, sync.atomic_load(&e.rt.controller.event_write) == 0)
}

@(test)
midi_device_loopback :: proc(t: ^testing.T) {
	driver := new(midiin.Driver)
	defer free(driver)
	driver^ = test_midi_driver()
	if !testing.expect(t, midiin.set_test_driver(driver)) {return}
	defer testing.expect(t, midiin.set_test_driver(nil))
	dir, err := os.mkdir_temp("", "sig-midi-loopback-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e: Editor
	if !init_held_editor(t, &e, dir, 128, 1024) {return}
	defer close_editor(&e)
	midi_init(&e)
	testing.expect(t, !e.midi.input.active && !e.typing)
	old := e.current
	dispatch(&e, {op = .MidiDevice})
	testing.expect(t, e.midi.menu && len(e.midi.devices) == 1)
	testing.expect(t, midi_key(&e, {key = s.K_RETURN}))
	if !testing.expect(t, e.midi.input.active && !e.midi.menu) {return}
	buf: [480][2]f32
	if !post_midi(t, &e, 0x93, 60, 57) {return}
	process(&e.rt, buf[:])
	midi_tick(&e)
	testing.expect(t, e.current == old && e.take.count == 1 && e.take.notes[0].velocity == 57)
	end_typing(&e)
	testing.expect(t, e.take.notes[0].gated)
	// The same key on another channel gets an independent gate.
	if !post_midi(t, &e, 0x94, 60, 120) || !post_midi(t, &e, 0xb3, 64, 127) {return}
	process(&e.rt, buf[:])
	if !post_midi(t, &e, 0x83, 60, 0) || !post_midi(t, &e, 0x94, 60, 0) {return}
	process(&e.rt, buf[:])
	midi_tick(&e)
	testing.expect(t, e.take.count == 2 && e.take.notes[0].gated && !e.take.notes[1].gated)
	testing.expect_value(t, e.take.notes[1].velocity, 120)
	if !post_midi(t, &e, 0xb3, 64, 0) {return}
	process(&e.rt, buf[:])
	midi_tick(&e)
	testing.expect(
		t,
		!e.take.notes[0].gated && e.take.notes[0].duration > e.take.notes[1].duration,
	)
	testing.expect(t, e.current == old)
	dispatch(&e, {op = .Keep})
	if !testing.expect(t, e.grid.pattern != nil && len(e.grid.pattern.notes) == 2) {return}
	testing.expect_value(t, e.grid.pattern.notes[0].velocity, 57)
	testing.expect_value(t, e.grid.pattern.notes[1].velocity, 120)
	testing.expect(t, e.grid.pattern.notes[0].duration > 0)
	if !post_midi(t, &e, 0x90, 64, 96) {return}
	process(&e.rt, buf[:])
	midi_tick(&e)
	midi_action(&e, {op = .MidiDevice, delta = int(Midi_Command.Panic)})
	process(&e.rt, buf[:])
	midi_tick(&e)
	testing.expect(t, e.take.count == 1 && !e.take.notes[0].gated)
	port := (^Test_Midi_Stream)(e.midi.input.stream)
	sync.atomic_store(&port.unplugged, true)
	deadline := time.tick_add(time.tick_now(), time.Second)
	for midiin.running(&e.midi.input) && time.tick_diff(time.tick_now(), deadline) > 0 {
		time.sleep(time.Millisecond)
	}
	midi_tick(&e)
	testing.expect(t, !e.midi.input.active && e.error)
	process(&e.rt, buf[:])
	midi_tick(&e)
	testing.expect(t, !e.midi.awaiting_panic)
	dispatch(&e, {op = .MidiDevice})
	midi_key(&e, {key = s.K_RETURN})
	testing.expect(t, e.midi.input.active)
	midi_reset(&e)
	testing.expect(t, !e.midi.input.active && !e.midi.menu)
	audio_output_loss_clears_midi(t)
	midi_timed_keep(t, driver)
}

// Reuse the loopback test's exclusive mock driver after joining its worker.
@(private = "file")
midi_timed_keep :: proc(t: ^testing.T, driver: ^midiin.Driver) {
	driver.read = proc(stream: pm.Stream, buf: []pm.Event) -> int {
		if sync.atomic_exchange(&(^Test_Midi_Stream)(stream).message, 0) == 0 {return 0}
		// Only the read is mocked. Sustain both notes until reset at +10 ms.
		events := [?]pm.Event {
			{0x503c90, 1000},
			{0x7f40b0, 1001},
			{0x604190, 1003},
			{0x003c80, 1004},
			{0x004180, 1006},
			{0x0079b0, 1010},
		}
		return copy(buf, events[:])
	}
	for mode in 0 ..< 2 {
		dir, err := os.mkdir_temp("", "sig-midi-take-*", context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(dir)
		defer os.remove_all(dir)
		e := new(Editor)
		defer free(e)
		if !init_held_editor(t, e, dir, 128, 1024) {return}
		defer close_editor(e)
		midi_init(e)
		defer midi_close(e)
		midi_scan(e)
		e.midi.menu = true
		midi_select(e, 0)
		if !testing.expect(t, e.midi.input.active) {return}
		out: [128][2]f32
		if mode == 1 {transport_play(&e.rt)}
		for _ in 0 ..< 18 {process(&e.rt, out[:])}
		process(&e.rt, out[:96]) // 2,400 frames, 96 ticks when playing.
		port := (^Test_Midi_Stream)(e.midi.input.stream)
		sync.atomic_store(&port.message, 1)
		deadline := time.tick_now()
		for sync.atomic_load(&e.rt.controller.event_write) != 6 {
			if time.tick_since(deadline) > time.Second {
				testing.expect(t, false, "missing timestamped messages")
				return
			}
			time.sleep(time.Millisecond)
		}
		// Delay all UI consumption until Keep take itself.
		for _ in 0 ..< 12 {process(&e.rt, out[:])}
		testing.expect_value(t, e.take.count, 0)
		keep_take(e)
		if !testing.expect(
			t,
			!e.error && e.grid.pattern != nil && len(e.grid.pattern.notes) == 2,
		) {return}
		a, b := e.grid.pattern.notes[0], e.grid.pattern.notes[1]
		testing.expect(t, a.key == 60 && a.tick == 96 * mode && a.velocity == 80)
		testing.expect(t, b.key == 65 && b.tick == 96 * mode + 5 && b.velocity == 96)
		testing.expect_value(t, a.duration, 19)
		testing.expect_value(t, b.duration, 14)
	}
}

// The isolated CLAP and VST3 fixtures output a constant for each held
// velocity. Read their raw published blocks before any mixer attenuation.
@(private = "file")
plugin_timed_keys :: proc(t: ^testing.T, e: ^Editor) -> bool {
	p := e.monitor.job.region.page
	// Only this test advances the callback. At full lead the producer
	// cannot consume a partial burst or overwrite the last published block.
	wait := proc(p: ^bridge.Page) -> bool {
		start := time.tick_now()
		for sync.atomic_load(&p.write) - sync.atomic_load(&p.read) < u32(p.lead) {
			if sync.atomic_load(&p.phase) != .Playing ||
			   time.tick_since(start) > time.Second {return false}
			time.sleep(100 * time.Microsecond)
		}
		return true
	}
	if !testing.expect(t, wait(p)) {return false}
	head := sync.atomic_load(&p.write)
	midi_sink(&e.rt, 0x323c93, 1000)
	midi_sink(&e.rt, 0x193f93, 1001)
	midi_sink(&e.rt, 0x7f40b3, 1003)
	midi_sink(&e.rt, 0x003c83, 1004)
	midi_sink(&e.rt, 0x003f83, 1005)
	midi_sink(&e.rt, 0x0079b3, 1007)
	midi_sink(&e.rt, 0x3c4093, 1009)
	midi_sink(&e.rt, 0x004083, 1010)
	out: [bridge.BLOCK][2]f32
	unit: f32
	for block in 0 ..< 4 {
		process(&e.rt, out[:])
		if !testing.expect(
			t,
			wait(p) && sync.atomic_load(&p.write) == head + bridge.BLOCK,
		) {return false}
		for i in 0 ..< bridge.BLOCK {
			at := block * bridge.BLOCK + i
			x := p.samples[(head + u32(i)) & (bridge.CAPACITY - 1)]
			if at == 0 {
				if !testing.expect(t, x.x > 0) {return false}
				unit = x.x / 50
			}
			velocity :=
				50 if at < 48 else 75 if at < 336 else 0 if at < 432 else 60 if at < 480 else 0
			if !testing.expect(
				t,
				abs(x.x - unit * f32(velocity)) < 1e-6 && x.y == -0.5 * x.x,
			) {return false}
		}
		head += bridge.BLOCK
	}
	return true
}

@(test)
midi_expression_route :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	midi_init(e)
	defer midi_close(e)
	p := new(bridge.Page)
	defer free(p)
	msgs := [3]u32{0x7f01b2, 0x7f7fe2, 0x56d2}
	// A wheel flood with no instrument must never evict a sampler note or pedal.
	midi_sink(&e.rt, 0x403c92)
	for _ in 0 ..< 2048 {
		for msg in msgs {midi_sink(&e.rt, msg)}
	}
	midi_sink(&e.rt, 0x7f40b2)
	testing.expect_value(t, e.rt.controller.event_write, 2)
	bridge.connect(&e.rt.monitor, p)
	for msg in msgs {midi_sink(&e.rt, msg)}
	bridge.connect(&e.rt.monitor, nil)
	testing.expect_value(t, p.midi.write, 3)
	testing.expect_value(t, e.rt.controller.event_write, 2)
	for msg in msgs {midi_sink(&e.rt, msg)}
	midi_sink(&e.rt, 0x003c82)
	testing.expect_value(t, p.midi.write, 3)
	testing.expect_value(t, e.rt.controller.event_write, 3)
}
