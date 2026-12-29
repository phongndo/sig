// Linux IRunLoop. The host context and the plug frame expose one shared,
// main-thread-only loop in the window worker. Keep a strong ref per active
// registration and an extra one across dispatch (including self-removal).
package vst3host

import "../pluginhost/eventloop"

@(private)
Loop_Owner :: struct {
	using obj: Object,
	loop:      ^Loop,
}
@(private)
Subscription :: struct {
	owner:        rawptr,
	period, next: u64,
}
@(private)
Loop :: struct {
	using obj: Object,
	files:     eventloop.Watches,
	timers:    [64]Subscription,
	now:       u64,
	closing:   bool,
}
@(private)
Loop_Table :: struct {
	using base:   Unknown_VTable,
	add_fd:       proc "c" (self: ^Loop, h: rawptr, fd: i32) -> i32,
	remove_fd:    proc "c" (self: ^Loop, h: rawptr) -> i32,
	add_timer:    proc "c" (self: ^Loop, h: rawptr, ms: u64) -> i32,
	remove_timer: proc "c" (self: ^Loop, h: rawptr) -> i32,
}
@(private)
FD_Table :: struct {
	using base: Unknown_VTable,
	notify:     proc "c" (self: rawptr, fd: i32),
}
@(private)
Timer_Table :: struct {
	using base: Unknown_VTable,
	notify:     proc "c" (self: rawptr),
}

@(private)
loop_query :: proc "c" (self: rawptr, iid: ^UID, out: ^rawptr) -> i32 {
	owner := (^Loop_Owner)(self)
	if owner != nil && owner.loop != nil && iid != nil && iid^ == owner.loop.iid {
		return query(owner.loop, iid, out)
	}
	return query(self, iid, out)
}

@(private)
loop_table := Loop_Table {
	base = UNKNOWN,
	add_fd = proc "c" (self: ^Loop, h: rawptr, fd: i32) -> i32 {
		if h == nil || self.closing {return 1}
		t := (^^FD_Table)(h)^
		if t == nil ||
		   t.notify == nil ||
		   t.add_ref == nil ||
		   t.release == nil ||
		   !eventloop.register(&self.files, h, fd, eventloop.READ) {return 1}
		_ = t.add_ref(h)
		return 0
	},
	remove_fd = proc "c" (self: ^Loop, h: rawptr) -> i32 {
		if h == nil {return 1}
		count := 0
		for &w in self.files {
			if w.owner == h {w = {}; count += 1}
		}
		for _ in 0 ..< count {_ = (^^FD_Table)(h)^.release(h)}
		return 0 if count > 0 else 1
	},
	add_timer = proc "c" (self: ^Loop, h: rawptr, ms: u64) -> i32 {
		if h == nil || self.closing || ms > 0xffff_ffff {return 1}
		t := (^^Timer_Table)(h)^
		if t == nil || t.notify == nil || t.add_ref == nil || t.release == nil {return 1}
		slot: ^Subscription
		for &timer in self.timers {
			if timer.owner == h {return 1}
			if timer.owner == nil {slot = &timer}
		}
		if slot == nil {return 1}
		period := max(ms, 8)
		slot^ = {h, period, self.now + period}
		_ = t.add_ref(h)
		return 0
	},
	remove_timer = proc "c" (self: ^Loop, h: rawptr) -> i32 {
		if h == nil {return 1}
		for &timer in self.timers {
			if timer.owner == h {timer = {}; _ = (^^Timer_Table)(h)^.release(h); return 0}
		}
		return 1
	},
}

@(private)
start_loop :: proc(host: ^Loop_Owner) {
	when eventloop.SUPPORTED {
		host.loop = new(Loop)
		host.loop.obj = {&loop_table, uid(0x18C35366, 0x97764F1A, 0x9C5B8385, 0x7A871389), 1}
	}
}

@(private)
close_loop :: proc(loop: ^Loop) {
	if loop == nil {return}
	loop.closing = true
	for &w in loop.files {if w.owner != nil {_ = loop_table.remove_fd(loop, w.owner)}}
	for &timer in loop.timers {if timer.owner != nil {_ = loop_table.remove_timer(loop, timer.owner)}}
}

tick_editor :: proc(inst: ^Instance, ms: u64) {
	loop := inst.host.loop
	if loop == nil {return}
	loop.now = ms
	eventloop.poll(&loop.files)
	for w in loop.files {
		if w.ready & eventloop.READ == 0 {continue}
		t := (^^FD_Table)(w.owner)^
		_ = t.add_ref(w.owner)
		t.notify(w.owner, w.fd)
		_ = t.release(w.owner)
	}
	for &timer in loop.timers {
		if timer.owner == nil || ms < timer.next {continue}
		h := timer.owner
		timer.next = ms + timer.period
		t := (^^Timer_Table)(h)^
		_ = t.add_ref(h)
		t.notify(h)
		_ = t.release(h)
	}
}
