package vst3host_tests

import v "../../src/vst3host"
import vm "core:mem/virtual"
import "core:testing"

@(test)
layout :: proc(t: ^testing.T) {
	// Independently measured using Steinberg's 3.8.1 interfaces and clang++
	// on arm64 macOS. Offsets check the packing around pointer and f64 fields.
	testing.expect_value(t, size_of(v.Factory_Info), 452)
	testing.expect_value(t, size_of(v.Class_Info), 116)
	testing.expect_value(t, size_of(v.Bus_Info), 276)
	testing.expect_value(t, size_of(v.Parameter_Info), 792)
	testing.expect_value(t, offset_of(v.Parameter_Info, default_value), 776)
	testing.expect_value(t, size_of(v.Process_Data), 80)
	testing.expect_value(t, offset_of(v.Process_Data, input), 24)
	testing.expect_value(t, offset_of(v.Process_Data, transport), 72)
	testing.expect_value(t, size_of(v.Setup), 24)
	testing.expect_value(t, size_of(v.Audio_Bus), 24)
	testing.expect_value(t, size_of(v.Transport), 112)
	testing.expect_value(t, size_of(v.Event), 48)
	testing.expect_value(t, offset_of(v.Event, data), 24)
	testing.expect_value(t, size_of(v.Note_On), 20)
	testing.expect_value(t, size_of(v.Note_Off), 16)
	testing.expect_value(t, size_of(bool), 1)
	testing.expect_value(t, size_of(v.Factory_VTable), 7 * 8)
	testing.expect_value(t, size_of(v.Component_VTable), 14 * 8)
	testing.expect_value(t, size_of(v.Controller_VTable), 18 * 8)
	testing.expect_value(t, offset_of(v.Midi_Mapping_VTable, assignment), 3 * 8)
	testing.expect_value(t, size_of(v.Processor_VTable), 11 * 8)
}

@(test)
midi_assignment_change :: proc(t: ^testing.T) {
	inst := v.Instance {
		mode       = v.REALTIME,
		note_input = true,
	}
	testing.expect(t, !v.reopen_requested(&inst))
	inst.handler.restart_flags = 1 << 5
	testing.expect(t, v.reopen_requested(&inst))
}

@(test)
portable_ids :: proc(t: ^testing.T) {
	id := v.class_id(v.IID_COMPONENT)
	defer delete(id)
	testing.expect_value(t, id, "E831FF31F2D54301928EBBEE25697802")
	first: [8]byte
	copy(first[:], v.IID_COMPONENT[:8])
	when ODIN_OS == .Windows {
		testing.expect_value(t, first, [8]byte{0x31, 0xff, 0x31, 0xe8, 0xd5, 0xf2, 1, 0x43})
	} else {
		testing.expect_value(t, first, [8]byte{0xe8, 0x31, 0xff, 0x31, 0xf2, 0xd5, 0x43, 1})
	}
}

@(test)
reject_invalid_lifecycle :: proc(t: ^testing.T) {
	inst: v.Instance
	testing.expect(t, v.prepare(&inst, 48000, 1024, nil) != "")
	testing.expect(t, !v.process(&inst, {}, {}, nil))
	v.close(&inst)
	v.close(nil)
}

@(test)
state_stream_bounds :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	table := v.Component_VTable {
		get_state = proc "c" (self: ^v.Component, stream: ^v.Stream) -> i32 {
			io := (^v.Stream_VTable)(stream.table)
			// A plug-in ignoring stream errors must not publish a partial state.
			if io.seek(stream, max(i64), 2, nil) == 0 ||
			   io.seek(stream, -1, 0, nil) == 0 {return 2}
			data := [5]byte{1, 2, 3, 4, 5}
			if io.write(stream, &data, 4, nil) != 0 {return 2}
			actual: i32 = 1
			if io.write(stream, &data, 1, &actual) == 0 || actual != 0 {return 2}
			return 0
		},
		set_state = proc "c" (self: ^v.Component, stream: ^v.Stream) -> i32 {return 0},
	}
	c := v.Component{&table}
	inst := v.Instance {
		initialized = true,
		component   = &c,
	}
	data := [5]byte{0, 0, 0, 0, 80}
	state, saved, why := v.save_native(&inst, data[:4])
	testing.expect(t, !saved && why != "" && len(state.component) == 0)
	testing.expect_value(t, data, [5]byte{1, 2, 3, 4, 80})
}
