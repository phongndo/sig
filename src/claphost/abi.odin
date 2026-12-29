// Pure Odin C-ABI definitions for CLAP 1.2.10 (free-audio/clap, MIT).
// Verified against the upstream CLAP 1.2.10 headers. See THIRD_PARTY.md.
package claphost

CLAP_VERSION_MAJOR :: u32(1)
CLAP_VERSION_MINOR :: u32(2)
CLAP_VERSION_REVISION :: u32(10)

Version :: struct {
	major:    u32,
	minor:    u32,
	revision: u32,
}

CLAP_VERSION :: Version{CLAP_VERSION_MAJOR, CLAP_VERSION_MINOR, CLAP_VERSION_REVISION}

version_is_compatible :: proc "contextless" (v: Version) -> bool {
	return v.major >= 1
}

Id :: u32
INVALID_ID :: max(u32)

Beattime :: i64
Sectime :: i64
BEATTIME_FACTOR :: i64(1) << 31
SECTIME_FACTOR :: i64(1) << 31

NAME_SIZE :: 256
PATH_SIZE :: 1024

PLUGIN_FACTORY_ID :: "clap.plugin-factory"
EXT_PARAMS :: "clap.params"
EXT_AUDIO_PORTS :: "clap.audio-ports"
EXT_NOTE_PORTS :: "clap.note-ports"

PORT_MONO :: "mono"
PORT_STEREO :: "stereo"

FEATURE_INSTRUMENT :: "instrument"
FEATURE_AUDIO_EFFECT :: "audio-effect"
FEATURE_NOTE_EFFECT :: "note-effect"
FEATURE_SYNTHESIZER :: "synthesizer"
FEATURE_STEREO :: "stereo"

Plugin_Entry :: struct {
	clap_version: Version,
	init:         proc "c" (plugin_path: cstring) -> bool,
	deinit:       proc "c" (),
	get_factory:  proc "c" (factory_id: cstring) -> rawptr,
}

Host :: struct {
	clap_version:     Version,
	host_data:        rawptr,
	name:             cstring,
	vendor:           cstring,
	url:              cstring,
	version:          cstring,
	get_extension:    proc "c" (host: ^Host, extension_id: cstring) -> rawptr,
	request_restart:  proc "c" (host: ^Host),
	request_process:  proc "c" (host: ^Host),
	request_callback: proc "c" (host: ^Host),
}

Plugin_Descriptor :: struct {
	clap_version: Version,
	id:           cstring,
	name:         cstring,
	vendor:       cstring,
	url:          cstring,
	manual_url:   cstring,
	support_url:  cstring,
	version:      cstring,
	description:  cstring,
	features:     [^]cstring,
}

Process_Status :: enum i32 {
	Error                 = 0,
	Continue              = 1,
	Continue_If_Not_Quiet = 2,
	Tail                  = 3,
	Sleep                 = 4,
}

Plugin :: struct {
	desc:             ^Plugin_Descriptor,
	plugin_data:      rawptr,
	init:             proc "c" (plugin: ^Plugin) -> bool,
	destroy:          proc "c" (plugin: ^Plugin),
	activate:         proc "c" (
		plugin: ^Plugin,
		sample_rate: f64,
		min_frames_count: u32,
		max_frames_count: u32,
	) -> bool,
	deactivate:       proc "c" (plugin: ^Plugin),
	start_processing: proc "c" (plugin: ^Plugin) -> bool,
	stop_processing:  proc "c" (plugin: ^Plugin),
	reset:            proc "c" (plugin: ^Plugin),
	process:          proc "c" (plugin: ^Plugin, process: ^Process) -> Process_Status,
	get_extension:    proc "c" (plugin: ^Plugin, id: cstring) -> rawptr,
	on_main_thread:   proc "c" (plugin: ^Plugin),
}

Plugin_Factory :: struct {
	get_plugin_count:      proc "c" (factory: ^Plugin_Factory) -> u32,
	get_plugin_descriptor: proc "c" (factory: ^Plugin_Factory, index: u32) -> ^Plugin_Descriptor,
	create_plugin:         proc "c" (
		factory: ^Plugin_Factory,
		host: ^Host,
		plugin_id: cstring,
	) -> ^Plugin,
}

Audio_Buffer :: struct {
	data32:        [^][^]f32,
	data64:        [^][^]f64,
	channel_count: u32,
	latency:       u32,
	constant_mask: u64,
}

CORE_EVENT_SPACE_ID :: u16(0)

EVENT_IS_LIVE :: u32(1) << 0
EVENT_DONT_RECORD :: u32(1) << 1

EVENT_NOTE_ON :: u16(0)
EVENT_NOTE_OFF :: u16(1)
EVENT_NOTE_CHOKE :: u16(2)
EVENT_NOTE_END :: u16(3)
EVENT_NOTE_EXPRESSION :: u16(4)
EVENT_PARAM_VALUE :: u16(5)
EVENT_PARAM_MOD :: u16(6)
EVENT_PARAM_GESTURE_BEGIN :: u16(7)
EVENT_PARAM_GESTURE_END :: u16(8)
EVENT_TRANSPORT :: u16(9)
EVENT_MIDI :: u16(10)
EVENT_MIDI_SYSEX :: u16(11)
EVENT_MIDI2 :: u16(12)

Event_Header :: struct {
	size:     u32,
	time:     u32,
	space_id: u16,
	type:     u16,
	flags:    u32,
}

Event_Midi :: struct {
	header:     Event_Header,
	port_index: u16,
	data:       [3]u8,
}

Event_Note :: struct {
	header:     Event_Header,
	note_id:    i32,
	port_index: i16,
	channel:    i16,
	key:        i16,
	velocity:   f64,
}

Event_Param_Value :: struct {
	header:     Event_Header,
	param_id:   Id,
	cookie:     rawptr,
	note_id:    i32,
	port_index: i16,
	channel:    i16,
	key:        i16,
	value:      f64,
}

Event_Param_Mod :: struct {
	header:     Event_Header,
	param_id:   Id,
	cookie:     rawptr,
	note_id:    i32,
	port_index: i16,
	channel:    i16,
	key:        i16,
	amount:     f64,
}

Event_Param_Gesture :: struct {
	header:   Event_Header,
	param_id: Id,
}

Event_Transport :: struct {
	header:             Event_Header,
	flags:              u32,
	song_pos_beats:     Beattime,
	song_pos_seconds:   Sectime,
	tempo:              f64,
	tempo_inc:          f64,
	loop_start_beats:   Beattime,
	loop_end_beats:     Beattime,
	loop_start_seconds: Sectime,
	loop_end_seconds:   Sectime,
	bar_start:          Beattime,
	bar_number:         i32,
	tsig_num:           u16,
	tsig_denom:         u16,
}

Input_Events :: struct {
	ctx:  rawptr,
	size: proc "c" (list: ^Input_Events) -> u32,
	get:  proc "c" (list: ^Input_Events, index: u32) -> ^Event_Header,
}

Output_Events :: struct {
	ctx:      rawptr,
	try_push: proc "c" (list: ^Output_Events, event: ^Event_Header) -> bool,
}

Process :: struct {
	steady_time:         i64,
	frames_count:        u32,
	transport:           ^Event_Transport,
	audio_inputs:        [^]Audio_Buffer,
	audio_outputs:       [^]Audio_Buffer,
	audio_inputs_count:  u32,
	audio_outputs_count: u32,
	in_events:           ^Input_Events,
	out_events:          ^Output_Events,
}

PARAM_IS_STEPPED :: u32(1) << 0
PARAM_IS_PERIODIC :: u32(1) << 1
PARAM_IS_HIDDEN :: u32(1) << 2
PARAM_IS_READONLY :: u32(1) << 3
PARAM_IS_BYPASS :: u32(1) << 4
PARAM_IS_AUTOMATABLE :: u32(1) << 5
PARAM_IS_AUTOMATABLE_PER_NOTE_ID :: u32(1) << 6
PARAM_IS_AUTOMATABLE_PER_KEY :: u32(1) << 7
PARAM_IS_AUTOMATABLE_PER_CHANNEL :: u32(1) << 8
PARAM_IS_AUTOMATABLE_PER_PORT :: u32(1) << 9
PARAM_IS_MODULATABLE :: u32(1) << 10
PARAM_IS_MODULATABLE_PER_NOTE_ID :: u32(1) << 11
PARAM_IS_MODULATABLE_PER_KEY :: u32(1) << 12
PARAM_IS_MODULATABLE_PER_CHANNEL :: u32(1) << 13
PARAM_IS_MODULATABLE_PER_PORT :: u32(1) << 14
PARAM_REQUIRES_PROCESS :: u32(1) << 15
PARAM_IS_ENUM :: u32(1) << 16

Param_Info_Flags :: u32
Param_Rescan_Flags :: u32
Param_Clear_Flags :: u32

PARAM_RESCAN_VALUES :: u32(1) << 0
PARAM_RESCAN_TEXT :: u32(1) << 1
PARAM_RESCAN_INFO :: u32(1) << 2
PARAM_RESCAN_ALL :: u32(1) << 3

PARAM_CLEAR_ALL :: u32(1) << 0
PARAM_CLEAR_AUTOMATIONS :: u32(1) << 1
PARAM_CLEAR_MODULATIONS :: u32(1) << 2

Param_Info_ABI :: struct {
	id:            Id,
	flags:         Param_Info_Flags,
	cookie:        rawptr,
	name:          [NAME_SIZE]u8,
	module:        [PATH_SIZE]u8,
	min_value:     f64,
	max_value:     f64,
	default_value: f64,
}

Plugin_Params :: struct {
	count:         proc "c" (plugin: ^Plugin) -> u32,
	get_info:      proc "c" (
		plugin: ^Plugin,
		param_index: u32,
		param_info: ^Param_Info_ABI,
	) -> bool,
	get_value:     proc "c" (plugin: ^Plugin, param_id: Id, out_value: ^f64) -> bool,
	value_to_text: proc "c" (
		plugin: ^Plugin,
		param_id: Id,
		value: f64,
		out_buffer: [^]u8,
		out_buffer_capacity: u32,
	) -> bool,
	text_to_value: proc "c" (
		plugin: ^Plugin,
		param_id: Id,
		param_value_text: cstring,
		out_value: ^f64,
	) -> bool,
	flush:         proc "c" (
		plugin: ^Plugin,
		in_events: ^Input_Events,
		out_events: ^Output_Events,
	),
}

Host_Params :: struct {
	rescan:        proc "c" (host: ^Host, flags: Param_Rescan_Flags),
	clear:         proc "c" (host: ^Host, param_id: Id, flags: Param_Clear_Flags),
	request_flush: proc "c" (host: ^Host),
}

AUDIO_PORT_IS_MAIN :: u32(1) << 0
AUDIO_PORT_SUPPORTS_64BITS :: u32(1) << 1
AUDIO_PORT_PREFERS_64BITS :: u32(1) << 2
AUDIO_PORT_REQUIRES_COMMON_SAMPLE_SIZE :: u32(1) << 3

AUDIO_PORTS_RESCAN_NAMES :: u32(1) << 0
AUDIO_PORTS_RESCAN_FLAGS :: u32(1) << 1
AUDIO_PORTS_RESCAN_CHANNEL_COUNT :: u32(1) << 2
AUDIO_PORTS_RESCAN_PORT_TYPE :: u32(1) << 3
AUDIO_PORTS_RESCAN_IN_PLACE_PAIR :: u32(1) << 4
AUDIO_PORTS_RESCAN_LIST :: u32(1) << 5

Audio_Port_Info :: struct {
	id:            Id,
	name:          [NAME_SIZE]u8,
	flags:         u32,
	channel_count: u32,
	port_type:     cstring,
	in_place_pair: Id,
}

Plugin_Audio_Ports :: struct {
	count: proc "c" (plugin: ^Plugin, is_input: bool) -> u32,
	get:   proc "c" (plugin: ^Plugin, index: u32, is_input: bool, info: ^Audio_Port_Info) -> bool,
}

Host_Audio_Ports :: struct {
	is_rescan_flag_supported: proc "c" (host: ^Host, flag: u32) -> bool,
	rescan:                   proc "c" (host: ^Host, flags: u32),
}

NOTE_DIALECT_CLAP :: u32(1) << 0
NOTE_DIALECT_MIDI :: u32(1) << 1
NOTE_DIALECT_MIDI_MPE :: u32(1) << 2
NOTE_DIALECT_MIDI2 :: u32(1) << 3

NOTE_PORTS_RESCAN_ALL :: u32(1) << 0
NOTE_PORTS_RESCAN_NAMES :: u32(1) << 1

Note_Port_Info :: struct {
	id:                 Id,
	supported_dialects: u32,
	preferred_dialect:  u32,
	name:               [NAME_SIZE]u8,
}

Plugin_Note_Ports :: struct {
	count: proc "c" (plugin: ^Plugin, is_input: bool) -> u32,
	get:   proc "c" (plugin: ^Plugin, index: u32, is_input: bool, info: ^Note_Port_Info) -> bool,
}

Host_Note_Ports :: struct {
	supported_dialects: proc "c" (host: ^Host) -> u32,
	rescan:             proc "c" (host: ^Host, flags: u32),
}

Plugin_Render :: struct {
	has_hard_realtime_requirement: proc "c" (plugin: ^Plugin) -> bool,
	set:                           proc "c" (plugin: ^Plugin, mode: i32) -> bool,
}

Plugin_Frame_Count :: struct {
	get: proc "c" (plugin: ^Plugin) -> u32,
}
