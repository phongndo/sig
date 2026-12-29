// Host-owned, bounded interfaces. The instance holds the initial reference
// until all plug-in objects and the factory have been released.
package vst3host

import "base:intrinsics"

Object :: struct {
	table: rawptr,
	iid:   UID,
	refs:  u32,
}

Host_VTable :: struct {
	using base: Unknown_VTable,
	name:       proc "c" (self: rawptr, name: ^[128]u16) -> i32,
	create:     proc "c" (self: rawptr, cid, iid: ^UID, out: ^rawptr) -> i32,
}

Handler :: struct {
	using obj:     Object,
	handler2:      Handler2,
	restart_flags: i32,
	editor:        ^Editor,
}

Handler_VTable :: struct {
	using base: Unknown_VTable,
	begin:      proc "c" (self: rawptr, id: u32) -> i32,
	perform:    proc "c" (self: rawptr, id: u32, value: f64) -> i32,
	end:        proc "c" (self: rawptr, id: u32) -> i32,
	restart:    proc "c" (self: rawptr, flags: i32) -> i32,
}

Event_List :: struct {
	using obj: Object,
	events:    []Event,
}
Changes :: struct {
	using obj: Object,
	queues:    []Queue,
}
Queue :: struct {
	using obj: Object,
	id:        u32,
	value:     f64,
	points:    []Point,
	count:     int,
}

@(private)
query :: proc "c" (self: rawptr, iid: ^UID, out: ^rawptr) -> i32 {
	if out == nil {return NO_INTERFACE}
	out^ = nil
	obj := (^Object)(self)
	if obj == nil || iid == nil || (iid^ != IID_UNKNOWN && iid^ != obj.iid) {return NO_INTERFACE}
	_ = add_ref(self)
	out^ = self
	return 0
}

@(private)
add_ref :: proc "c" (self: rawptr) -> u32 {
	return intrinsics.atomic_add(&(^Object)(self).refs, 1) + 1
}

@(private)
release :: proc "c" (self: rawptr) -> u32 {
	return intrinsics.atomic_sub(&(^Object)(self).refs, 1) - 1
}

@(private)
UNKNOWN :: Unknown_VTable{query, add_ref, release}

@(private)
host_table := Host_VTable {
	base = {host_query, add_ref, release},
	name = proc "c" (self: rawptr, name: ^[128]u16) -> i32 {
		if name == nil {return 1}
		name^ = {}
		name[0], name[1], name[2] = 'S', 'i', 'g'
		return 0
	},
	create = proc "c" (self: rawptr, cid, iid: ^UID, out: ^rawptr) -> i32 {
		return host_create_message(cid, iid, out)
	},
}

// Gesture callbacks are available only in the dedicated editor worker.
@(private)
handler_table := Handler_VTable {
	base = {handler_query, add_ref, release},
	begin = gesture,
	perform = perform_edit,
	end = gesture,
	restart = proc "c" (self: rawptr, flags: i32) -> i32 {
		// A changed bus layout, parameter definition or component requires
		// a fresh instance. Never reconfigure inside a plug-in callback.
		intrinsics.atomic_or(&(^Handler)(self).restart_flags, flags)
		if editor := (^Handler)(self).editor; editor != nil {
			// kParamValuesChanged refreshes all values. Clear pre-preset
			// gestures here so edits later in this same event still win.
			if flags & (1 << 2) != 0 {editor.count = 0}
			when #config(SIG_WINDOW_FIXTURE, false) {
				if flags & ~i32((1 << 2) | (1 << 3)) == 0 {return 0}
			} else {
				return 0
			}
		}
		when !#config(
			SIG_WINDOW_FIXTURE,
			false,
		) && !#config(SIG_PLUGIN_TEST, false) && !ODIN_TEST {
			return 0
		}
		return NOT_IMPLEMENTED
	},
}

@(private)
event_table := Event_List_VTable {
	base = UNKNOWN,
	count = proc "c" (self: ^Event_List) -> i32 {return i32(len(self.events))},
	get = proc "c" (self: ^Event_List, index: i32, event: ^Event) -> i32 {
		if event == nil || index < 0 || int(index) >= len(self.events) {return 1}
		event^ = self.events[index]
		return 0
	},
	add = proc "c" (self: ^Event_List, event: ^Event) -> i32 {return 1},
}

@(private)
changes_table := Changes_VTable {
	base = UNKNOWN,
	count = proc "c" (self: ^Changes) -> i32 {return i32(len(self.queues))},
	get = proc "c" (self: ^Changes, index: i32) -> ^Queue {
		if index < 0 || int(index) >= len(self.queues) {return nil}
		return &self.queues[index]
	},
	add = proc "c" (self: ^Changes, id: ^u32, index: ^i32) -> ^Queue {return nil},
}

@(private)
queue_table := Queue_VTable {
	base = UNKNOWN,
	id = proc "c" (self: ^Queue) -> u32 {return self.id},
	count = proc "c" (self: ^Queue) -> i32 {return i32(max(1, self.count))},
	get = proc "c" (self: ^Queue, index: i32, offset: ^i32, value: ^f64) -> i32 {
		if index < 0 || offset == nil || value == nil {return 1}
		if int(index) < self.count {
			p := self.points[index]
			offset^, value^ = p.offset, p.value
			return 0
		}
		if index != 0 {return 1}
		offset^ = 0
		value^ = self.value
		return 0
	},
	add = proc "c" (self: ^Queue, offset: i32, value: f64, index: ^i32) -> i32 {return 1},
}
