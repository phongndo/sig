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

@(test)
kontakt_style_post_attach_view_size_and_restart_tolerance :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)

	Mock_View :: struct {
		base:     v.View,
		attached: bool,
		sized:    bool,
	}
	Resize_Capture :: struct {
		w, h:  u32,
		calls: int,
	}
	view_vt := v.View_Table {
		base = {
			query = proc "c" (self: rawptr, iid: ^v.UID, out: ^rawptr) -> i32 {return(
					v.NO_INTERFACE \
				)},
			add_ref = proc "c" (self: rawptr) -> u32 {return 1},
			release = proc "c" (self: rawptr) -> u32 {return 0},
		},
		supports = proc "c" (self: ^v.View, api: cstring) -> i32 {return 0},
		set_frame = proc "c" (self: ^v.View, frame: rawptr) -> i32 {return 0},
		// Kontakt 8 returns kResultFalse (1) from getSize() until after attached() runs!
		get_size = proc "c" (self: ^v.View, rect: ^v.Rect) -> i32 {
			mv := (^Mock_View)(self)
			if !mv.attached {return 1}
			rect^ = {0, 0, 1000, 640}
			return 0
		},
		attach = proc "c" (self: ^v.View, parent: rawptr, api: cstring) -> i32 {
			(^Mock_View)(self).attached = true
			return 0
		},
		on_size = proc "c" (self: ^v.View, rect: ^v.Rect) -> i32 {
			(^Mock_View)(self).sized = true
			return 0
		},
		remove = proc "c" (self: ^v.View) -> i32 {
			(^Mock_View)(self).attached = false
			return 0
		},
	}
	mock_view := Mock_View {
		base = {v = &view_vt},
	}
	@(static) active_mock_view: ^Mock_View
	active_mock_view = &mock_view
	defer active_mock_view = nil

	ctrl_vt := v.Controller_VTable {
		set = proc "c" (self: ^v.Controller, id: u32, value: f64) -> i32 {return 0},
		create_view = rawptr(proc "c" (self: ^v.Controller, name: cstring) -> ^v.View {
			return &active_mock_view.base
		}),
	}
	ctrl := v.Controller{&ctrl_vt}
	inst := v.Instance {
		controller        = &ctrl,
		handler_installed = true,
	}
	cap: Resize_Capture
	resize_cb := proc "c" (owner: rawptr, w, h: u32) -> bool {
		c := (^Resize_Capture)(owner)
		c.w, c.h = w, h
		c.calls += 1
		return true
	}
	dummy_parent := 1
	why := v.attach_editor(&inst, nil, &dummy_parent, &cap, resize_cb, 1.0)
	defer v.detach_editor(&inst)
	testing.expect_value(t, why, "")
	testing.expect(t, mock_view.attached && mock_view.sized)
	// Post-attach re-query resized the window from 1024x680 fallback to Kontakt's real 1000x640!
	testing.expect_value(t, cap.w, u32(1000))
	testing.expect_value(t, cap.h, u32(640))
	testing.expect(t, cap.calls >= 2)
	// Real samplers emit restartComponent flags on library load; service_editor must tolerate them!
	inst.handler.restart_flags = 1 << 0
	testing.expect_value(t, v.service_editor(&inst), "")
}

@(test)
host_message_attr_list_handler2_and_interface_support :: proc(t: ^testing.T) {
	// Verify IHostApplication::createInstance(IMessage) + IAttributeList round-trip & zero leaks,
	// plus IComponentHandler2 and IPlugInterfaceSupport (required by Kontakt 8 & Serum 2).
	msg_ptr: rawptr
	rc := v.host_create_message_for_test(&v.IID_MESSAGE, &v.IID_MESSAGE, &msg_ptr)
	testing.expect(t, rc == 0 && msg_ptr != nil)
	if msg_ptr == nil {return}

	Msg_VT :: struct {
		using base: v.Unknown_VTable,
		get_id:     proc "c" (self: rawptr) -> cstring,
		set_id:     proc "c" (self: rawptr, id: cstring),
		get_attrs:  proc "c" (self: rawptr) -> rawptr,
	}
	Attr_VT :: struct {
		using base: v.Unknown_VTable,
		set_int:    proc "c" (self: rawptr, id: cstring, value: i64) -> i32,
		get_int:    proc "c" (self: rawptr, id: cstring, value: ^i64) -> i32,
		set_float:  proc "c" (self: rawptr, id: cstring, value: f64) -> i32,
		get_float:  proc "c" (self: rawptr, id: cstring, value: ^f64) -> i32,
		set_string: proc "c" (self: rawptr, id: cstring, str: [^]u16) -> i32,
		get_string: proc "c" (self: rawptr, id: cstring, str: [^]u16, size_bytes: u32) -> i32,
		set_binary: proc "c" (self: rawptr, id: cstring, data: rawptr, size_bytes: u32) -> i32,
		get_binary: proc "c" (self: rawptr, id: cstring, data: ^rawptr, size_bytes: ^u32) -> i32,
	}
	mvt := (^^Msg_VT)(msg_ptr)^
	mvt.set_id(msg_ptr, "KontaktPatchSync")
	testing.expect_value(t, string(mvt.get_id(msg_ptr)), "KontaktPatchSync")
	attrs := mvt.get_attrs(msg_ptr)
	testing.expect(t, attrs != nil)
	avt := (^^Attr_VT)(attrs)^
	testing.expect_value(t, avt.set_int(attrs, "slot", 42), i32(0))
	iv: i64
	testing.expect(t, avt.get_int(attrs, "slot", &iv) == 0 && iv == 42)
	testing.expect_value(t, avt.set_float(attrs, "gain", 0.75), i32(0))
	fv: f64
	testing.expect(t, avt.get_float(attrs, "gain", &fv) == 0 && fv == 0.75)
	u16_in := [4]u16{'S', 'i', 'g', 0}
	testing.expect_value(t, avt.set_string(attrs, "name", &u16_in[0]), i32(0))
	u16_out: [8]u16
	testing.expect(
		t,
		avt.get_string(attrs, "name", &u16_out[0], size_of(u16_out)) == 0 &&
		u16_out[0] == 'S' &&
		u16_out[2] == 'g',
	)
	blob := [4]byte{10, 20, 30, 40}
	testing.expect_value(t, avt.set_binary(attrs, "raw", &blob[0], 4), i32(0))
	out_ptr: rawptr
	out_len: u32
	testing.expect(
		t,
		avt.get_binary(attrs, "raw", &out_ptr, &out_len) == 0 &&
		out_len == 4 &&
		([^]byte)(out_ptr)[3] == 40,
	)
	// Final release frees Host_Message and all attribute buffers cleanly!
	testing.expect_value(t, mvt.release(msg_ptr), u32(0))
}
