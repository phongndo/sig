// A request arena owns all host allocations. Explicitly close the instance
// before resetting the arena, including after partial rendering.
package vst3host

import "../pluginhost/module"
import "base:intrinsics"
import "core:math"
import "core:strings"
import "core:unicode/utf16"
import "core:unicode/utf8"

MAX_CLASSES :: 1024
MAX_PARAMS :: 16384
MAX_BUSES :: 64

Class :: struct {
	id, name: string,
}

Parameter :: struct {
	id:                   u32,
	name:                 string,
	value, default_value: f64,
	steps:                i32,
	writable:             bool,
}

Instance :: struct {
	lib:                                                              module.Library,
	exit:                                                             proc "c" () -> bool,
	factory:                                                          ^Factory,
	factory3:                                                         ^Factory3,
	component:                                                        ^Component,
	processor:                                                        ^Processor,
	controller:                                                       ^Controller,
	component_link, controller_link:                                  ^Connection,
	linked_component, linked_controller:                              bool,
	host:                                                             Loop_Owner,
	handler:                                                          Handler,
	mode:                                                             i32,
	note_channels:                                                    int,
	midi:                                                             [16][3]Binding,
	queue_storage:                                                    []Queue,
	prepared_count:                                                   int,
	initialized, separate, controller_initialized, handler_installed: bool,
	active, processing:                                               bool,
	vendor:                                                           string,
	selected:                                                         Class,
	classes:                                                          []Class,
	parameters:                                                       []Parameter,
	audio_input, note_input:                                          bool,
	latency, tail:                                                    int,
	max_frames:                                                       int,
	buses:                                                            [2][]Audio_Bus,
	active_buses:                                                     [2][2]bool,
	events:                                                           Event_List,
	changes:                                                          Changes,
	transport:                                                        Transport,
}

@(private)
query_interface :: proc(self: rawptr, iid: ^UID) -> rawptr {
	table := (^^Unknown_VTable)(self)^
	out: rawptr
	if table == nil || table.query == nil || table.query(self, iid, &out) != 0 {return nil}
	return out
}

@(private)
release_interface :: proc(self: rawptr) {
	if self == nil {return}
	table := (^^Unknown_VTable)(self)^
	if table != nil && table.release != nil {_ = table.release(self)}
}

@(private)
enter :: proc(inst: ^Instance) -> bool {
	lib := &inst.lib
	when ODIN_OS == .Windows {
		init := (proc "c" () -> bool)(module.symbol(lib, "InitDll"))
		if init != nil && !init() {return false}
		inst.exit = (proc "c" () -> bool)(module.symbol(lib, "ExitDll"))
	} else {
		entry_name: cstring = "bundleEntry" if ODIN_OS == .Darwin else "ModuleEntry"
		exit_name: cstring = "bundleExit" if ODIN_OS == .Darwin else "ModuleExit"
		ptr := lib.bundle if ODIN_OS == .Darwin else rawptr(lib.handle)
		init := (proc "c" (_: rawptr) -> bool)(module.symbol(lib, entry_name))
		exit := (proc "c" () -> bool)(module.symbol(lib, exit_name))
		if init == nil || exit == nil || !init(ptr) {return false}
		inst.exit = exit
	}
	return true
}

@(private)
text8 :: proc(buf: []byte) -> string {
	n := 0
	for n < len(buf) && buf[n] != 0 {n += 1}
	s := string(buf[:n])
	if !utf8.valid_string(s) {return ""}
	return strings.clone(s)
}

@(private)
text16 :: proc(buf: []u16) -> string {
	n := 0
	for n < len(buf) && buf[n] != 0 {n += 1}
	out := make([]byte, n * 3)
	return string(out[:utf16.decode_to_utf8(out, buf[:n])])
}

class_id :: proc(id: UID) -> string {
	HEX := "0123456789ABCDEF"
	out := make([]byte, 32)
	for b, i in uid_order(id) {
		out[i * 2] = HEX[b >> 4]
		out[i * 2 + 1] = HEX[b & 15]
	}
	return string(out)
}

@(private)
inspect_factory :: proc(inst: ^Instance, id: string) -> (UID, string) {
	f := inst.factory
	if f == nil ||
	   f.v == nil ||
	   f.v.release == nil ||
	   f.v.info == nil ||
	   f.v.count == nil ||
	   f.v.class_info == nil ||
	   f.v.create == nil {return {}, "invalid VST3 factory"}
	inst.factory3 = (^Factory3)(query_interface(f, &IID_FACTORY3))
	if f3 := inst.factory3; f3 != nil {
		if f3.v == nil || f3.v.set_host_context == nil {return {}, "invalid VST3 factory context"}
		_ = f3.v.set_host_context(f3, &inst.host)
	}
	meta: Factory_Info
	if f.v.info(f, &meta) == 0 {inst.vendor = text8(meta.vendor[:])}
	n := f.v.count(f)
	if n <= 0 || n > MAX_CLASSES {return {}, "invalid VST3 class count"}
	classes := make([]Class, n)
	count := 0
	selected: UID
	seen := make(map[UID]bool)
	for i in i32(0) ..< n {
		info: Class_Info
		if f.v.class_info(f, i, &info) != 0 {return {}, "cannot inspect VST3 class"}
		if text8(info.category[:]) != AUDIO_CLASS {continue}
		if info.id in seen {return {}, "duplicate VST3 class ID"}
		seen[info.id] = true
		name := text8(info.name[:])
		if name == "" {return {}, "invalid VST3 class name"}
		classes[count] = Class{class_id(info.id), name}
		if (id == "" && count == 0) || strings.equal_fold(classes[count].id, id) {
			inst.selected = classes[count]
			selected = info.id
		}
		count += 1
	}
	inst.classes = classes[:count]
	if count == 0 {return {}, "no VST3 audio classes"}
	if inst.selected.id == "" {return {}, "unknown VST3 class ID"}
	return selected, ""
}

open :: proc(
	path: string,
	id := "",
	state: ^Native_State = nil,
	live := false,
	editor := false,
) -> (
	^Instance,
	string,
) {
	inst := new(Instance)
	ok := false
	defer if !ok {close(inst)}
	lib, err := module.open(path, ".vst3")
	if err != .None {return nil, "cannot load VST3 module"}
	inst.lib = lib
	inst.host.obj = {&host_table, IID_HOST, 1}
	if editor {start_loop(&inst.host)}
	inst.handler.obj = {&handler_table, IID_HANDLER, 1}
	inst.handler.handler2.obj = {&handler2_table, IID_HANDLER2, 1}
	inst.handler.handler2.parent = &inst.handler
	get := (proc "c" () -> ^Factory)(module.symbol(&inst.lib, "GetPluginFactory"))
	if get == nil || !enter(inst) {return nil, "missing or failed VST3 entry point"}
	inst.factory = get()
	cid, why := inspect_factory(inst, id)
	if why != "" {return nil, why}
	f := inst.factory
	obj: rawptr
	if f.v.create(f, &cid, &IID_COMPONENT, &obj) != 0 ||
	   obj == nil {return nil, "cannot create VST3 component"}
	c := (^Component)(obj)
	inst.component = c
	if c.v == nil ||
	   c.v.initialize == nil ||
	   c.v.terminate == nil ||
	   c.v.controller_id == nil ||
	   c.v.bus_count == nil ||
	   c.v.bus_info == nil ||
	   c.v.activate_bus == nil ||
	   c.v.set_active == nil {
		return nil, "invalid VST3 component"
	}
	controller_id: UID
	has_controller := c.v.controller_id(c, &controller_id) == 0
	// Optional setIoMode must precede initialize. Interactive editor instances
	// must advertise realtime/advanced mode (not offline) so heavy samplers
	// like Kontakt 8 and Serum 2 initialize their full UI cleanly.
	interactive := live || (editor && !#config(SIG_WINDOW_FIXTURE, false))
	inst.mode = REALTIME if interactive else OFFLINE
	if c.v.io_mode != nil {_ = c.v.io_mode(c, IO_ADVANCED if interactive else IO_OFFLINE)}
	if c.v.initialize(c, &inst.host) != 0 {return nil, "cannot initialize VST3 component"}
	inst.initialized = true
	inst.processor = (^Processor)(query_interface(c, &IID_PROCESSOR))
	p := inst.processor
	if p == nil ||
	   p.v == nil ||
	   p.v.can_process == nil ||
	   p.v.setup == nil ||
	   p.v.set_processing == nil ||
	   p.v.process == nil ||
	   p.v.latency == nil ||
	   p.v.tail == nil ||
	   p.v.get_bus == nil ||
	   p.v.set_buses == nil {
		return nil, "invalid VST3 processor"
	}
	inst.controller = (^Controller)(query_interface(c, &IID_CONTROLLER))
	if inst.controller == nil && has_controller {
		obj = nil
		if f.v.create(f, &controller_id, &IID_CONTROLLER, &obj) != 0 || obj == nil {
			return nil, "cannot create VST3 controller"
		}
		inst.controller = (^Controller)(obj)
		inst.separate = true
	}
	if inst.controller != nil {
		if msg := init_controller(inst); msg != "" {return nil, msg}
	}
	if state != nil {
		if msg := restore_native(inst, state); msg != "" {return nil, msg}
	} else {
		sync_initial_controller(inst)
	}
	// State restoration may request fresh parameter or bus information.
	// Both are read below. A component reload still requires a fresh host.
	if live && intrinsics.atomic_exchange(&inst.handler.restart_flags, 0) & 1 != 0 {
		return nil, "VST3 component requested reload"
	}
	if inst.controller != nil {
		if msg := read_parameters(inst); msg != "" {return nil, msg}
	}
	for kind in i32(0) ..< 2 {
		for dir in i32(0) ..< 2 {
			n := c.v.bus_count(c, kind, dir)
			if n < 0 || n > MAX_BUSES {return nil, "invalid VST3 bus count"}
			if n == 0 || dir != 0 {continue}
			b: Bus_Info
			if c.v.bus_info(c, kind, dir, 0, &b) != 0 {return nil, "cannot inspect VST3 input bus"}
			if kind == 0 {
				inst.audio_input = b.kind == 0
			} else if b.kind == 0 && b.channels > 0 {
				inst.note_input = true
				inst.note_channels = min(int(b.channels), 16)
			}
		}
	}
	ok = true
	return inst, ""
}

@(private)
init_controller :: proc(inst: ^Instance) -> string {
	t := inst.controller
	if t.v == nil ||
	   t.v.count == nil ||
	   t.v.info == nil ||
	   t.v.get == nil ||
	   t.v.set == nil ||
	   t.v.set_handler == nil ||
	   t.v.initialize == nil ||
	   t.v.terminate == nil {return "invalid VST3 controller"}
	if inst.separate {
		if t.v.initialize(t, &inst.host) != 0 {return "cannot initialize VST3 controller"}
		inst.controller_initialized = true
	}
	inst.handler_installed = t.v.set_handler(t, &inst.handler) == 0
	if inst.separate {
		a := (^Connection)(query_interface(inst.component, &IID_CONNECTION))
		b := (^Connection)(query_interface(t, &IID_CONNECTION))
		inst.component_link, inst.controller_link = a, b
		if a != nil && b != nil {
			if a.v == nil ||
			   b.v == nil ||
			   a.v.connect == nil ||
			   b.v.connect == nil ||
			   a.v.disconnect == nil ||
			   b.v.disconnect == nil {return "invalid VST3 controller connection"}
			inst.linked_component = a.v.connect(a, b) == 0
			inst.linked_controller = b.v.connect(b, a) == 0
		}
	}
	return ""
}

@(private)
read_parameters :: proc(inst: ^Instance) -> string {
	t := inst.controller
	n := t.v.count(t)
	if n < 0 || n > MAX_PARAMS {return "invalid VST3 parameter count"}
	inst.parameters = make([]Parameter, n)
	seen := make(map[u32]bool)
	for i in i32(0) ..< n {
		info: Parameter_Info
		if t.v.info(t, i, &info) != 0 || info.id in seen {
			return "invalid VST3 parameter"
		}
		when #config(SIG_WINDOW_FIXTURE, false) || #config(SIG_PLUGIN_TEST, false) {
			if info.steps < 0 || !normalized(info.default_value) {return "invalid VST3 parameter"}
		} else {
			if info.steps < 0 {info.steps = 0}
			if math.is_nan(info.default_value) || math.is_inf(info.default_value, 0) {
				info.default_value = 0
			} else {
				info.default_value = clamp(info.default_value, 0, 1)
			}
		}
		seen[info.id] = true
		v := t.v.get(t, info.id)
		when #config(SIG_WINDOW_FIXTURE, false) || #config(SIG_PLUGIN_TEST, false) {
			if !normalized(v) {return "invalid normalized VST3 parameter value"}
		} else {
			if math.is_nan(v) || math.is_inf(v, 0) {
				v = info.default_value
			} else {
				v = clamp(v, 0, 1)
			}
		}
		inst.parameters[i] = {
			info.id,
			text16(info.title[:]),
			v,
			info.default_value,
			info.steps,
			info.flags & (2 | 16) == 0,
		}
	}
	return ""
}

@(private)
normalized :: proc(v: f64) -> bool {
	return !math.is_nan(v) && v >= 0 && v <= 1
}

// Leave the controller connected for an explicit live snapshot. A failed
// deactivation still gets normal cleanup when the instance closes.
deactivate :: proc(inst: ^Instance) -> bool {
	if inst.processing {
		status := inst.processor.v.set_processing(inst.processor, false)
		if status != 0 && status != NOT_IMPLEMENTED {return false}
		inst.processing = false
	}
	if inst.active {
		if inst.component.v.set_active(inst.component, false) != 0 {return false}
		inst.active = false
	}
	return true
}

close :: proc(inst: ^Instance) {
	if inst == nil {return}
	p, c, t := inst.processor, inst.component, inst.controller
	if inst.processing {_ = p.v.set_processing(p, false)}
	if inst.active {_ = c.v.set_active(c, false)}
	for row, kind in inst.active_buses {
		for active, dir in row {
			if active {_ = c.v.activate_bus(c, i32(kind), i32(dir), 0, false)}
		}
	}
	a, b := inst.component_link, inst.controller_link
	if inst.linked_controller {_ = b.v.disconnect(b, a)}
	if inst.linked_component {_ = a.v.disconnect(a, b)}
	release_interface(b)
	release_interface(a)
	close_loop(inst.host.loop)
	if inst.handler_installed {_ = t.v.set_handler(t, nil)}
	if inst.controller_initialized {_ = t.v.terminate(t)}
	release_interface(t)
	release_interface(p)
	if inst.initialized {_ = c.v.terminate(c)}
	release_interface(c)
	release_interface(inst.factory3)
	release_interface(inst.factory)
	if inst.exit != nil {_ = inst.exit()}
	if inst.lib.path != nil {_ = module.close(&inst.lib)}
	inst^ = {}
}
