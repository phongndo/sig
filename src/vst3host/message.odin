// Host-side Steinberg VST 3.8.1 IMessage, IAttributeList, IComponentHandler2,
// and IPlugInterfaceSupport implementations required by Kontakt 8, Serum 2,
// Soundpaint V, and other real-world JUCE / Native Instruments VST3 plug-ins.
package vst3host

import "base:intrinsics"
import "base:runtime"
import "core:mem"

IID_MESSAGE := uid(0x936F033B, 0xC6C047DB, 0xBB0882F8, 0x13C1E613)
IID_ATTR_LIST := uid(0x1E5F0AEB, 0xCC7F4533, 0xA2544011, 0x38AD5EE4)
IID_HANDLER2 := uid(0xF040B4B3, 0xA36045EC, 0xABCDC045, 0xB4D5A2CC)
IID_PLUG_INTERFACE_SUPPORT := uid(0x4FB58B9E, 0x9EAA4E0F, 0xAB361C1C, 0xCCB56FEA)

@(private)
MAX_MSG_ATTRS :: 64
@(private)
MAX_MSG_ID_BYTES :: 256
@(private)
MAX_ATTR_KEY_BYTES :: 128

@(private)
Attr_Kind :: enum u8 {
	None,
	Int,
	Float,
	Str,
	Bin,
}

@(private)
Attr_Entry :: struct {
	key:     [MAX_ATTR_KEY_BYTES]byte,
	key_len: int,
	kind:    Attr_Kind,
	i_val:   i64,
	f_val:   f64,
	data:    []byte, // UTF-16 bytes (including null) for Str, raw bytes for Bin
}

@(private)
Attr_List_VTable :: struct {
	using base: Unknown_VTable,
	set_int:    proc "c" (self: ^Host_Attr_List, id: cstring, value: i64) -> i32,
	get_int:    proc "c" (self: ^Host_Attr_List, id: cstring, value: ^i64) -> i32,
	set_float:  proc "c" (self: ^Host_Attr_List, id: cstring, value: f64) -> i32,
	get_float:  proc "c" (self: ^Host_Attr_List, id: cstring, value: ^f64) -> i32,
	set_string: proc "c" (self: ^Host_Attr_List, id: cstring, str: [^]u16) -> i32,
	get_string: proc "c" (self: ^Host_Attr_List, id: cstring, str: [^]u16, size_bytes: u32) -> i32,
	set_binary: proc "c" (
		self: ^Host_Attr_List,
		id: cstring,
		data: rawptr,
		size_bytes: u32,
	) -> i32,
	get_binary: proc "c" (
		self: ^Host_Attr_List,
		id: cstring,
		data: ^rawptr,
		size_bytes: ^u32,
	) -> i32,
}

@(private)
Host_Attr_List :: struct {
	using obj: Object,
	owner:     ^Host_Message,
	entries:   [MAX_MSG_ATTRS]Attr_Entry,
	count:     int,
}

@(private)
Message_VTable :: struct {
	using base: Unknown_VTable,
	get_id:     proc "c" (self: ^Host_Message) -> cstring,
	set_id:     proc "c" (self: ^Host_Message, id: cstring),
	get_attrs:  proc "c" (self: ^Host_Message) -> ^Host_Attr_List,
}

@(private)
Host_Message :: struct {
	using obj: Object,
	msg_id:    [MAX_MSG_ID_BYTES]byte,
	attrs:     Host_Attr_List,
}

@(private)
Handler2_VTable :: struct {
	using base:          Unknown_VTable,
	set_dirty:           proc "c" (self: rawptr, state: u8) -> i32,
	request_open_editor: proc "c" (self: rawptr, name: cstring) -> i32,
	start_group_edit:    proc "c" (self: rawptr) -> i32,
	finish_group_edit:   proc "c" (self: rawptr) -> i32,
}

@(private)
Handler2 :: struct {
	using obj: Object,
	parent:    ^Handler,
}

@(private)
Plug_Support_VTable :: struct {
	using base:   Unknown_VTable,
	is_supported: proc "c" (self: rawptr, iid: ^UID) -> i32,
}

@(private)
Plug_Support :: struct {
	using obj: Object,
}

@(private)
cstr_bytes :: proc "contextless" (s: cstring) -> []byte {
	if s == nil {return nil}
	p := ([^]byte)(s)
	n := 0
	for p[n] != 0 && n < MAX_MSG_ID_BYTES - 1 {n += 1}
	return p[:n]
}

@(private)
attr_find :: proc "contextless" (list: ^Host_Attr_List, id: cstring, create: bool) -> ^Attr_Entry {
	key := cstr_bytes(id)
	if len(key) == 0 || len(key) >= MAX_ATTR_KEY_BYTES {return nil}
	for i in 0 ..< list.count {
		e := &list.entries[i]
		if e.key_len == len(key) && mem.compare(e.key[:e.key_len], key) == 0 {
			return e
		}
	}
	if !create || list.count >= MAX_MSG_ATTRS {return nil}
	e := &list.entries[list.count]
	list.count += 1
	copy(e.key[:], key)
	e.key_len = len(key)
	return e
}

@(private)
attr_clear_data :: proc(e: ^Attr_Entry) {
	if e.data != nil {
		delete(e.data)
		e.data = nil
	}
}

@(private)
msg_destroy :: proc(m: ^Host_Message) {
	for i in 0 ..< m.attrs.count {
		attr_clear_data(&m.attrs.entries[i])
	}
	free(m)
}

@(private)
msg_add_ref :: proc "c" (self: rawptr) -> u32 {
	return intrinsics.atomic_add(&(^Host_Message)(self).refs, 1) + 1
}

@(private)
msg_release :: proc "c" (self: rawptr) -> u32 {
	m := (^Host_Message)(self)
	rem := intrinsics.atomic_sub(&m.refs, 1) - 1
	if rem == 0 {
		context = runtime.default_context()
		msg_destroy(m)
	}
	return rem
}

@(private)
msg_query :: proc "c" (self: rawptr, iid: ^UID, out: ^rawptr) -> i32 {
	if out == nil {return NO_INTERFACE}
	out^ = nil
	m := (^Host_Message)(self)
	if m == nil || iid == nil {return NO_INTERFACE}
	if iid^ == IID_UNKNOWN || iid^ == IID_MESSAGE {
		_ = msg_add_ref(m)
		out^ = m
		return 0
	}
	if iid^ == IID_ATTR_LIST {
		_ = msg_add_ref(m)
		out^ = &m.attrs
		return 0
	}
	return NO_INTERFACE
}

@(private)
attr_add_ref :: proc "c" (self: rawptr) -> u32 {
	a := (^Host_Attr_List)(self)
	if a.owner != nil {return msg_add_ref(a.owner)}
	return add_ref(self)
}

@(private)
attr_release :: proc "c" (self: rawptr) -> u32 {
	a := (^Host_Attr_List)(self)
	if a.owner != nil {return msg_release(a.owner)}
	return release(self)
}

@(private)
attr_query :: proc "c" (self: rawptr, iid: ^UID, out: ^rawptr) -> i32 {
	if out == nil {return NO_INTERFACE}
	out^ = nil
	a := (^Host_Attr_List)(self)
	if a == nil || iid == nil {return NO_INTERFACE}
	if iid^ == IID_UNKNOWN || iid^ == IID_ATTR_LIST {
		_ = attr_add_ref(a)
		out^ = a
		return 0
	}
	if a.owner != nil && iid^ == IID_MESSAGE {
		_ = msg_add_ref(a.owner)
		out^ = a.owner
		return 0
	}
	return NO_INTERFACE
}

@(private)
attr_table := Attr_List_VTable {
	base = {attr_query, attr_add_ref, attr_release},
	set_int = proc "c" (self: ^Host_Attr_List, id: cstring, value: i64) -> i32 {
		if self == nil {return 1}
		e := attr_find(self, id, true)
		if e == nil {return 1}
		context = runtime.default_context()
		attr_clear_data(e)
		e.kind = .Int
		e.i_val = value
		return 0
	},
	get_int = proc "c" (self: ^Host_Attr_List, id: cstring, value: ^i64) -> i32 {
		if self == nil || value == nil {return 1}
		e := attr_find(self, id, false)
		if e == nil || e.kind != .Int {return 1}
		value^ = e.i_val
		return 0
	},
	set_float = proc "c" (self: ^Host_Attr_List, id: cstring, value: f64) -> i32 {
		if self == nil {return 1}
		e := attr_find(self, id, true)
		if e == nil {return 1}
		context = runtime.default_context()
		attr_clear_data(e)
		e.kind = .Float
		e.f_val = value
		return 0
	},
	get_float = proc "c" (self: ^Host_Attr_List, id: cstring, value: ^f64) -> i32 {
		if self == nil || value == nil {return 1}
		e := attr_find(self, id, false)
		if e == nil || e.kind != .Float {return 1}
		value^ = e.f_val
		return 0
	},
	set_string = proc "c" (self: ^Host_Attr_List, id: cstring, str: [^]u16) -> i32 {
		if self == nil || str == nil {return 1}
		e := attr_find(self, id, true)
		if e == nil {return 1}
		n := 0
		for str[n] != 0 && n < 32768 {n += 1}
		bytes := (n + 1) * 2
		context = runtime.default_context()
		attr_clear_data(e)
		buf := make([]byte, bytes)
		copy(buf, ([^]byte)(str)[:n * 2])
		buf[bytes - 2] = 0
		buf[bytes - 1] = 0
		e.kind = .Str
		e.data = buf
		return 0
	},
	get_string = proc "c" (
		self: ^Host_Attr_List,
		id: cstring,
		str: [^]u16,
		size_bytes: u32,
	) -> i32 {
		if self == nil || str == nil || size_bytes < 2 {return 1}
		e := attr_find(self, id, false)
		if e == nil || e.kind != .Str || len(e.data) < 2 {return 1}
		max_bytes := int(size_bytes) & ~int(1)
		n := min(len(e.data), max_bytes)
		copy(([^]byte)(str)[:n], e.data[:n])
		if n >= 2 {
			([^]byte)(str)[n - 2] = 0
			([^]byte)(str)[n - 1] = 0
		}
		return 0
	},
	set_binary = proc "c" (
		self: ^Host_Attr_List,
		id: cstring,
		data: rawptr,
		size_bytes: u32,
	) -> i32 {
		if self == nil || (size_bytes > 0 && data == nil) || size_bytes > (4 << 20) {return 1}
		e := attr_find(self, id, true)
		if e == nil {return 1}
		context = runtime.default_context()
		attr_clear_data(e)
		if size_bytes > 0 {
			buf := make([]byte, int(size_bytes))
			copy(buf, ([^]byte)(data)[:int(size_bytes)])
			e.data = buf
		}
		e.kind = .Bin
		return 0
	},
	get_binary = proc "c" (
		self: ^Host_Attr_List,
		id: cstring,
		data: ^rawptr,
		size_bytes: ^u32,
	) -> i32 {
		if self == nil || data == nil || size_bytes == nil {return 1}
		e := attr_find(self, id, false)
		if e == nil || e.kind != .Bin {return 1}
		data^ = raw_data(e.data) if len(e.data) > 0 else nil
		size_bytes^ = u32(len(e.data))
		return 0
	},
}

@(private)
message_table := Message_VTable {
	base = {msg_query, msg_add_ref, msg_release},
	get_id = proc "c" (self: ^Host_Message) -> cstring {
		if self == nil {return nil}
		return cstring(&self.msg_id[0])
	},
	set_id = proc "c" (self: ^Host_Message, id: cstring) {
		if self == nil {return}
		self.msg_id = {}
		src := cstr_bytes(id)
		copy(self.msg_id[:len(self.msg_id) - 1], src)
	},
	get_attrs = proc "c" (self: ^Host_Message) -> ^Host_Attr_List {
		if self == nil {return nil}
		return &self.attrs
	},
}

@(private)
host_create_message :: proc "c" (cid, iid: ^UID, out: ^rawptr) -> i32 {
	if out == nil || cid == nil || iid == nil {return NO_INTERFACE}
	out^ = nil
	if cid^ != IID_MESSAGE && cid^ != IID_ATTR_LIST {return NO_INTERFACE}
	context = runtime.default_context()
	m := new(Host_Message)
	m.obj = {&message_table, IID_MESSAGE, 1}
	m.attrs.obj = {&attr_table, IID_ATTR_LIST, 1}
	m.attrs.owner = m
	if iid^ == IID_UNKNOWN || iid^ == IID_MESSAGE {
		out^ = m
		return 0
	}
	if iid^ == IID_ATTR_LIST {
		out^ = &m.attrs
		return 0
	}
	msg_destroy(m)
	return NO_INTERFACE
}

@(private)
handler2_query :: proc "c" (self: rawptr, iid: ^UID, out: ^rawptr) -> i32 {
	h2 := (^Handler2)(self)
	if h2 != nil && h2.parent != nil {return handler_query(h2.parent, iid, out)}
	return query(self, iid, out)
}

@(private)
handler2_add_ref :: proc "c" (self: rawptr) -> u32 {
	h2 := (^Handler2)(self)
	if h2 != nil && h2.parent != nil {return add_ref(h2.parent)}
	return add_ref(self)
}

@(private)
handler2_release :: proc "c" (self: rawptr) -> u32 {
	h2 := (^Handler2)(self)
	if h2 != nil && h2.parent != nil {return release(h2.parent)}
	return release(self)
}

@(private)
handler2_table := Handler2_VTable {
	base = {handler2_query, handler2_add_ref, handler2_release},
	set_dirty = proc "c" (self: rawptr, state: u8) -> i32 {return 0},
	request_open_editor = proc "c" (self: rawptr, name: cstring) -> i32 {return 0},
	start_group_edit = proc "c" (self: rawptr) -> i32 {return 0},
	finish_group_edit = proc "c" (self: rawptr) -> i32 {return 0},
}

@(private)
handler_query :: proc "c" (self: rawptr, iid: ^UID, out: ^rawptr) -> i32 {
	if out == nil {return NO_INTERFACE}
	out^ = nil
	h := (^Handler)(self)
	if h == nil || iid == nil {return NO_INTERFACE}
	if iid^ == IID_UNKNOWN || iid^ == h.iid {
		_ = add_ref(h)
		out^ = h
		return 0
	}
	if iid^ == IID_HANDLER2 {
		_ = add_ref(h)
		out^ = &h.handler2
		return 0
	}
	return NO_INTERFACE
}

@(private)
plug_support_table := Plug_Support_VTable {
	base = UNKNOWN,
	is_supported = proc "c" (self: rawptr, iid: ^UID) -> i32 {
		if iid == nil {return 1}
		if iid^ == IID_COMPONENT ||
		   iid^ == IID_PROCESSOR ||
		   iid^ == IID_CONTROLLER ||
		   iid^ == IID_CONNECTION ||
		   iid^ == IID_HOST ||
		   iid^ == IID_HANDLER ||
		   iid^ == IID_HANDLER2 ||
		   iid^ == IID_MESSAGE ||
		   iid^ == IID_ATTR_LIST ||
		   iid^ == IID_EVENTS ||
		   iid^ == IID_CHANGES ||
		   iid^ == IID_QUEUE ||
		   iid^ == IID_STREAM ||
		   iid^ == IID_MIDI_MAPPING {
			return 0
		}
		return 1
	},
}

@(private)
plug_support_singleton := Plug_Support {
	obj = {&plug_support_table, IID_PLUG_INTERFACE_SUPPORT, 1},
}

@(private)
host_query :: proc "c" (self: rawptr, iid: ^UID, out: ^rawptr) -> i32 {
	if iid != nil && iid^ == IID_PLUG_INTERFACE_SUPPORT {
		if out == nil {return NO_INTERFACE}
		_ = add_ref(&plug_support_singleton)
		out^ = &plug_support_singleton
		return 0
	}
	return loop_query(self, iid, out)
}

// Exported test entry point for verifying IMessage/IAttributeList round-trips.
host_create_message_for_test :: proc(cid, iid: ^UID, out: ^rawptr) -> i32 {
	return host_create_message(cid, iid, out)
}
