package main

import "../../src/midiin"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import CF "core:sys/darwin/CoreFoundation"
import "core:testing"
import "core:time"

// Opt-in only. Create one short-lived private source in this process and
// connect it to a same-client input port. No destination or output
// port is opened. Never issue packets if privacy or source identity fails.
foreign import core_midi_test "system:CoreMIDI.framework"
foreign import mach_test "system:System"
foreign mach_test {
	mach_absolute_time :: proc() -> u64 ---
}
foreign core_midi_test {
	MIDIInputPortCreate :: proc(client: u32, name: CF.StringRef, read: proc "c" (_: ^Private_Packet, _: rawptr, _: rawptr), ctx: rawptr, port: ^u32) -> i32 ---
	MIDIPortConnectSource :: proc(port: u32, source: u32, ctx: rawptr) -> i32 ---
	MIDIPortDisconnectSource :: proc(port: u32, source: u32) -> i32 ---
	MIDIPortDispose :: proc(port: u32) -> i32 ---
	kMIDIPropertyPrivate: CF.StringRef
	MIDIClientCreate :: proc(name: CF.StringRef, notify, context_ptr: rawptr, out: ^u32) -> i32 ---
	MIDIClientDispose :: proc(client: u32) -> i32 ---
	MIDISourceCreate :: proc(client: u32, name: CF.StringRef, out: ^u32) -> i32 ---
	MIDIEndpointDispose :: proc(endpoint: u32) -> i32 ---
	MIDIObjectSetIntegerProperty :: proc(obj: u32, key: CF.StringRef, value: i32) -> i32 ---
	MIDIObjectGetIntegerProperty :: proc(obj: u32, key: CF.StringRef, value: ^i32) -> i32 ---
	MIDIPacketListInit :: proc(list: rawptr) -> rawptr ---
	MIDIPacketListAdd :: proc(list: rawptr, size: uint, pkt: rawptr, stamp: u64, n: uint, data: rawptr) -> rawptr ---
	MIDIReceived :: proc(source: u32, list: rawptr) -> i32 ---
}

// MIDI 1.0 MIDIPacketList uses a 4-byte packing boundary. The fixture
// submits one three-byte packet at a time, waiting for each to be consumed.
Private_Packet :: struct #packed {
	count: u32,
	stamp: u64,
	size:  u16,
	data:  [3]byte,
}

@(private = "file")
test_private_input :: proc "c" (packet: ^Private_Packet, ctx, connection: rawptr) {
	if packet.count != 1 || packet.size != 3 {return}
	msg := u32(packet.data[0]) | u32(packet.data[1]) << 8 | u32(packet.data[2]) << 16
	sync.atomic_store(&(^Test_Midi_Stream)(ctx).message, msg)
}

@(test)
coremidi_private_source :: proc(t: ^testing.T) {
	if !#config(SIG_COREMIDI_TEST, false) {return}
	name := fmt.tprintf("Sig Loop %x", mach_absolute_time())
	cf_name := CF.StringCreateWithCString(
		nil,
		strings.clone_to_cstring(name, context.temp_allocator),
		CF.StringEncoding(0x08000100),
	)
	if !testing.expect(t, cf_name != nil) {return}
	defer CF.Release(CF.TypeRef(cf_name))
	client, source: u32
	if !testing.expect_value(t, MIDIClientCreate(cf_name, nil, nil, &client), 0) {return}
	defer testing.expect_value(t, MIDIClientDispose(client), 0)
	if !testing.expect_value(t, MIDISourceCreate(client, cf_name, &source), 0) {return}
	defer testing.expect_value(t, MIDIEndpointDispose(source), 0)
	if !testing.expect_value(
		t,
		MIDIObjectSetIntegerProperty(source, kMIDIPropertyPrivate, 1),
		0,
	) {return}
	dir, err := os.mkdir_temp("", "sig-coremidi-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	// CoreMIDI hides private sources from PortMidi's separate client.
	// Supply its polling stream from our own CoreMIDI input callback.
	driver := new(midiin.Driver)
	defer free(driver)
	driver^ = test_midi_driver()
	if !testing.expect(t, midiin.set_test_driver(driver)) {return}
	defer testing.expect(t, midiin.set_test_driver(nil))
	e: Editor
	if !init_held_editor(t, &e, dir, 128, 1024) {return}
	defer close_editor(&e)
	midi_init(&e)
	dispatch(&e, {op = .MidiDevice})
	midi_action(&e, {op = .MidiDevice, delta = int(Midi_Command.Select), row = 0})
	if !testing.expect(t, e.midi.input.active, "cannot open private input") {return}
	port: u32
	if !testing.expect_value(
		t,
		MIDIInputPortCreate(
			client,
			cf_name,
			test_private_input,
			rawptr(e.midi.input.stream),
			&port,
		),
		0,
	) {return}
	defer testing.expect_value(t, MIDIPortDispose(port), 0)
	if !testing.expect_value(t, MIDIPortConnectSource(port, source, nil), 0) {return}
	defer testing.expect_value(t, MIDIPortDisconnectSource(port, source), 0)
	buf: [480][2]f32
	process(&e.rt, buf[:])
	for msg in ([2][3]u8{{0x90, 60, 87}, {0x80, 60, 0}}) {
		hidden: i32
		if !testing.expect(
			t,
			MIDIObjectGetIntegerProperty(source, kMIDIPropertyPrivate, &hidden) == 0 &&
			hidden == 1,
		) {return}
		bytes: [64]u64
		data := msg
		packet := MIDIPacketListInit(&bytes)
		next := MIDIPacketListAdd(
			&bytes,
			size_of(bytes),
			packet,
			mach_absolute_time(),
			len(data),
			&data,
		)
		if !testing.expect(t, next != nil) {return}
		before := sync.atomic_load(&e.rt.controller.event_write)
		if !testing.expect_value(t, MIDIReceived(source, &bytes), 0) {return}
		deadline := time.tick_add(time.tick_now(), time.Second)
		for before == sync.atomic_load(&e.rt.controller.event_write) &&
		    time.tick_diff(time.tick_now(), deadline) > 0 {
			time.sleep(time.Millisecond)
		}
		if !testing.expect(
			t,
			before != sync.atomic_load(&e.rt.controller.event_write),
			"private input timed out",
		) {return}
		process(&e.rt, buf[:])
		midi_tick(&e)
	}
	testing.expect(
		t,
		e.take.count == 1 && e.take.notes[0].velocity == 87 && e.take.notes[0].duration > 0,
	)
}
