package vst3host_fixture

import v "../../../src/vst3host"
import fixture "../../pluginhost"

// Synthetic IPlugView. The processor's gain deliberately stays unchanged,
// so only the host's handling of performEdit can preserve this gesture.
Rect :: struct {
	x, y, right, bottom: i32,
}
Frame :: struct {
	using base: v.Unknown_VTable,
	resize:     proc "c" (self, view: rawptr, rect: ^Rect) -> i32,
}
View_Table :: struct {
	using base:        v.Unknown_VTable,
	supports:          proc "c" (self: rawptr, api: cstring) -> i32,
	attach:            proc "c" (self, parent: rawptr, api: cstring) -> i32,
	remove:            proc "c" (self: rawptr) -> i32,
	wheel, down, up:   rawptr,
	size, on_size:     proc "c" (self: rawptr, rect: ^Rect) -> i32,
	focus:             rawptr,
	set_frame:         proc "c" (self, f: rawptr) -> i32,
	can_resize, check: rawptr,
}
view: ^View_Table
parent_frame: rawptr
resized: bool

create_view :: proc "c" (self: ^v.Controller, name: cstring) -> rawptr {
	if string(name) != "editor" || active || seed == 0.125 {return nil}
	view = &view_table
	return &view
}

Scale_Table :: struct {
	using base: v.Unknown_VTable,
	set:        proc "c" (self: rawptr, scale: f32) -> i32,
}
scale_ready: bool
scale_object := &scale_table
scale_table := Scale_Table {
	base = UNKNOWN,
	set = proc "c" (self: rawptr, scale: f32) -> i32 {
		scale_ready = scale > 0
		return 0
	},
}

view_table := View_Table {
	base = UNKNOWN,
	supports = proc "c" (self: rawptr, api: cstring) -> i32 {
		name :=
			"NSView" when ODIN_OS ==
			.Darwin else "HWND" when ODIN_OS ==
			.Windows else "X11EmbedWindowID"
		return 0 if string(api) == name else 1
	},
	set_frame = proc "c" (self, f: rawptr) -> i32 {
		parent_frame = f
		if f != nil {
			t := (^^Frame)(f)^
			ptr: rawptr
			iid := v.uid(0x367FAF01, 0xAFA94693, 0x8D4DA2A0, 0xED0882A3)
			if t.query(f, &iid, &ptr) != 0 || ptr != f || t.release(ptr) != 1 {return 1}
		}
		return 0
	},
	size = proc "c" (self: rawptr, rect: ^Rect) -> i32 {
		rect^ = {0, 0, 480, 0 if seed == 0.25 else 240}
		return 0
	},
	on_size = proc "c" (self: rawptr, rect: ^Rect) -> i32 {
		resized = rect.right == 512 && rect.bottom == 256
		return 0
	},
	attach = proc "c" (self, parent: rawptr, api: cstring) -> i32 {
		if self != &view ||
		   parent == nil ||
		   parent_frame == nil ||
		   handler == nil ||
		   !scale_ready ||
		   active ||
		   !prepare_loop() {return 1}
		t := (^^Frame)(parent_frame)^
		rect := Rect{0, 0, 512, 256}
		if t.resize(parent_frame, self, &rect) != 0 || !resized {return 1}
		h := (^^v.Handler_VTable)(handler)^
		id := param_id()
		if h.begin(handler, id) != 0 ||
		   h.perform(handler, id, 0.125) != 0 ||
		   h.restart(handler, 1 << 2) != 0 ||
		   h.perform(handler, id, fixture.window_value(seed, soft)) != 0 ||
		   h.end(handler, id) != 0 {return 1}
		soft, refuse_save = true, seed == 0.375
		view_open = true
		return 0
	},
	remove = proc "c" (self: rawptr) -> i32 {
		if run_loop != nil {_ = (^^Loop_Table)(run_loop)^.release(run_loop)}
		fixture.window_close(seed)
		view_open = false
		return 0
	},
}

Loop_Table :: struct {
	using base:   v.Unknown_VTable,
	add_fd:       proc "c" (l, h: rawptr, fd: i32) -> i32,
	remove_fd:    proc "c" (l, h: rawptr) -> i32,
	add_timer:    proc "c" (l, h: rawptr, ms: u64) -> i32,
	remove_timer: proc "c" (l, h: rawptr) -> i32,
}
FD_Table :: struct {
	using base: v.Unknown_VTable,
	notify:     proc "c" (self: rawptr, fd: i32),
}
Timer_Table :: struct {
	using base: v.Unknown_VTable,
	notify:     proc "c" (self: rawptr),
}
run_loop: rawptr
pipe: fixture.Pipe
fd_done, timer_done: bool
fd_object := &fd_table
timer_object := &timer_table
fd_table := FD_Table {
	base = UNKNOWN,
	notify = proc "c" (self: rawptr, fd: i32) {
		t := (^^Loop_Table)(run_loop)^
		if t.remove_fd(run_loop, self) == 0 && fixture.consume_pipe(&pipe, fd) {fd_done = true}
	},
}
timer_table := Timer_Table {
	base = UNKNOWN,
	notify = proc "c" (self: rawptr) {
		t := (^^Loop_Table)(run_loop)^
		if t.remove_timer(run_loop, self) == 0 {timer_done = true}
	},
}

prepare_loop :: proc "contextless" () -> bool {
	when ODIN_OS == .Windows {return true}
	t := (^^Frame)(parent_frame)^
	iid := v.uid(0x18C35366, 0x97764F1A, 0x9C5B8385, 0x7A871389)
	if t.query(parent_frame, &iid, &run_loop) != 0 || run_loop == nil {return false}
	loop := (^^Loop_Table)(run_loop)^
	pipe = fixture.open_pipe()
	return(
		pipe.active &&
		loop.add_fd(run_loop, &fd_object, pipe.fd) == 0 &&
		loop.add_fd(run_loop, &fd_object, pipe.fd) != 0 &&
		loop.add_timer(run_loop, &timer_object, 1) == 0 \
	)
}
