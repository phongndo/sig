// Main-thread VST3 state exchange. No callbacks retain a filesystem path.
// IBStream has the same FUnknown prefix as every other host interface.
package vst3host

import "core:mem"

MAX_NATIVE_BYTES :: 8 << 20

IID_STREAM := uid(0xC3BF6EA2, 0x30994752, 0x9B6BF990, 0x1EE33E9B)

Stream_VTable :: struct {
	using base:  Unknown_VTable,
	read, write: proc "c" (self: ^Stream, buf: rawptr, size: i32, actual: ^i32) -> i32,
	seek:        proc "c" (self: ^Stream, offset: i64, mode: i32, result: ^i64) -> i32,
	tell:        proc "c" (self: ^Stream, result: ^i64) -> i32,
}

Stream :: struct {
	using obj:        Object,
	data:             []byte,
	pos, length:      int,
	writable, failed: bool,
}

Native_State :: struct {
	component, controller: []byte,
	has_controller:        bool,
}

@(private)
stream_table := Stream_VTable {
	base = UNKNOWN,
	read = proc "c" (s: ^Stream, buf: rawptr, size: i32, actual: ^i32) -> i32 {
		if actual != nil {actual^ = 0}
		if size < 0 || (size > 0 && buf == nil) {s.failed = true; return 1}
		n := min(int(size), max(0, s.length - s.pos))
		if n > 0 {
			copy(([^]byte)(buf)[:n], s.data[s.pos:s.pos + n])
			s.pos += n
		}
		if actual != nil {actual^ = i32(n)}
		return 0 if n == int(size) || n > 0 && actual != nil else 1
	},
	write = proc "c" (s: ^Stream, buf: rawptr, size: i32, actual: ^i32) -> i32 {
		if actual != nil {actual^ = 0}
		if !s.writable ||
		   size < 0 ||
		   (size > 0 && buf == nil) ||
		   int(size) > len(s.data) - s.pos {s.failed = true; return 1}
		if size > 0 {
			// A forward seek may leave a gap. Never expose old scratch bytes.
			for i := s.length; i < s.pos; i += 1 {s.data[i] = 0}
			copy(s.data[s.pos:], ([^]byte)(buf)[:int(size)])
			s.pos += int(size)
			s.length = max(s.length, s.pos)
		}
		if actual != nil {actual^ = size}
		return 0
	},
	seek = proc "c" (s: ^Stream, offset: i64, mode: i32, result: ^i64) -> i32 {
		base: i64
		switch mode {
		case 0:
		case 1:
			base = i64(s.pos)
		case 2:
			base = i64(s.length)
		case:
			return 1
		}
		if offset < -base || offset > i64(len(s.data)) - base {return 1}
		s.pos = int(base + offset)
		if result != nil {result^ = i64(s.pos)}
		return 0
	},
	tell = proc "c" (s: ^Stream, result: ^i64) -> i32 {
		if result == nil {return 1}
		result^ = i64(s.pos)
		return 0
	},
}

@(private)
stream :: proc(data: []byte, writable: bool) -> ^Stream {
	// The request arena outlives the instance, including close().
	s := new(Stream)
	s.obj = {&stream_table, IID_STREAM, 1}
	s.data = data
	s.writable = writable
	if !writable {s.length = len(data)}
	return s
}

// A separate controller can expose placeholder values until the host
// hands it the initial component state. State is optional on a fresh
// instance. A failed capture must never forward a truncated stream.
@(private)
sync_initial_controller :: proc(inst: ^Instance) {
	c, t := inst.component, inst.controller
	if !inst.separate || c.v.get_state == nil || t.v.component_state == nil {return}
	// The writer initializes every byte up to length, including seek gaps.
	storage, err := mem.alloc_bytes_non_zeroed(MAX_NATIVE_BYTES)
	if err != nil {return}
	a := stream(storage, true)
	if c.v.get_state(c, a) != 0 || a.failed {return}
	mirror := stream(storage[:a.length], false)
	_ = t.v.component_state(t, mirror)
}

save_native :: proc(inst: ^Instance, storage: []byte) -> (Native_State, bool, string) {
	if inst == nil ||
	   !inst.initialized ||
	   inst.active ||
	   inst.component == nil ||
	   inst.component.v == nil {
		return {}, false, "inactive VST3 instance required"
	}
	c, t := inst.component, inst.controller
	if c.v.get_state == nil {return {}, false, ""}
	a := stream(storage, true)
	status := c.v.get_state(c, a)
	if status == NOT_IMPLEMENTED && !a.failed && a.length == 0 {return {}, false, ""}
	if status != 0 ||
	   a.failed ||
	   c.v.set_state == nil {return {}, false, "cannot capture VST3 component state"}
	result := Native_State {
		component = storage[:a.length],
	}
	if t != nil && t.v.get_state != nil {
		b := stream(storage[a.length:], true)
		status = t.v.get_state(t, b)
		if status == NOT_IMPLEMENTED && !b.failed && b.length == 0 {return result, true, ""}
		if status != 0 ||
		   b.failed ||
		   t.v.set_state == nil {return {}, false, "cannot capture VST3 controller state"}
		result.controller = storage[a.length:a.length + b.length]
		result.has_controller = true
	}
	return result, true, ""
}

@(private)
restore_native :: proc(inst: ^Instance, state: ^Native_State) -> string {
	c, t := inst.component, inst.controller
	if c.v.set_state == nil {return "VST3 component cannot restore state"}
	a := stream(state.component, false)
	if c.v.set_state(c, a) != 0 || a.failed {return "cannot restore VST3 component state"}
	if t != nil && t.v.component_state != nil {
		// The controller reads the component bytes again from position zero.
		mirror := stream(state.component, false)
		status := t.v.component_state(t, mirror)
		if status != 0 && status != NOT_IMPLEMENTED ||
		   mirror.failed {return "cannot synchronize VST3 controller"}
	}
	if state.has_controller {
		if t == nil || t.v.set_state == nil {return "missing VST3 state controller"}
		b := stream(state.controller, false)
		if t.v.set_state(t, b) != 0 || b.failed {return "cannot restore VST3 controller state"}
	}
	return ""
}
