// Model-free CLAP 1.2 host. GUI callbacks require an explicit editor instance.
// Explicit file or macOS bundle loading only; never scans directories or loads unknown user plugins.
package claphost

import "../pluginhost/eventloop"
import "../pluginhost/module"
import "base:intrinsics"
import "core:math"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

MAX_PATH_BYTES :: 4096
MAX_PLUGINS_PER_MODULE :: 256
MAX_DESCRIPTOR_STRING :: 1024
MAX_FEATURES_PER_DESCRIPTOR :: 64
MAX_PARAMS :: 4096
MAX_EVENTS_PER_BLOCK :: 512
MIN_SAMPLE_RATE :: 8_000.0
MAX_SAMPLE_RATE :: 192_000.0
MAX_BLOCK_FRAMES :: u32(16_384)

Error :: enum {
	None,
	Invalid_Argument,
	Invalid_Path,
	Not_Regular_File,
	Load_Failed,
	Missing_Entry,
	Incompatible_Version,
	Entry_Init_Failed,
	Missing_Factory,
	Invalid_Descriptor,
	Duplicate_Descriptor,
	Unexpected_Descriptor,
	Plugin_Not_Found,
	Create_Failed,
	Invalid_Plugin_Table,
	Init_Failed,
	Activate_Failed,
	Start_Processing_Failed,
	Process_Error,
	Invalid_State,
	Instances_Active,
	Unsupported_Extension,
	Unsupported_Port_Layout,
	In_Place_Unsupported,
	Missing_Audio_Input,
	Unexpected_Audio_Input,
	Buffer_Invalid,
	Event_Invalid,
	Param_Query_Failed,
	Out_Of_Range,
	Unload_Failed,
}

State :: enum {
	Uninitialized,
	Initialized,
	Active,
	Processing,
	Destroyed,
}

Host_Info :: struct {
	name:    string,
	vendor:  string,
	url:     string,
	version: string,
}

DEFAULT_HOST_INFO :: Host_Info {
	name    = "Sig",
	vendor  = "Sig",
	url     = "https://github.com/phongndo/sig",
	version = "0.12.0",
}

Descriptor :: struct {
	id:              string,
	name:            string,
	vendor:          string,
	version:         string,
	is_instrument:   bool,
	is_audio_effect: bool,
}

Module :: struct {
	lib:              module.Library,
	entry:            ^Plugin_Entry,
	factory:          ^Plugin_Factory,
	descriptors:      []Descriptor,
	allocator:        mem.Allocator,
	active_instances: int,
	loaded:           bool,
}

Stereo_Buffer :: struct {
	left:  []f32,
	right: []f32,
}

Note_Event_Kind :: enum u16 {
	Note_On    = EVENT_NOTE_ON,
	Note_Off   = EVENT_NOTE_OFF,
	Note_Choke = EVENT_NOTE_CHOKE,
	Note_End   = EVENT_NOTE_END,
}

Note_Event :: struct {
	sample_offset: u32,
	kind:          Note_Event_Kind,
	flags:         u32,
	note_id:       i32,
	port_index:    i16,
	channel:       i16,
	key:           i16,
	velocity:      f64,
}

Param_Event :: struct {
	sample_offset: u32,
	param_id:      Id,
	value:         f64,
	cookie:        rawptr,
	flags:         u32,
}

// Raw MIDI 1.0 controllers on the first note input. A dual-dialect port
// still receives each note exactly once as a native note with its ID.
Midi_Event :: struct {
	sample_offset: u32,
	data:          [3]u8,
	flags:         u32,
}

Event :: union {
	Midi_Event,
	Param_Event,
	Note_Event,
}

Param_Info :: struct {
	id:            Id,
	flags:         Param_Info_Flags,
	cookie:        rawptr,
	min_value:     f64,
	max_value:     f64,
	default_value: f64,
	name_buf:      [NAME_SIZE]u8,
	name_len:      int,
	module_buf:    [PATH_SIZE]u8,
	module_len:    int,
}

param_info_name :: proc(info: ^Param_Info) -> string {
	if info == nil || info.name_len <= 0 || info.name_len > len(info.name_buf) {return ""}
	return string(info.name_buf[:info.name_len])
}

param_info_module :: proc(info: ^Param_Info) -> string {
	if info == nil || info.module_len <= 0 || info.module_len > len(info.module_buf) {return ""}
	return string(info.module_buf[:info.module_len])
}

Port_Caps :: struct {
	audio_in_count:    u32,
	audio_out_count:   u32,
	supports_in_place: bool,
	note_in_count:     u32,
	note_dialect:      u32,
	supports_midi:     bool,
}

Host_Requests :: struct {
	restart_requested:      bool,
	process_requested:      bool,
	callback_requested:     bool,
	params_flush_requested: bool,
	params_rescan_flags:    Param_Rescan_Flags,
}

Process_Result :: struct {
	status:      Process_Status,
	out_written: int,
	out_dropped: int,
}

@(private = "file")
Raw_Event_Slot :: struct #raw_union {
	header:      Event_Header,
	note:        Event_Note,
	midi:        Event_Midi,
	param_value: Event_Param_Value,
}

@(private = "file")
Event_List_State :: struct {
	slots:   ^[MAX_EVENTS_PER_BLOCK]Raw_Event_Slot,
	count:   u32,
	dropped: u32,
}

Instance :: struct {
	editor:            ^Editor,
	mod:               ^Module,
	allocator:         mem.Allocator,
	clap_host:         Host,
	host_name:         cstring,
	host_vendor:       cstring,
	host_url:          cstring,
	host_version:      cstring,
	plugin:            ^Plugin,
	params:            ^Plugin_Params,
	audio_ports:       ^Plugin_Audio_Ports,
	note_ports:        ^Plugin_Note_Ports,
	desc_id:           string,
	desc_name:         string,
	ports:             Port_Caps,
	state:             State,
	sample_rate:       f64,
	min_frames:        u32,
	max_frames:        u32,
	steady_time:       i64,
	req_restart:       u32,
	req_process:       u32,
	req_callback:      u32,
	req_params_flush:  u32,
	req_params_rescan: u32,
	in_storage:        [MAX_EVENTS_PER_BLOCK]Raw_Event_Slot,
	out_storage:       [MAX_EVENTS_PER_BLOCK]Raw_Event_Slot,
}

// Open an explicit CLAP shared library or macOS bundle without directory scanning.
open :: proc(path: string, allocator := context.allocator) -> (mod: Module, err: Error) {
	lib, load_err := module.open(path, ".clap", allocator)
	switch load_err {
	case .Invalid_Path:
		return {}, .Invalid_Path
	case .Not_Regular_File:
		return {}, .Not_Regular_File
	case .Load_Failed:
		return {}, .Load_Failed
	case .None:
	}
	ok_return := false
	defer if !ok_return {_ = module.close(&lib)}

	raw_entry := module.symbol(&lib, "clap_entry", data = true)
	if raw_entry == nil {
		return {}, .Missing_Entry
	}
	entry := (^Plugin_Entry)(raw_entry)
	if !version_is_compatible(entry.clap_version) {
		return {}, .Incompatible_Version
	}
	if entry.init == nil || entry.deinit == nil || entry.get_factory == nil {
		return {}, .Missing_Entry
	}

	if !entry.init(lib.path) {
		// Per CLAP entry.h: if init() returns false, host must NOT call deinit().
		return {}, .Entry_Init_Failed
	}
	defer if !ok_return {
		entry.deinit()
	}

	raw_factory := entry.get_factory(PLUGIN_FACTORY_ID)
	if raw_factory == nil {
		return {}, .Missing_Factory
	}
	factory := (^Plugin_Factory)(raw_factory)
	if factory.get_plugin_count == nil ||
	   factory.get_plugin_descriptor == nil ||
	   factory.create_plugin == nil {
		return {}, .Missing_Factory
	}

	count := factory.get_plugin_count(factory)
	if count == 0 || count > MAX_PLUGINS_PER_MODULE {
		return {}, .Invalid_Descriptor
	}

	descs := make([]Descriptor, int(count), allocator)
	filled := 0
	defer if !ok_return {
		for i in 0 ..< filled {
			free_descriptor(&descs[i], allocator)
		}
		delete(descs, allocator)
	}

	for i in u32(0) ..< count {
		raw_desc := factory.get_plugin_descriptor(factory, i)
		d, derr := copy_descriptor(raw_desc, allocator)
		if derr != .None {
			return {}, derr
		}
		descs[i] = d
		filled += 1
		// A .sigstate identifies exactly one class. Reject an ambiguous
		// factory before creating any instance, including the default.
		for earlier in descs[:i] {
			if earlier.id == d.id {return {}, .Duplicate_Descriptor}
		}
	}

	mod = Module {
		lib         = lib,
		entry       = entry,
		factory     = factory,
		descriptors = descs,
		allocator   = allocator,
		loaded      = true,
	}
	ok_return = true
	return mod, .None
}

descriptor_count :: proc(mod: ^Module) -> int {
	if mod == nil || !mod.loaded {return 0}
	return len(mod.descriptors)
}

descriptor :: proc(mod: ^Module, index: int) -> (Descriptor, Error) {
	if mod == nil || !mod.loaded {return {}, .Invalid_State}
	if index < 0 || index >= len(mod.descriptors) {return {}, .Out_Of_Range}
	return mod.descriptors[index], .None
}

// Deinitialize and unload the CLAP module. Fails if any Instance is still alive.
close :: proc(mod: ^Module) -> Error {
	if mod == nil || !mod.loaded {return .Invalid_State}
	if mod.active_instances > 0 {return .Instances_Active}

	mod.entry.deinit()
	unloaded := module.close(&mod.lib)

	for i in 0 ..< len(mod.descriptors) {
		free_descriptor(&mod.descriptors[i], mod.allocator)
	}
	delete(mod.descriptors, mod.allocator)
	mod^ = {}
	if !unloaded {return .Unload_Failed}
	return .None
}

// Create and initialize a plugin instance by exact descriptor id.
create :: proc(
	mod: ^Module,
	plugin_id: string,
	host_info: Host_Info = DEFAULT_HOST_INFO,
	allocator := context.allocator,
	editor: ^Editor = nil,
) -> (
	^Instance,
	Error,
) {
	if mod == nil || !mod.loaded {return nil, .Invalid_State}
	if len(plugin_id) == 0 ||
	   len(plugin_id) > MAX_DESCRIPTOR_STRING ||
	   !utf8.valid_string(plugin_id) ||
	   strings.contains(plugin_id, "\x00") {
		return nil, .Invalid_Argument
	}
	if !valid_host_field(host_info.name, true) ||
	   !valid_host_field(host_info.version, true) ||
	   !valid_host_field(host_info.vendor, false) ||
	   !valid_host_field(host_info.url, false) {
		return nil, .Invalid_Argument
	}

	matched_idx := -1
	for d, idx in mod.descriptors {
		if d.id == plugin_id {
			matched_idx = idx
			break
		}
	}
	if matched_idx < 0 {return nil, .Plugin_Not_Found}

	inst := new(Instance, allocator)
	if inst == nil {return nil, .Create_Failed}
	inst.editor = editor
	ok_return := false
	defer if !ok_return {
		free_instance_host_strings(inst)
		free(inst, allocator)
	}

	inst.mod = mod
	inst.allocator = allocator
	inst.host_name = strings.clone_to_cstring(host_info.name, allocator)
	inst.host_vendor = strings.clone_to_cstring(host_info.vendor, allocator)
	inst.host_url = strings.clone_to_cstring(host_info.url, allocator)
	inst.host_version = strings.clone_to_cstring(host_info.version, allocator)
	inst.clap_host = Host {
		clap_version     = CLAP_VERSION,
		host_data        = inst,
		name             = inst.host_name,
		vendor           = inst.host_vendor,
		url              = inst.host_url,
		version          = inst.host_version,
		get_extension    = host_get_extension,
		request_restart  = host_request_restart,
		request_process  = host_request_process,
		request_callback = host_request_callback,
	}

	cid := strings.clone_to_cstring(plugin_id, allocator)
	defer delete(cid, allocator)

	plugin := mod.factory.create_plugin(mod.factory, &inst.clap_host, cid)
	if plugin == nil {
		return nil, .Create_Failed
	}
	if !valid_plugin_table(plugin) {
		if plugin.destroy != nil {
			plugin.destroy(plugin)
		}
		return nil, .Invalid_Plugin_Table
	}

	returned_id, valid_id := bounded_cstr(plugin.desc.id, true)
	if !valid_id || returned_id != plugin_id {
		plugin.destroy(plugin)
		return nil, .Unexpected_Descriptor
	}
	if !plugin.init(plugin) {
		// Per CLAP plugin.h: if init() returns false, host must destroy the instance.
		plugin.destroy(plugin)
		return nil, .Init_Failed
	}

	inst.plugin = plugin
	inst.desc_id = mod.descriptors[matched_idx].id
	inst.desc_name = mod.descriptors[matched_idx].name

	if raw_params := plugin.get_extension(plugin, EXT_PARAMS); raw_params != nil {
		p := (^Plugin_Params)(raw_params)
		if p.count != nil && p.get_info != nil && p.get_value != nil && p.flush != nil {
			inst.params = p
		}
	}
	if raw_audio := plugin.get_extension(plugin, EXT_AUDIO_PORTS); raw_audio != nil {
		ap := (^Plugin_Audio_Ports)(raw_audio)
		if ap.count != nil && ap.get != nil {
			inst.audio_ports = ap
		}
	}
	if raw_notes := plugin.get_extension(plugin, EXT_NOTE_PORTS); raw_notes != nil {
		np := (^Plugin_Note_Ports)(raw_notes)
		if np.count != nil && np.get != nil {
			inst.note_ports = np
		}
	}

	caps, caps_err := probe_ports(inst, mod.descriptors[matched_idx])
	if caps_err != .None {
		plugin.destroy(plugin)
		return nil, caps_err
	}
	inst.ports = caps
	inst.state = .Initialized
	mod.active_instances += 1
	ok_return = true
	return inst, .None
}

instance_id :: proc(inst: ^Instance) -> string {
	if inst == nil {return ""}
	return inst.desc_id
}

instance_name :: proc(inst: ^Instance) -> string {
	if inst == nil {return ""}
	return inst.desc_name
}

instance_state :: proc(inst: ^Instance) -> State {
	if inst == nil {return .Uninitialized}
	return inst.state
}

instance_ports :: proc(inst: ^Instance) -> Port_Caps {
	if inst == nil {return {}}
	return inst.ports
}

activate :: proc(inst: ^Instance, sample_rate: f64, min_frames: u32, max_frames: u32) -> Error {
	if inst == nil {return .Invalid_Argument}
	if inst.state != .Initialized {return .Invalid_State}
	if !is_finite(sample_rate) || sample_rate < MIN_SAMPLE_RATE || sample_rate > MAX_SAMPLE_RATE {
		return .Invalid_Argument
	}
	if min_frames < 1 || max_frames < min_frames || max_frames > MAX_BLOCK_FRAMES {
		return .Invalid_Argument
	}
	if !inst.plugin.activate(inst.plugin, sample_rate, min_frames, max_frames) {
		return .Activate_Failed
	}
	inst.sample_rate = sample_rate
	inst.min_frames = min_frames
	inst.max_frames = max_frames
	inst.steady_time = 0
	inst.state = .Active
	return .None
}

start_processing :: proc(inst: ^Instance) -> Error {
	if inst == nil {return .Invalid_Argument}
	if inst.state != .Active {return .Invalid_State}
	if !inst.plugin.start_processing(inst.plugin) {
		return .Start_Processing_Failed
	}
	inst.state = .Processing
	return .None
}

stop_processing :: proc(inst: ^Instance) -> Error {
	if inst == nil {return .Invalid_Argument}
	if inst.state != .Processing {return .Invalid_State}
	inst.plugin.stop_processing(inst.plugin)
	inst.state = .Active
	return .None
}

reset :: proc(inst: ^Instance) -> Error {
	if inst == nil {return .Invalid_Argument}
	if inst.state != .Active && inst.state != .Processing {return .Invalid_State}
	inst.plugin.reset(inst.plugin)
	return .None
}

deactivate :: proc(inst: ^Instance) -> Error {
	if inst == nil {return .Invalid_Argument}
	if inst.state != .Active {return .Invalid_State}
	inst.plugin.deactivate(inst.plugin)
	inst.sample_rate = 0
	inst.min_frames = 0
	inst.max_frames = 0
	inst.state = .Initialized
	return .None
}

// Destroy a deactivated plugin instance and release host storage.
destroy :: proc(inst: ^Instance) -> Error {
	if inst == nil {return .Invalid_Argument}
	if inst.state != .Initialized {return .Invalid_State}
	inst.plugin.destroy(inst.plugin)
	if inst.mod != nil && inst.mod.active_instances > 0 {
		inst.mod.active_instances -= 1
	}
	allocator := inst.allocator
	free_instance_host_strings(inst)
	inst.state = .Destroyed
	inst^ = {}
	free(inst, allocator)
	return .None
}

// Safely stop, deactivate, and destroy an instance in any live state.
teardown :: proc(inst: ^Instance) -> Error {
	if inst == nil {return .Invalid_Argument}
	if inst.state == .Processing {
		_ = stop_processing(inst)
	}
	if inst.state == .Active {
		_ = deactivate(inst)
	}
	return destroy(inst)
}

param_count :: proc(inst: ^Instance) -> (int, Error) {
	if inst == nil {return 0, .Invalid_Argument}
	if inst.state != .Initialized && inst.state != .Active {return 0, .Invalid_State}
	if inst.params == nil {return 0, .Unsupported_Extension}
	n := inst.params.count(inst.plugin)
	if n > MAX_PARAMS {return 0, .Out_Of_Range}
	return int(n), .None
}

param_info :: proc(inst: ^Instance, index: int) -> (Param_Info, Error) {
	if inst == nil {return {}, .Invalid_Argument}
	if inst.state != .Initialized && inst.state != .Active {return {}, .Invalid_State}
	if inst.params == nil {return {}, .Unsupported_Extension}
	count := inst.params.count(inst.plugin)
	if index < 0 || index >= int(count) || count > MAX_PARAMS {return {}, .Out_Of_Range}

	raw: Param_Info_ABI
	if !inst.params.get_info(inst.plugin, u32(index), &raw) {
		return {}, .Param_Query_Failed
	}
	if raw.id == INVALID_ID ||
	   !is_finite(raw.min_value) ||
	   !is_finite(raw.max_value) ||
	   !is_finite(raw.default_value) ||
	   raw.max_value < raw.min_value {
		return {}, .Param_Query_Failed
	}

	name_len := bounded_cstr_len(raw.name[:])
	module_len := bounded_cstr_len(raw.module[:])
	if !utf8.valid_string(string(raw.name[:name_len])) ||
	   !utf8.valid_string(string(raw.module[:module_len])) {
		return {}, .Param_Query_Failed
	}

	info := Param_Info {
		id            = raw.id,
		flags         = raw.flags,
		cookie        = raw.cookie,
		min_value     = raw.min_value,
		max_value     = raw.max_value,
		default_value = raw.default_value,
		name_buf      = raw.name,
		name_len      = name_len,
		module_buf    = raw.module,
		module_len    = module_len,
	}
	return info, .None
}

param_value :: proc(inst: ^Instance, param_id: Id) -> (f64, Error) {
	if inst == nil || param_id == INVALID_ID {return 0, .Invalid_Argument}
	if inst.state != .Initialized && inst.state != .Active {return 0, .Invalid_State}
	if inst.params == nil {return 0, .Unsupported_Extension}
	val: f64
	if !inst.params.get_value(inst.plugin, param_id, &val) || !is_finite(val) {
		return 0, .Param_Query_Failed
	}
	return val, .None
}

// Flush parameter events while not processing (deactivated or active-idle).
// Performs no heap allocations.
flush_params :: proc(
	inst: ^Instance,
	in_events: []Param_Event,
	out_events: []Event = nil,
) -> (
	out_written: int,
	out_dropped: int,
	err: Error,
) {
	if inst == nil {return 0, 0, .Invalid_Argument}
	if inst.state != .Initialized && inst.state != .Active {return 0, 0, .Invalid_State}
	if inst.params == nil {return 0, 0, .Unsupported_Extension}
	if len(in_events) > MAX_EVENTS_PER_BLOCK {return 0, 0, .Event_Invalid}

	for ev, i in in_events {
		if ev.param_id == INVALID_ID || !is_finite(ev.value) || ev.sample_offset != 0 {
			return 0, 0, .Event_Invalid
		}
		inst.in_storage[i].param_value = Event_Param_Value {
			header = Event_Header {
				size = size_of(Event_Param_Value),
				time = 0,
				space_id = CORE_EVENT_SPACE_ID,
				type = EVENT_PARAM_VALUE,
				flags = ev.flags,
			},
			param_id = ev.param_id,
			cookie = ev.cookie,
			note_id = -1,
			port_index = -1,
			channel = -1,
			key = -1,
			value = ev.value,
		}
	}

	in_state := Event_List_State {
		slots = &inst.in_storage,
		count = u32(len(in_events)),
	}
	out_state := Event_List_State {
		slots = &inst.out_storage,
		count = 0,
	}
	in_list := Input_Events {
		ctx  = &in_state,
		size = input_events_size,
		get  = input_events_get,
	}
	out_list := Output_Events {
		ctx      = &out_state,
		try_push = output_events_try_push,
	}

	inst.params.flush(inst.plugin, &in_list, &out_list)
	written, dropped := decode_output_events(&out_state, out_events)
	return written, dropped, .None
}

// Process one stereo planar f32 audio block with optional input/output events.
// Pass identical left/right slices for input and output for in-place processing
// (validated against audio-ports in_place_pair). For instruments with 0 audio
// inputs, pass an empty Stereo_Buffer{} as input. Performs zero allocations.
process :: proc(
	inst: ^Instance,
	frames: u32,
	input: Stereo_Buffer,
	output: Stereo_Buffer,
	in_events: []Event = nil,
	out_events: []Event = nil,
	transport: ^Event_Transport = nil,
) -> (
	res: Process_Result,
	err: Error,
) {
	if inst == nil {return {}, .Invalid_Argument}
	if inst.state != .Processing {return {}, .Invalid_State}
	if frames < inst.min_frames || frames > inst.max_frames {return {}, .Buffer_Invalid}

	n := int(frames)
	if !valid_stereo_slice(output, n) {return {}, .Buffer_Invalid}

	has_input := len(input.left) > 0 || len(input.right) > 0
	if inst.ports.audio_in_count > 0 && !has_input {
		return {}, .Missing_Audio_Input
	}
	if inst.ports.audio_in_count == 0 && has_input {
		return {}, .Unexpected_Audio_Input
	}

	in_ptrs: [2][^]f32
	out_ptrs := [2][^]f32{raw_data(output.left), raw_data(output.right)}
	in_buf: Audio_Buffer
	out_buf := Audio_Buffer {
		data32        = raw_data(out_ptrs[:]),
		channel_count = 2,
	}

	if has_input {
		if !valid_stereo_slice(input, n) {return {}, .Buffer_Invalid}
		is_exact_in_place :=
			raw_data(input.left) == raw_data(output.left) &&
			raw_data(input.right) == raw_data(output.right)
		if is_exact_in_place {
			if !inst.ports.supports_in_place {
				return {}, .In_Place_Unsupported
			}
		} else if slices_overlap(input.left, output.left) ||
		   slices_overlap(input.left, output.right) ||
		   slices_overlap(input.right, output.left) ||
		   slices_overlap(input.right, output.right) {
			return {}, .Buffer_Invalid
		}
		in_ptrs = [2][^]f32{raw_data(input.left), raw_data(input.right)}
		in_buf = Audio_Buffer {
			data32        = raw_data(in_ptrs[:]),
			channel_count = 2,
		}
	}

	in_count, ev_err := encode_input_events(inst, frames, in_events)
	if ev_err != .None {return {}, ev_err}

	in_state := Event_List_State {
		slots = &inst.in_storage,
		count = in_count,
	}
	out_state := Event_List_State {
		slots = &inst.out_storage,
		count = 0,
	}
	in_list := Input_Events {
		ctx  = &in_state,
		size = input_events_size,
		get  = input_events_get,
	}
	out_list := Output_Events {
		ctx      = &out_state,
		try_push = output_events_try_push,
	}

	proc_data := Process {
		steady_time         = inst.steady_time,
		frames_count        = frames,
		transport           = transport,
		audio_inputs        = &in_buf if has_input else nil,
		audio_outputs       = &out_buf,
		audio_inputs_count  = 1 if has_input else 0,
		audio_outputs_count = 1,
		in_events           = &in_list,
		out_events          = &out_list,
	}

	status := inst.plugin.process(inst.plugin, &proc_data)
	inst.steady_time += i64(frames)

	written, dropped := decode_output_events(&out_state, out_events)
	res = Process_Result {
		status      = status,
		out_written = written,
		out_dropped = dropped,
	}
	if status < .Continue || status > .Sleep {
		return res, .Process_Error
	}
	return res, .None
}

take_host_requests :: proc(inst: ^Instance) -> Host_Requests {
	if inst == nil {return {}}
	return Host_Requests {
		restart_requested = intrinsics.atomic_exchange(&inst.req_restart, 0) != 0,
		process_requested = intrinsics.atomic_exchange(&inst.req_process, 0) != 0,
		callback_requested = intrinsics.atomic_exchange(&inst.req_callback, 0) != 0,
		params_flush_requested = intrinsics.atomic_exchange(&inst.req_params_flush, 0) != 0,
		params_rescan_flags = intrinsics.atomic_exchange(&inst.req_params_rescan, 0),
	}
}

dispatch_main_thread_callback :: proc(inst: ^Instance) -> Error {
	if inst == nil {return .Invalid_Argument}
	// In the isolated host, the main thread doubles as the processing
	// thread. Call only between blocks, never from a plug-in callback.
	if inst.state != .Initialized && inst.state != .Active && inst.state != .Processing {
		return .Invalid_State
	}
	inst.plugin.on_main_thread(inst.plugin)
	return .None
}

// Initialization and state loading can request rescans. The host probes
// ports and reads parameters before activation. Preserve pending callbacks
// and flushes and catch further structural changes during setup.
begin_discovery :: proc(inst: ^Instance) {
	intrinsics.atomic_store(&inst.req_restart, 0)
	intrinsics.atomic_store(&inst.req_params_rescan, 0)
}

// INFO only updates presentation (name, module, periodic, hidden).
// Critical changes to IDs, steps, ranges or writability require ALL.
requires_reopen :: proc(req: Host_Requests) -> bool {
	return req.restart_requested || req.params_rescan_flags & PARAM_RESCAN_ALL != 0
}

Service_Result :: enum {
	Ready,
	Invalid_State,
	Restart_Requested,
	Parameters_Changed,
}

// The regular process call satisfies request_process and request_flush.
// Run at most one main-thread callback per block. A changed layout or
// parameter definition invalidates the prepared buffers or control map.
service_live :: proc(inst: ^Instance) -> Service_Result {
	if inst == nil || inst.state != .Processing {return .Invalid_State}
	req := take_host_requests(inst)
	if req.restart_requested {return .Restart_Requested}
	if req.params_rescan_flags & PARAM_RESCAN_ALL != 0 {return .Parameters_Changed}
	if req.callback_requested {
		if dispatch_main_thread_callback(inst) != .None {return .Invalid_State}
		if intrinsics.atomic_load(&inst.req_restart) != 0 {return .Restart_Requested}
		if intrinsics.atomic_load(&inst.req_params_rescan) & PARAM_RESCAN_ALL != 0 {
			return .Parameters_Changed
		}
	}
	return .Ready
}

// --- Internal helpers ---

@(private = "file")
host_params_ext := Host_Params {
	rescan        = host_params_rescan,
	clear         = host_params_clear,
	request_flush = host_params_request_flush,
}

@(private = "file")
host_audio_ports_ext := Host_Audio_Ports {
	is_rescan_flag_supported = host_audio_ports_is_rescan_flag_supported,
	rescan                   = host_audio_ports_rescan,
}

@(private = "file")
host_note_ports_ext := Host_Note_Ports {
	supported_dialects = host_note_ports_supported_dialects,
	rescan             = host_note_ports_rescan,
}

@(private = "file")
host_get_extension :: proc "c" (host: ^Host, extension_id: cstring) -> rawptr {
	if host == nil || extension_id == nil {return nil}
	id := string(extension_id)
	if host.host_data != nil && editor_of(host) != nil {
		if id == "clap.gui" {return &gui_host}
		when eventloop.SUPPORTED {
			if id == "clap.posix-fd-support" {return &fd_host}
		}
		if id == "clap.timer-support" {return &timer_host}
	}
	if id == EXT_PARAMS {return &host_params_ext}
	if id == EXT_AUDIO_PORTS {return &host_audio_ports_ext}
	if id == EXT_NOTE_PORTS {return &host_note_ports_ext}
	return nil
}

@(private = "file")
host_request_restart :: proc "c" (host: ^Host) {
	if host == nil || host.host_data == nil {return}
	inst := (^Instance)(host.host_data)
	intrinsics.atomic_store(&inst.req_restart, 1)
}

@(private = "file")
host_request_process :: proc "c" (host: ^Host) {
	if host == nil || host.host_data == nil {return}
	inst := (^Instance)(host.host_data)
	intrinsics.atomic_store(&inst.req_process, 1)
}

@(private = "file")
host_request_callback :: proc "c" (host: ^Host) {
	if host == nil || host.host_data == nil {return}
	inst := (^Instance)(host.host_data)
	intrinsics.atomic_store(&inst.req_callback, 1)
}

@(private = "file")
host_params_rescan :: proc "c" (host: ^Host, flags: Param_Rescan_Flags) {
	if host == nil || host.host_data == nil {return}
	inst := (^Instance)(host.host_data)
	intrinsics.atomic_or(&inst.req_params_rescan, flags)
}

@(private = "file")
host_params_clear :: proc "c" (host: ^Host, param_id: Id, flags: Param_Clear_Flags) {
	_ = host
	_ = param_id
	_ = flags
}

@(private = "file")
host_params_request_flush :: proc "c" (host: ^Host) {
	if host == nil || host.host_data == nil {return}
	inst := (^Instance)(host.host_data)
	intrinsics.atomic_store(&inst.req_params_flush, 1)
}

@(private = "file")
host_audio_ports_is_rescan_flag_supported :: proc "c" (host: ^Host, flag: u32) -> bool {
	_ = host
	_ = flag
	return false
}

@(private = "file")
host_audio_ports_rescan :: proc "c" (host: ^Host, flags: u32) {
	_ = host
	_ = flags
}

@(private = "file")
host_note_ports_supported_dialects :: proc "c" (host: ^Host) -> u32 {
	_ = host
	return NOTE_DIALECT_CLAP | NOTE_DIALECT_MIDI
}

@(private = "file")
host_note_ports_rescan :: proc "c" (host: ^Host, flags: u32) {
	if flags & NOTE_PORTS_RESCAN_ALL != 0 {host_request_restart(host)}
}

@(private = "file")
input_events_size :: proc "c" (list: ^Input_Events) -> u32 {
	if list == nil || list.ctx == nil {return 0}
	st := (^Event_List_State)(list.ctx)
	return st.count
}

@(private = "file")
input_events_get :: proc "c" (list: ^Input_Events, index: u32) -> ^Event_Header {
	if list == nil || list.ctx == nil {return nil}
	st := (^Event_List_State)(list.ctx)
	if index >= st.count || index >= MAX_EVENTS_PER_BLOCK {return nil}
	return &st.slots[index].header
}

@(private = "file")
output_events_try_push :: proc "c" (list: ^Output_Events, event: ^Event_Header) -> bool {
	if list == nil || list.ctx == nil || event == nil {return false}
	st := (^Event_List_State)(list.ctx)
	if st.count >= MAX_EVENTS_PER_BLOCK {
		st.dropped += 1
		return false
	}
	if event.space_id != CORE_EVENT_SPACE_ID || event.size < size_of(Event_Header) {
		return false
	}

	switch event.type {
	case EVENT_PARAM_VALUE:
		if event.size < size_of(Event_Param_Value) {return false}
		src := (^Event_Param_Value)(event)
		if src.param_id == INVALID_ID || !is_finite(src.value) {return false}
		st.slots[st.count].param_value = src^
		st.count += 1
		return true
	case EVENT_NOTE_ON, EVENT_NOTE_OFF, EVENT_NOTE_CHOKE, EVENT_NOTE_END:
		if event.size < size_of(Event_Note) {return false}
		src := (^Event_Note)(event)
		if !is_finite(src.velocity) {return false}
		st.slots[st.count].note = src^
		st.count += 1
		return true
	case:
		return false
	}
}

@(private = "file")
encode_input_events :: proc(inst: ^Instance, frames: u32, events: []Event) -> (u32, Error) {
	if len(events) > MAX_EVENTS_PER_BLOCK {return 0, .Event_Invalid}
	prev_time: u32 = 0
	for ev, i in events {
		switch e in ev {
		case Param_Event:
			if e.sample_offset >= frames ||
			   (i > 0 && e.sample_offset < prev_time) ||
			   e.param_id == INVALID_ID ||
			   !is_finite(e.value) {
				return 0, .Event_Invalid
			}
			prev_time = e.sample_offset
			inst.in_storage[i].param_value = Event_Param_Value {
				header = Event_Header {
					size = size_of(Event_Param_Value),
					time = e.sample_offset,
					space_id = CORE_EVENT_SPACE_ID,
					type = EVENT_PARAM_VALUE,
					flags = e.flags,
				},
				param_id = e.param_id,
				cookie = e.cookie,
				note_id = -1,
				port_index = -1,
				channel = -1,
				key = -1,
				value = e.value,
			}
		case Midi_Event:
			if !inst.ports.supports_midi ||
			   e.sample_offset >= frames ||
			   e.sample_offset < prev_time {
				return 0, .Event_Invalid
			}
			prev_time = e.sample_offset
			inst.in_storage[i].midi = {
				header = {
					size = size_of(Event_Midi),
					time = e.sample_offset,
					type = EVENT_MIDI,
					flags = e.flags,
				},
				data = e.data,
			}
		case Note_Event:
			if e.sample_offset >= frames || (i > 0 && e.sample_offset < prev_time) {
				return 0, .Event_Invalid
			}
			if !valid_note_event(e) {
				return 0, .Event_Invalid
			}
			prev_time = e.sample_offset
			if inst.ports.note_dialect == NOTE_DIALECT_MIDI {
				// MIDI 1.0 addresses notes by key and channel only. Keep
				// simultaneous off/on pairs in the caller's original order.
				if e.port_index != 0 ||
				   e.channel < 0 ||
				   e.key < 0 ||
				   (e.kind != .Note_On && e.kind != .Note_Off) {return 0, .Event_Invalid}
				status: u8 = 0x90 if e.kind == .Note_On else 0x80
				velocity := u8(math.round(e.velocity * 127))
				if e.kind == .Note_On {velocity = max(velocity, 1)}
				inst.in_storage[i].midi = {
					header = {
						size = size_of(Event_Midi),
						time = e.sample_offset,
						type = EVENT_MIDI,
						flags = e.flags,
					},
					data = {status | u8(e.channel), u8(e.key), velocity},
				}
				continue
			}
			inst.in_storage[i].note = Event_Note {
				header = Event_Header {
					size = size_of(Event_Note),
					time = e.sample_offset,
					space_id = CORE_EVENT_SPACE_ID,
					type = u16(e.kind),
					flags = e.flags,
				},
				note_id = e.note_id,
				port_index = e.port_index,
				channel = e.channel,
				key = e.key,
				velocity = e.velocity,
			}
		}
	}
	return u32(len(events)), .None
}

@(private = "file")
decode_output_events :: proc(st: ^Event_List_State, dst: []Event) -> (written: int, dropped: int) {
	dropped = int(st.dropped)
	total := int(st.count)
	for i in 0 ..< total {
		if written >= len(dst) {
			dropped += total - i
			break
		}
		slot := &st.slots[i]
		switch slot.header.type {
		case EVENT_PARAM_VALUE:
			pv := slot.param_value
			dst[written] = Param_Event {
				sample_offset = pv.header.time,
				param_id      = pv.param_id,
				value         = pv.value,
				cookie        = pv.cookie,
				flags         = pv.header.flags,
			}
			written += 1
		case EVENT_NOTE_ON, EVENT_NOTE_OFF, EVENT_NOTE_CHOKE, EVENT_NOTE_END:
			ne := slot.note
			dst[written] = Note_Event {
				sample_offset = ne.header.time,
				kind          = Note_Event_Kind(ne.header.type),
				flags         = ne.header.flags,
				note_id       = ne.note_id,
				port_index    = ne.port_index,
				channel       = ne.channel,
				key           = ne.key,
				velocity      = ne.velocity,
			}
			written += 1
		}
	}
	return written, dropped
}

@(private = "file")
valid_note_event :: proc(e: Note_Event) -> bool {
	if e.note_id < -1 {return false}
	if !is_finite(e.velocity) || e.velocity < 0.0 || e.velocity > 1.0 {return false}
	switch e.kind {
	case .Note_On:
		if e.port_index < 0 || e.channel < 0 || e.channel > 15 || e.key < 0 || e.key > 127 {
			return false
		}
	case .Note_Off, .Note_Choke, .Note_End:
		if e.port_index < -1 || e.channel < -1 || e.channel > 15 || e.key < -1 || e.key > 127 {
			return false
		}
	case:
		return false
	}
	return true
}

@(private)
probe_ports :: proc(inst: ^Instance, desc: Descriptor) -> (Port_Caps, Error) {
	caps: Port_Caps
	if inst.note_ports != nil {
		caps.note_in_count = inst.note_ports.count(inst.plugin, true)
		info: Note_Port_Info
		if caps.note_in_count != 0 && inst.note_ports.get(inst.plugin, 0, true, &info) {
			caps.supports_midi = info.supported_dialects & NOTE_DIALECT_MIDI != 0
			if info.supported_dialects & NOTE_DIALECT_CLAP != 0 {
				caps.note_dialect = NOTE_DIALECT_CLAP
			} else if info.supported_dialects & NOTE_DIALECT_MIDI != 0 {
				caps.note_dialect = NOTE_DIALECT_MIDI
			}
		}
	}
	if inst.audio_ports == nil {
		// Minimal fallback when audio-ports extension is absent.
		caps.audio_out_count = 1
		caps.audio_in_count = 0 if desc.is_instrument && !desc.is_audio_effect else 1
		caps.supports_in_place = false
		return caps, .None
	}

	in_count := inst.audio_ports.count(inst.plugin, true)
	out_count := inst.audio_ports.count(inst.plugin, false)
	if out_count != 1 || in_count > 1 {
		return {}, .Unsupported_Port_Layout
	}

	out_info: Audio_Port_Info
	if !inst.audio_ports.get(inst.plugin, 0, false, &out_info) || out_info.channel_count != 2 {
		return {}, .Unsupported_Port_Layout
	}

	caps.audio_in_count = in_count
	caps.audio_out_count = out_count

	if in_count == 1 {
		in_info: Audio_Port_Info
		if !inst.audio_ports.get(inst.plugin, 0, true, &in_info) || in_info.channel_count != 2 {
			return {}, .Unsupported_Port_Layout
		}
		caps.supports_in_place =
			in_info.in_place_pair != INVALID_ID &&
			in_info.in_place_pair == out_info.id &&
			out_info.in_place_pair == in_info.id
	}
	return caps, .None
}

@(private = "file")
valid_plugin_table :: proc(p: ^Plugin) -> bool {
	return(
		p != nil &&
		p.desc != nil &&
		p.init != nil &&
		p.destroy != nil &&
		p.activate != nil &&
		p.deactivate != nil &&
		p.start_processing != nil &&
		p.stop_processing != nil &&
		p.reset != nil &&
		p.process != nil &&
		p.get_extension != nil &&
		p.on_main_thread != nil \
	)
}

@(private = "file")
copy_descriptor :: proc(
	raw: ^Plugin_Descriptor,
	allocator: mem.Allocator,
) -> (
	d: Descriptor,
	err: Error,
) {
	if raw == nil || !version_is_compatible(raw.clap_version) {
		return {}, .Invalid_Descriptor
	}
	id_str, id_ok := bounded_cstr(raw.id, true)
	name_str, name_ok := bounded_cstr(raw.name, true)
	vendor_str, vendor_ok := bounded_cstr(raw.vendor, false)
	version_str, version_ok := bounded_cstr(raw.version, false)
	if !id_ok || !name_ok || !vendor_ok || !version_ok {
		return {}, .Invalid_Descriptor
	}

	is_inst := false
	is_fx := false
	if raw.features != nil {
		for i in 0 ..< MAX_FEATURES_PER_DESCRIPTOR {
			feat_c := raw.features[i]
			if feat_c == nil {break}
			feat, fok := bounded_cstr(feat_c, false)
			if !fok {return {}, .Invalid_Descriptor}
			if feat == FEATURE_INSTRUMENT {is_inst = true}
			if feat == FEATURE_AUDIO_EFFECT {is_fx = true}
		}
	}

	return Descriptor {
			id = strings.clone(id_str, allocator),
			name = strings.clone(name_str, allocator),
			vendor = strings.clone(vendor_str, allocator),
			version = strings.clone(version_str, allocator),
			is_instrument = is_inst,
			is_audio_effect = is_fx,
		},
		.None
}

@(private = "file")
free_descriptor :: proc(d: ^Descriptor, allocator: mem.Allocator) {
	delete(d.id, allocator)
	delete(d.name, allocator)
	delete(d.vendor, allocator)
	delete(d.version, allocator)
	d^ = {}
}

@(private = "file")
free_instance_host_strings :: proc(inst: ^Instance) {
	delete(inst.host_name, inst.allocator)
	delete(inst.host_vendor, inst.allocator)
	delete(inst.host_url, inst.allocator)
	delete(inst.host_version, inst.allocator)
}

@(private = "file")
bounded_cstr :: proc(c: cstring, required: bool) -> (string, bool) {
	if c == nil {
		return "", !required
	}
	bytes := ([^]u8)(c)
	n := 0
	for n < MAX_DESCRIPTOR_STRING && bytes[n] != 0 {
		n += 1
	}
	if n == MAX_DESCRIPTOR_STRING && bytes[n] != 0 {
		return "", false
	}
	if required && n == 0 {
		return "", false
	}
	s := string(bytes[:n])
	if !utf8.valid_string(s) {
		return "", false
	}
	return s, true
}

@(private = "file")
bounded_cstr_len :: proc(buf: []u8) -> int {
	for b, i in buf {
		if b == 0 {return i}
	}
	return len(buf)
}

@(private = "file")
valid_host_field :: proc(s: string, required: bool) -> bool {
	if required && len(s) == 0 {return false}
	if len(s) > MAX_DESCRIPTOR_STRING {return false}
	return utf8.valid_string(s) && !strings.contains(s, "\x00")
}

@(private = "file")
valid_stereo_slice :: proc(buf: Stereo_Buffer, frames: int) -> bool {
	if len(buf.left) != frames || len(buf.right) != frames {return false}
	if raw_data(buf.left) == nil || raw_data(buf.right) == nil {return false}
	if slices_overlap(buf.left, buf.right) {return false}
	return true
}

slices_overlap :: proc(a, b: []f32) -> bool {
	if len(a) == 0 || len(b) == 0 {return false}
	a0 := uintptr(raw_data(a))
	a1 := a0 + uintptr(len(a) * size_of(f32))
	b0 := uintptr(raw_data(b))
	b1 := b0 + uintptr(len(b) * size_of(f32))
	return a0 < b1 && b0 < a1
}

@(private = "file")
is_finite :: proc "contextless" (v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v, 0)
}
