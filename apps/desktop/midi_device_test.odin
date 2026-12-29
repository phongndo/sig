package main

import "../../src/midiin"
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
	midi_action(e, {op = .MidiDevice, delta = int(Midi_Command.Menu)})
	if !testing.expect(
		t,
		e.midi.menu && len(e.midi.devices) == 1 && midi_key(e, {key = s.K_RETURN}),
	) {return false}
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
}
