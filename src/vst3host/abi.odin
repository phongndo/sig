// Odin bindings for the subset of the VST 3.8.1 binary interfaces used by
// the native host. Reference and license in docs/plugins.md. On 64-bit
// Windows, Linux and macOS, an explicit self pointer follows the native C ABI.
package vst3host

#assert(size_of(rawptr) == 8)

UID :: [16]byte

// VST TUIDs use the COM GUID byte order on Windows. The conversion is
// self-inverse and also gives portable class IDs for display.
uid_order :: proc "contextless" (u: UID) -> UID {
	when ODIN_OS == .Windows {
		return {
			u[3],
			u[2],
			u[1],
			u[0],
			u[5],
			u[4],
			u[7],
			u[6],
			u[8],
			u[9],
			u[10],
			u[11],
			u[12],
			u[13],
			u[14],
			u[15],
		}
	} else {
		return u
	}
}

uid :: proc "contextless" (a, b, c, d: u32) -> UID {
	return uid_order(transmute(UID)[4]u32be{u32be(a), u32be(b), u32be(c), u32be(d)})
}

IID_UNKNOWN := uid(0, 0, 0xC0000000, 0x00000046)
IID_FACTORY3 := uid(0x4555A2AB, 0xC1234E57, 0x9B122910, 0x36878931)
IID_COMPONENT := uid(0xE831FF31, 0xF2D54301, 0x928EBBEE, 0x25697802)
IID_PROCESSOR := uid(0x42043F99, 0xB7DA453C, 0xA569E79D, 0x9AAEC33D)
IID_CONTROLLER := uid(0xDCD7BBE3, 0x7742448D, 0xA874AACC, 0x979C759E)
IID_CONNECTION := uid(0x70A4156F, 0x6E6E4026, 0x989148BF, 0xAA60D8D1)
IID_HOST := uid(0x58E595CC, 0xDB2D4969, 0x8B6AAF8C, 0x36A664E5)
IID_HANDLER := uid(0x93A0BEA3, 0x0BD045DB, 0x8E890B0C, 0xC1E46AC6)
IID_EVENTS := uid(0x3A2C4214, 0x346349FE, 0xB2C4F397, 0xB9695A44)
IID_CHANGES := uid(0xA4779663, 0x0BB64A56, 0xB44384A8, 0x466FEB9D)
IID_QUEUE := uid(0x01263A18, 0xED074F6F, 0x98C9D356, 0x4686F9BA)

NO_INTERFACE :: -2147467262 when ODIN_OS == .Windows else -1
NOT_IMPLEMENTED :: -2147467263 when ODIN_OS == .Windows else 3
AUDIO_CLASS :: "Audio Module Class"
REALTIME :: 0
OFFLINE :: 2
IO_ADVANCED :: 1
IO_OFFLINE :: 2
STEREO :: u64(3)

Unknown_VTable :: struct {
	query:   proc "c" (self: rawptr, iid: ^UID, result: ^rawptr) -> i32,
	add_ref: proc "c" (self: rawptr) -> u32,
	release: proc "c" (self: rawptr) -> u32,
}

Factory_Info :: struct {
	vendor: [64]byte,
	url:    [256]byte,
	email:  [128]byte,
	flags:  i32,
}

Class_Info :: struct {
	id:          UID,
	cardinality: i32,
	category:    [32]byte,
	name:        [64]byte,
}

Factory :: struct {
	v: ^Factory_VTable,
}
Factory_VTable :: struct {
	using base: Unknown_VTable,
	info:       proc "c" (self: ^Factory, info: ^Factory_Info) -> i32,
	count:      proc "c" (self: ^Factory) -> i32,
	class_info: proc "c" (self: ^Factory, index: i32, info: ^Class_Info) -> i32,
	create:     proc "c" (self: ^Factory, id, iid: ^UID, out: ^rawptr) -> i32,
}

Factory3 :: struct {
	v: ^Factory3_VTable,
}
Factory3_VTable :: struct {
	using factory:                   Factory_VTable,
	class_info2, class_info_unicode: rawptr,
	set_host_context:                proc "c" (self: ^Factory3, host: rawptr) -> i32,
}

Bus_Info :: struct {
	media, direction, channels: i32,
	name:                       [128]u16,
	kind:                       i32,
	flags:                      u32,
}

Plugin_VTable :: struct {
	using base: Unknown_VTable,
	initialize: proc "c" (self, host: rawptr) -> i32,
	terminate:  proc "c" (self: rawptr) -> i32,
}

Component :: struct {
	v: ^Component_VTable,
}
Component_VTable :: struct {
	using plugin:         Plugin_VTable,
	controller_id:        proc "c" (self: ^Component, id: ^UID) -> i32,
	io_mode:              proc "c" (self: ^Component, mode: i32) -> i32,
	bus_count:            proc "c" (self: ^Component, media, direction: i32) -> i32,
	bus_info:             proc "c" (
		self: ^Component,
		media, direction, index: i32,
		info: ^Bus_Info,
	) -> i32,
	routing_info:         rawptr,
	activate_bus:         proc "c" (
		self: ^Component,
		media, direction, index: i32,
		active: bool,
	) -> i32,
	set_active:           proc "c" (self: ^Component, active: bool) -> i32,
	set_state, get_state: proc "c" (self: ^Component, stream: ^Stream) -> i32,
}

Parameter_Info :: struct {
	id:                        u32,
	title, short_title, units: [128]u16,
	steps:                     i32,
	default_value:             f64,
	unit, flags:               i32,
}

Controller :: struct {
	v: ^Controller_VTable,
}
Controller_VTable :: struct {
	using plugin:                          Plugin_VTable,
	component_state, set_state, get_state: proc "c" (self: ^Controller, stream: ^Stream) -> i32,
	count:                                 proc "c" (self: ^Controller) -> i32,
	info:                                  proc "c" (
		self: ^Controller,
		index: i32,
		info: ^Parameter_Info,
	) -> i32,
	text, value, plain, normalized:        rawptr,
	get:                                   proc "c" (self: ^Controller, id: u32) -> f64,
	set:                                   proc "c" (
		self: ^Controller,
		id: u32,
		value: f64,
	) -> i32,
	set_handler:                           proc "c" (self: ^Controller, handler: rawptr) -> i32,
	create_view:                           rawptr,
}

Connection :: struct {
	v: ^Connection_VTable,
}
Connection_VTable :: struct {
	using base:          Unknown_VTable,
	connect, disconnect: proc "c" (self, other: ^Connection) -> i32,
	notify:              rawptr,
}

Processor :: struct {
	v: ^Processor_VTable,
}
Processor_VTable :: struct {
	using base:     Unknown_VTable,
	set_buses:      proc "c" (
		self: ^Processor,
		ins: [^]u64,
		n_in: i32,
		outs: [^]u64,
		n_out: i32,
	) -> i32,
	get_bus:        proc "c" (self: ^Processor, direction, index: i32, layout: ^u64) -> i32,
	can_process:    proc "c" (self: ^Processor, size: i32) -> i32,
	latency:        proc "c" (self: ^Processor) -> u32,
	setup:          proc "c" (self: ^Processor, setup: ^Setup) -> i32,
	set_processing: proc "c" (self: ^Processor, processing: bool) -> i32,
	process:        proc "c" (self: ^Processor, data: ^Process_Data) -> i32,
	tail:           proc "c" (self: ^Processor) -> u32,
}

Setup :: struct {
	mode, size, max_frames: i32,
	rate:                   f64,
}

Audio_Bus :: struct {
	channels: i32,
	silent:   u64,
	buffers:  [^][^]f32,
}

Process_Data :: struct {
	mode, size, frames, inputs, outputs: i32,
	input, output:                       [^]Audio_Bus,
	params_in, params_out:               ^Changes,
	events_in, events_out:               ^Event_List,
	transport:                           ^Transport,
}

Transport :: struct {
	flags:                                      u32,
	rate:                                       f64,
	project_frame, system_ns, continuous_frame: i64,
	beat, bar, cycle_start, cycle_end, tempo:   f64,
	numerator, denominator:                     i32,
	chord:                                      u32,
	smpte_offset:                               i32,
	frame_rate, frame_flags:                    u32,
	next_clock:                                 i32,
}

Note_On :: struct {
	channel, pitch:   i16,
	tuning, velocity: f32,
	length, id:       i32,
}

Note_Off :: struct {
	channel, pitch: i16,
	velocity:       f32,
	id:             i32,
	tuning:         f32,
}

Event :: struct {
	bus, offset: i32,
	beat:        f64,
	flags, kind: u16,
	data:        struct #raw_union {
		on:      Note_On,
		off:     Note_Off,
		storage: [3]u64,
	},
}

Event_List_VTable :: struct {
	using base: Unknown_VTable,
	count:      proc "c" (self: ^Event_List) -> i32,
	get:        proc "c" (self: ^Event_List, index: i32, event: ^Event) -> i32,
	add:        proc "c" (self: ^Event_List, event: ^Event) -> i32,
}

Changes_VTable :: struct {
	using base: Unknown_VTable,
	count:      proc "c" (self: ^Changes) -> i32,
	get:        proc "c" (self: ^Changes, index: i32) -> ^Queue,
	add:        proc "c" (self: ^Changes, id: ^u32, index: ^i32) -> ^Queue,
}

Queue_VTable :: struct {
	using base: Unknown_VTable,
	id:         proc "c" (self: ^Queue) -> u32,
	count:      proc "c" (self: ^Queue) -> i32,
	get:        proc "c" (self: ^Queue, index: i32, offset: ^i32, value: ^f64) -> i32,
	add:        proc "c" (self: ^Queue, offset: i32, value: f64, index: ^i32) -> i32,
}
