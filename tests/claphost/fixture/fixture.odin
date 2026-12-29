// Original minimal CLAP 1.2 test fixture compiled as a shared library for tests/claphost.
// Not part of production builds.
package claphost_fixture

import claphost "../../../src/claphost"
import fixture "../../pluginhost"
import "base:runtime"
import "core:strings"

@(private = "file")
Plugin_Kind :: enum {
	None,
	Gain_Effect,
	Tone_Instrument,
	Separate_Effect,
	Fail_Init,
}

@(private = "file")
Fixture_Slot :: struct {
	in_use:              bool,
	kind:                Plugin_Kind,
	midi_only:           bool,
	initialized:         bool,
	active:              bool,
	processing:          bool,
	offline:             bool,
	delay:               [1025][2]f32,
	delay_index:         int,
	timing:              fixture.Timing,
	sample_rate:         f64,
	min_frames:          u32,
	max_frames:          u32,
	param_value:         f64,
	seed:                f64,
	pipe:                fixture.Pipe,
	fd_ready:            bool,
	window_open, update: bool,
	gates:               fixture.Gates,
	callback_pending:    bool,
	soft, refuse_save:   bool,
	main_thread_calls:   u32,
	host:                ^claphost.Host,
	plugin:              claphost.Plugin,
}

@(private = "file")
MAX_SLOTS :: 64

@(private = "file")
g_init_count: i32 = 0
duplicate_class, wrong_class: bool

@(private = "file")
g_slots: [MAX_SLOTS]Fixture_Slot

@(private = "file")
fx_features := [3]cstring{claphost.FEATURE_AUDIO_EFFECT, claphost.FEATURE_STEREO, nil}

@(private = "file")
inst_features := [4]cstring {
	claphost.FEATURE_INSTRUMENT,
	claphost.FEATURE_SYNTHESIZER,
	claphost.FEATURE_STEREO,
	nil,
}

@(private = "file")
g_descriptors := [5]claphost.Plugin_Descriptor {
	{
		clap_version = claphost.CLAP_VERSION,
		id = "dev.sig.test.gain",
		name = "Sig Test Gain",
		vendor = "Sig Test",
		version = "1.0.0",
		description = "Stereo f32 gain effect test fixture",
		features = &fx_features[0],
	},
	{
		clap_version = claphost.CLAP_VERSION,
		id = "dev.sig.test.tone",
		name = "Sig Test Tone",
		vendor = "Sig Test",
		version = "1.0.0",
		description = "Stereo f32 instrument test fixture",
		features = &inst_features[0],
	},
	{
		clap_version = claphost.CLAP_VERSION,
		id = "dev.sig.test.separate",
		name = "Sig Test Separate",
		vendor = "Sig Test",
		version = "1.0.0",
		description = "Separate-buffer-only stereo effect test fixture",
		features = &fx_features[0],
	},
	{
		clap_version = claphost.CLAP_VERSION,
		id = "dev.sig.test.fail_init",
		name = "Sig Test Fail Init",
		vendor = "Sig Test",
		version = "1.0.0",
		description = "Fails init() to test host cleanup",
		features = &fx_features[0],
	},
	{
		clap_version = claphost.CLAP_VERSION,
		id = "dev.sig.test.midi",
		name = "Sig Test MIDI",
		vendor = "Sig Test",
		version = "1.0.0",
		description = "MIDI-only instrument test fixture",
		features = &inst_features[0],
	},
}

@(export, link_name = "clap_entry")
clap_entry := claphost.Plugin_Entry {
	clap_version = claphost.CLAP_VERSION,
	init         = entry_init,
	deinit       = entry_deinit,
	get_factory  = entry_get_factory,
}

@(private = "file")
g_factory := claphost.Plugin_Factory {
	get_plugin_count      = factory_get_plugin_count,
	get_plugin_descriptor = factory_get_plugin_descriptor,
	create_plugin         = factory_create_plugin,
}

@(private = "file")
g_params_ext := claphost.Plugin_Params {
	count         = params_count,
	get_info      = params_get_info,
	get_value     = params_get_value,
	value_to_text = params_value_to_text,
	text_to_value = params_text_to_value,
	flush         = params_flush,
}

@(private = "file")
g_audio_ports_ext := claphost.Plugin_Audio_Ports {
	count = audio_ports_count,
	get   = audio_ports_get,
}

@(private = "file")
g_note_ports_ext := claphost.Plugin_Note_Ports {
	count = note_ports_count,
	get   = note_ports_get,
}

@(private = "file")
entry_init :: proc "c" (plugin_path: cstring) -> bool {
	if plugin_path == nil {return false}
	context = runtime.default_context()
	duplicate_class = strings.has_suffix(string(plugin_path), "Ambiguous.clap")
	wrong_class = strings.has_suffix(string(plugin_path), "Wrong.clap")
	g_init_count += 1
	return true
}

@(private = "file")
entry_deinit :: proc "c" () {
	if g_init_count > 0 {
		g_init_count -= 1
	}
}

@(private = "file")
entry_get_factory :: proc "c" (factory_id: cstring) -> rawptr {
	if factory_id == nil {return nil}
	if string(factory_id) == claphost.PLUGIN_FACTORY_ID {
		return &g_factory
	}
	return nil
}

@(private = "file")
factory_get_plugin_count :: proc "c" (factory: ^claphost.Plugin_Factory) -> u32 {
	_ = factory
	return u32(len(g_descriptors))
}

@(private = "file")
factory_get_plugin_descriptor :: proc "c" (
	factory: ^claphost.Plugin_Factory,
	index: u32,
) -> ^claphost.Plugin_Descriptor {
	_ = factory
	if index >= u32(len(g_descriptors)) {return nil}
	if duplicate_class && index == 2 {return &g_descriptors[1]}
	return &g_descriptors[index]
}

@(private = "file")
factory_create_plugin :: proc "c" (
	factory: ^claphost.Plugin_Factory,
	host: ^claphost.Host,
	plugin_id: cstring,
) -> ^claphost.Plugin {
	_ = factory
	if host == nil || plugin_id == nil {return nil}
	if !claphost.version_is_compatible(host.clap_version) {return nil}

	id := string(plugin_id)
	desc_idx := -1
	kind := Plugin_Kind.None
	default_param := 1.0

	switch id {
	case "dev.sig.test.gain":
		desc_idx = 0
		kind = .Gain_Effect
		default_param = 1.0
	case "dev.sig.test.tone":
		desc_idx = 1
		kind = .Tone_Instrument
		default_param = 0.5
	case "dev.sig.test.midi":
		desc_idx = 4
		kind = .Tone_Instrument
		default_param = 0.5
	case "dev.sig.test.separate":
		desc_idx = 2
		kind = .Separate_Effect
		default_param = 1.0
	case "dev.sig.test.fail_init":
		desc_idx = 3
		kind = .Fail_Init
		default_param = 1.0
	case:
		return nil
	}

	slot: ^Fixture_Slot
	for i in 0 ..< MAX_SLOTS {
		if !g_slots[i].in_use {
			slot = &g_slots[i]
			break
		}
	}
	if slot == nil {return nil}

	if wrong_class {desc_idx = 0}
	slot^ = Fixture_Slot {
		in_use = true,
		kind = kind,
		midi_only = id == "dev.sig.test.midi",
		param_value = default_param,
		host = host,
		plugin = claphost.Plugin {
			desc = &g_descriptors[desc_idx],
			plugin_data = slot,
			init = plugin_init,
			destroy = plugin_destroy,
			activate = plugin_activate,
			deactivate = plugin_deactivate,
			start_processing = plugin_start_processing,
			stop_processing = plugin_stop_processing,
			reset = plugin_reset,
			process = plugin_process,
			get_extension = plugin_get_extension,
			on_main_thread = plugin_on_main_thread,
		},
	}
	return &slot.plugin
}

@(private = "file")
slot_from_plugin :: proc "c" (p: ^claphost.Plugin) -> ^Fixture_Slot {
	if p == nil || p.plugin_data == nil {return nil}
	return (^Fixture_Slot)(p.plugin_data)
}

@(private = "file")
plugin_init :: proc "c" (plugin: ^claphost.Plugin) -> bool {
	s := slot_from_plugin(plugin)
	if s == nil {return false}
	if s.kind == .Fail_Init {return false}
	s.initialized = true
	return true
}

@(private = "file")
plugin_destroy :: proc "c" (plugin: ^claphost.Plugin) {
	s := slot_from_plugin(plugin)
	if s == nil {return}
	s^ = {}
}

@(private = "file")
plugin_activate :: proc "c" (
	plugin: ^claphost.Plugin,
	sample_rate: f64,
	min_frames_count: u32,
	max_frames_count: u32,
) -> bool {
	s := slot_from_plugin(plugin)
	if s == nil || !s.initialized || s.active {return false}
	if sample_rate <= 0 || min_frames_count == 0 || max_frames_count < min_frames_count {
		return false
	}
	s.sample_rate = sample_rate
	fixture.timing_setup(&s.timing, sample_rate)
	s.min_frames = min_frames_count
	s.max_frames = max_frames_count
	s.active = true
	return true
}

@(private = "file")
plugin_deactivate :: proc "c" (plugin: ^claphost.Plugin) {
	s := slot_from_plugin(plugin)
	if s == nil || !s.active {return}
	s.processing = false
	s.active = false
}

@(private = "file")
plugin_start_processing :: proc "c" (plugin: ^claphost.Plugin) -> bool {
	s := slot_from_plugin(plugin)
	if s == nil || !s.active || s.processing {return false}
	s.processing = true
	return true
}

@(private = "file")
plugin_stop_processing :: proc "c" (plugin: ^claphost.Plugin) {
	s := slot_from_plugin(plugin)
	if s == nil || !s.processing {return}
	s.processing = false
}

@(private = "file")
plugin_reset :: proc "c" (plugin: ^claphost.Plugin) {
	s := slot_from_plugin(plugin)
	if s == nil {return}
	s.gates = {}
}

// Delay by a block plus one sample in offline mode. This makes a
// missing render-mode request or a latency trim error visible in the WAV.
@(private)
g_render := claphost.Plugin_Render {
	has_hard_realtime_requirement = proc "c" (p: ^claphost.Plugin) -> bool {return false},
	set = proc "c" (p: ^claphost.Plugin, mode: i32) -> bool {
		s := slot_from_plugin(p)
		if s.active {return false}
		s.offline = mode == 1
		return true
	},
}

@(private)
g_latency := claphost.Plugin_Frame_Count {
	get = proc "c" (p: ^claphost.Plugin) -> u32 {
		s := slot_from_plugin(p)
		if s.kind != .Separate_Effect {return s.timing.latency}
		return u32(len(s.delay)) if s.offline && s.active else 0
	},
}

@(private)
g_tail := claphost.Plugin_Frame_Count {
	get = proc "c" (p: ^claphost.Plugin) -> u32 {
		s := slot_from_plugin(p)
		return 3 if s.kind == .Separate_Effect else s.timing.tail
	},
}

@(private = "file")
plugin_get_extension :: proc "c" (plugin: ^claphost.Plugin, id: cstring) -> rawptr {
	s := slot_from_plugin(plugin)
	if s == nil || id == nil {return nil}
	name := string(id)
	if name == "clap.gui" && s.param_value != 0.125 {return &fixture_gui}
	if name == "clap.posix-fd-support" {return &descriptor}
	if name == "clap.timer-support" {return &window_timer}
	if s.kind == .Separate_Effect {
		if name == "clap.render" {return &g_render}
	}
	if name == "clap.latency" {return &g_latency}
	if name == "clap.tail" {return &g_tail}
	if name == claphost.EXT_STATE && s.kind != .Separate_Effect {return &state_table}
	if name == claphost.EXT_PARAMS {return &g_params_ext}
	if name == claphost.EXT_AUDIO_PORTS {return &g_audio_ports_ext}
	if name == claphost.EXT_NOTE_PORTS && s.kind == .Tone_Instrument {return &g_note_ports_ext}
	return nil
}

@(private = "file")
plugin_on_main_thread :: proc "c" (plugin: ^claphost.Plugin) {
	s := slot_from_plugin(plugin)
	if s == nil {return}
	s.main_thread_calls += 1
	if s.window_open {
		s.update = true
		hp := (^claphost.Host_Params)(s.host.get_extension(s.host, claphost.EXT_PARAMS))
		hp.request_flush(s.host)
	}
	s.callback_pending = false
	if s.processing {
		// Presentation refreshes must not stop an active instrument.
		ext := s.host.get_extension(s.host, claphost.EXT_PARAMS)
		hp := (^claphost.Host_Params)(ext)
		hp.rescan(
			s.host,
			claphost.PARAM_RESCAN_INFO | claphost.PARAM_RESCAN_TEXT | claphost.PARAM_RESCAN_VALUES,
		)
	}
}

@(private = "file")
param_id_for_kind :: proc "c" (kind: Plugin_Kind) -> claphost.Id {
	if kind == .Tone_Instrument {return 10}
	return 1
}

@(private = "file")
clamp_param :: proc "c" (kind: Plugin_Kind, v: f64) -> f64 {
	max_v := 1.0 if kind == .Tone_Instrument else 2.0
	if v < 0.0 {return 0.0}
	if v > max_v {return max_v}
	return v
}

@(private = "file")
apply_event :: proc "c" (
	s: ^Fixture_Slot,
	hdr: ^claphost.Event_Header,
	out: ^claphost.Output_Events,
	in_flush: bool,
	scheduled := false,
) {
	if hdr == nil || hdr.space_id != claphost.CORE_EVENT_SPACE_ID {return}
	switch hdr.type {
	case claphost.EVENT_PARAM_VALUE:
		if hdr.size < size_of(claphost.Event_Param_Value) {return}
		ev := (^claphost.Event_Param_Value)(hdr)
		if ev.param_id == param_id_for_kind(s.kind) {
			s.param_value = clamp_param(s.kind, ev.value)
			if out != nil && out.try_push != nil {
				echo := ev^
				echo.value = s.param_value
				_ = out.try_push(out, &echo.header)
			}
			if s.host != nil && s.param_value == 1.75 {
				s.callback_pending = true
				if s.host.request_callback != nil {
					s.host.request_callback(s.host)
				}
				if in_flush && s.host.get_extension != nil {
					if raw_hp := s.host.get_extension(s.host, claphost.EXT_PARAMS); raw_hp != nil {
						hp := (^claphost.Host_Params)(raw_hp)
						if hp.request_flush != nil {
							hp.request_flush(s.host)
						}
					}
				}
			}
		}
	case claphost.EVENT_MIDI:
		if s.kind != .Tone_Instrument || hdr.size != size_of(claphost.Event_Midi) {return}
		ev := (^claphost.Event_Midi)(hdr)
		if ev.port_index != 0 || ev.data[1] > 127 || ev.data[2] > 127 {return}
		// A tiny test synth routes all three controllers on channel 16
		// to Level. Other channels deliberately ignore them.
		if ev.data[0] & 15 == 15 && (scheduled || hdr.flags & claphost.EVENT_IS_LIVE != 0) {
			switch ev.data[0] {
			case 0xbf:
				if ev.data[1] == 1 {s.param_value = f64(ev.data[2]) / 127}
			case 0xdf:
				if ev.data[2] == 0 {s.param_value = f64(ev.data[1]) / 127}
			case 0xef:
				v := int(ev.data[1]) + 128 * int(ev.data[2])
				s.param_value = f64(v) / 16384 if v <= 8192 else 1 - f64(16383 - v) / 16382
			}
		}
		if !s.midi_only {return}
		switch ev.data[0] & 0xf0 {
		case 0x90:
			level := f32(ev.data[2]) / 127
			if ev.data[0] == 0x9f && ev.data[1] == 116 {level *= 0.5}
			fixture.set_gate(&s.gates, int(ev.data[1]), level)
		case 0x80:
			fixture.set_gate(&s.gates, int(ev.data[1]), 0)
		}
	case claphost.EVENT_NOTE_ON:
		if s.midi_only ||
		   s.kind != .Tone_Instrument ||
		   hdr.size < size_of(claphost.Event_Note) {return}
		ne := (^claphost.Event_Note)(hdr)
		if ne.note_id < 0 || ne.note_id >= len(s.gates.levels) {return}
		// Test-only latches remembered by the live instance, never by host controls.
		if ne.key == 113 {s.soft = true}
		if ne.key == 114 {s.refuse_save = true}
		level := f32(ne.velocity)
		if ne.channel == 15 && ne.key == 116 {level *= 0.5}
		fixture.set_gate(&s.gates, int(ne.note_id), level)
	case claphost.EVENT_NOTE_OFF, claphost.EVENT_NOTE_CHOKE:
		if s.kind != .Tone_Instrument || hdr.size < size_of(claphost.Event_Note) {return}
		ne := (^claphost.Event_Note)(hdr)
		if ne.note_id >= 0 && ne.note_id < len(s.gates.levels) && s.gates.levels[ne.note_id] != 0 {
			fixture.set_gate(&s.gates, int(ne.note_id), 0)
			if out != nil && out.try_push != nil {
				end_ev := claphost.Event_Note {
					header = claphost.Event_Header {
						size = size_of(claphost.Event_Note),
						time = ne.header.time,
						space_id = claphost.CORE_EVENT_SPACE_ID,
						type = claphost.EVENT_NOTE_END,
						flags = 0,
					},
					note_id = ne.note_id,
					port_index = ne.port_index,
					channel = ne.channel,
					key = ne.key,
					velocity = 0,
				}
				_ = out.try_push(out, &end_ev.header)
			}
		}
	}
}

@(private = "file")
plugin_process :: proc "c" (
	plugin: ^claphost.Plugin,
	proc_data: ^claphost.Process,
) -> claphost.Process_Status {
	s := slot_from_plugin(plugin)
	if s == nil || !s.active || !s.processing || proc_data == nil || s.callback_pending {
		return .Error
	}
	if proc_data.frames_count < s.min_frames || proc_data.frames_count > s.max_frames {
		return .Error
	}
	// Reserved rates for the 7/8 integration scores. The fractional
	// pickup has exactly 30 frames per tick and starts at tick 1824.
	from_track :=
		s.sample_rate == 44008 ||
		s.kind == .Gain_Effect &&
			proc_data.transport != nil &&
			proc_data.transport.tsig_num == 7 &&
			fixture.listening(&s.timing, proc_data.transport.tempo)
	fractional := s.sample_rate == 31728
	dense :=
		s.sample_rate == 8000 && proc_data.transport != nil && proc_data.transport.tempo == 400
	probe :=
		from_track ||
		dense ||
		fractional ||
		s.sample_rate == 32766 ||
		s.sample_rate == 32768 ||
		s.sample_rate == 32770
	if probe && proc_data.transport == nil {return .Error}
	if clock := proc_data.transport; clock != nil {
		if clock.flags & 15 != 15 || clock.header.type != claphost.EVENT_TRANSPORT {return .Error}
		if fixture.mapped_signature(int(clock.tsig_num)) && s.sample_rate == 48000 {
			factor :: 1 << 31
			if clock.bar_number < 0 ||
			   !fixture.tempo_map(
					   proc_data.steady_time,
					   i64(f64(clock.song_pos_seconds) / factor * 48000 + 0.5),
					   int(proc_data.frames_count),
					   clock.tempo,
					   f64(clock.song_pos_beats) / factor,
					   f64(clock.bar_start) / factor,
					   f64(clock.loop_start_beats) / factor,
					   f64(clock.loop_end_beats) / factor,
					   clock.flags & 16 != 0,
					   clock.flags & 64 != 0,
					   int(clock.tsig_num),
					   int(clock.tsig_denom),
					   int(clock.bar_number),
				   ) {return .Error}
		} else if s.kind == .Tone_Instrument &&
		   s.max_frames == 128 &&
		   (s.sample_rate == 48000 || clock.tsig_num == 5) {
			if clock.tsig_num == 5 {
				// Rehearsal uses real-time DSP, scheduled note flags and a
				// separate project clock held through the end of the score.
				_ = fixture.listening(&s.timing, clock.tempo)
				if clock.tsig_denom != 8 || clock.flags & 64 != 0 {return .Error}
				if clock.flags & 16 != 0 &&
				   abs(
					   f64(clock.song_pos_seconds) / (1 << 31) * s.sample_rate -
					   f64(proc_data.steady_time),
				   ) >
					   0.001 {return .Error}
			} else if fixture.listening(&s.timing, clock.tempo) {
				if clock.tsig_num != 4 ||
				   clock.tsig_denom != 4 ||
				   clock.flags & (16 | 64) != 0 ||
				   clock.song_pos_beats != 0 ||
				   clock.song_pos_seconds != 0 {return .Error}
			} else if clock.tempo == 66.1 {
				factor :: 1 << 31
				seconds := f64(clock.song_pos_seconds) / factor
				frame := i64(seconds * 48000 + 0.5)
				if clock.tsig_num != 7 ||
				   clock.tsig_denom != 8 ||
				   abs(seconds - f64(frame) / 48000) > 1e-9 ||
				   abs(
					   f64(clock.loop_start_seconds) / factor * 66.1 / 60 -
					   f64(clock.loop_start_beats) / factor,
				   ) >
					   1e-9 ||
				   abs(
					   f64(clock.loop_end_seconds) / factor * 66.1 / 60 -
					   f64(clock.loop_end_beats) / factor,
				   ) >
					   1e-9 ||
				   clock.bar_start != i64(clock.bar_number) * 7 * (factor / 2) ||
				   !fixture.motion(
						   proc_data.steady_time,
						   frame,
						   int(proc_data.frames_count),
						   f64(clock.song_pos_beats) / factor,
						   f64(clock.bar_start) / factor,
						   f64(clock.loop_start_beats) / factor,
						   f64(clock.loop_end_beats) / factor,
						   clock.flags & 16 != 0,
						   clock.flags & 64 != 0,
					   ) {return .Error}
			}
		} else if clock.flags & 16 == 0 ||
		   (!(clock.tsig_num == 5 && clock.tsig_denom == 8) &&
				   (clock.tsig_num != (7 if probe else 4) ||
						   clock.tsig_denom != (8 if probe else 4))) {return .Error}
		if probe || s.sample_rate == 32000 && clock.tempo == 106 {
			tempo := 120.0 if probe else 106.0
			bar := 3.5 if probe else 4.0
			beat := 20.0 + f64(proc_data.steady_time) * tempo / (60 * s.sample_rate)
			origin := i64(20 * 60 * s.sample_rate / tempo + 0.5)
			if from_track {
				tempo, origin = 100, 0
				beat = f64(proc_data.steady_time) * tempo / (60 * s.sample_rate)
			} else if dense {
				tempo, origin = 400, 1
				beat = 1.0 / 960 + f64(proc_data.steady_time) / 1200
			} else if fractional {
				tempo, origin = 66.1, 1824 * 30
				beat = f64(origin + proc_data.steady_time) / 28800
			}
			number := i32(beat / bar)
			if clock.tempo != tempo ||
			   abs(f64(clock.song_pos_beats) / (1 << 31) - beat) > 1e-9 ||
			   abs(
				   f64(clock.song_pos_seconds) / (1 << 31) -
				   f64(origin + proc_data.steady_time) / s.sample_rate,
			   ) >
				   1e-9 ||
			   clock.bar_number != number ||
			   clock.bar_start != i64(f64(number) * bar * (1 << 31)) {return .Error}
		}
	}
	if proc_data.audio_outputs_count != 1 || proc_data.audio_outputs == nil {
		return .Error
	}
	out_buf := &proc_data.audio_outputs[0]
	if out_buf.channel_count != 2 || out_buf.data32 == nil {
		return .Error
	}
	out_l := out_buf.data32[0]
	out_r := out_buf.data32[1]

	in_l, in_r: [^]f32
	if s.kind == .Gain_Effect || s.kind == .Separate_Effect {
		if proc_data.audio_inputs_count != 1 || proc_data.audio_inputs == nil {
			return .Error
		}
		in_buf := &proc_data.audio_inputs[0]
		if in_buf.channel_count != 2 || in_buf.data32 == nil {
			return .Error
		}
		in_l = in_buf.data32[0]
		in_r = in_buf.data32[1]
	}

	ev_count: u32 = 0
	if proc_data.in_events != nil && proc_data.in_events.size != nil {
		ev_count = proc_data.in_events.size(proc_data.in_events)
	}
	ev_idx: u32 = 0

	for frame in u32(0) ..< proc_data.frames_count {
		for ev_idx < ev_count {
			hdr := proc_data.in_events.get(proc_data.in_events, ev_idx)
			if hdr == nil || hdr.time > frame {break}
			if clock := proc_data.transport;
			   clock != nil &&
			   clock.tsig_num == 5 &&
			   (hdr.type == claphost.EVENT_NOTE_ON ||
					   hdr.type == claphost.EVENT_NOTE_OFF ||
					   hdr.type == claphost.EVENT_MIDI) &&
			   hdr.flags & claphost.EVENT_IS_LIVE != 0 {return .Error}
			apply_event(
				s,
				hdr,
				proc_data.out_events,
				false,
				proc_data.transport != nil && proc_data.transport.tsig_num == 5,
			)
			ev_idx += 1
		}

		switch s.kind {
		case .Gain_Effect, .Separate_Effect:
			g := f32(s.param_value)
			// Deliberately reject this valid live change for the host diagnostic test.
			if !s.offline && g == 0.3125 {return .Error}
			if s.offline {
				i := s.delay_index
				out_l[frame], out_r[frame] = s.delay[i][0], s.delay[i][1]
				s.delay[i] = {in_l[frame] * g, in_r[frame] * g}
				s.delay_index = (i + 1) % len(s.delay)
			} else {
				out_l[frame] = in_l[frame] * g
				out_r[frame] = in_r[frame] * g
			}
		case .Tone_Instrument:
			amp := f32(s.gates.sum * s.param_value)
			if s.soft {amp *= 0.5}
			out_l[frame] = amp
			out_r[frame] = -0.5 * amp
		case .None, .Fail_Init:
			return .Error
		}
	}
	// Nonzero three-frame release on the first parked rehearsal block.
	if c := proc_data.transport;
	   c != nil &&
	   c.tsig_num == 5 &&
	   c.flags & 16 == 0 &&
	   s.timing.latency == 301 &&
	   i64(f64(c.song_pos_seconds) / (1 << 31) * 48000 + 0.5) == proc_data.steady_time {
		for i in 0 ..< min(int(proc_data.frames_count), 3) {out_l[i] = 0.0625; out_r[i] = -0.03125}
	}
	if s.kind !=
	   .Separate_Effect {_ = fixture.timing_process(&s.timing, out_l, out_r, int(proc_data.frames_count))}
	return .Continue
}

@(private = "file")
params_count :: proc "c" (plugin: ^claphost.Plugin) -> u32 {
	s := slot_from_plugin(plugin)
	if s == nil {return 0}
	return 1
}

@(private = "file")
copy_ascii :: proc "c" (dst: []u8, src: string) {
	n := len(src)
	if n >= len(dst) {n = len(dst) - 1}
	for i in 0 ..< n {
		dst[i] = src[i]
	}
	dst[n] = 0
}

@(private = "file")
params_get_info :: proc "c" (
	plugin: ^claphost.Plugin,
	param_index: u32,
	info: ^claphost.Param_Info_ABI,
) -> bool {
	s := slot_from_plugin(plugin)
	if s == nil || info == nil || param_index != 0 {return false}
	info^ = {}
	info.id = param_id_for_kind(s.kind)
	info.flags = claphost.PARAM_IS_AUTOMATABLE
	info.cookie = rawptr(uintptr(info.id))
	if s.kind == .Tone_Instrument {
		copy_ascii(info.name[:], "Level")
		copy_ascii(info.module[:], "Amp")
		info.min_value = 0.0
		info.max_value = 1.0
		info.default_value = 0.5
	} else {
		copy_ascii(info.name[:], "Gain")
		copy_ascii(info.module[:], "Utility")
		info.min_value = 0.0
		info.max_value = 2.0
		info.default_value = 1.0
	}
	return true
}

@(private = "file")
params_get_value :: proc "c" (
	plugin: ^claphost.Plugin,
	param_id: claphost.Id,
	out_value: ^f64,
) -> bool {
	s := slot_from_plugin(plugin)
	if s == nil || out_value == nil || param_id != param_id_for_kind(s.kind) {return false}
	out_value^ = s.param_value
	return true
}

@(private = "file")
params_value_to_text :: proc "c" (
	plugin: ^claphost.Plugin,
	param_id: claphost.Id,
	value: f64,
	out_buffer: [^]u8,
	out_buffer_capacity: u32,
) -> bool {
	_ = plugin
	_ = param_id
	_ = value
	_ = out_buffer
	_ = out_buffer_capacity
	return false
}

@(private = "file")
params_text_to_value :: proc "c" (
	plugin: ^claphost.Plugin,
	param_id: claphost.Id,
	param_value_text: cstring,
	out_value: ^f64,
) -> bool {
	_ = plugin
	_ = param_id
	_ = param_value_text
	_ = out_value
	return false
}

@(private = "file")
params_flush :: proc "c" (
	plugin: ^claphost.Plugin,
	in_events: ^claphost.Input_Events,
	out_events: ^claphost.Output_Events,
) {
	s := slot_from_plugin(plugin)
	if s == nil || in_events == nil || in_events.size == nil || in_events.get == nil {return}
	n := in_events.size(in_events)
	if s.update {
		s.update = false
		s.param_value = fixture.window_value(s.seed, s.soft)
		s.soft = true
	}
	for i in u32(0) ..< n {
		apply_event(s, in_events.get(in_events, i), out_events, true)
	}
}

@(private = "file")
audio_ports_count :: proc "c" (plugin: ^claphost.Plugin, is_input: bool) -> u32 {
	s := slot_from_plugin(plugin)
	if s == nil {return 0}
	if is_input && s.kind == .Tone_Instrument {return 0}
	return 1
}

@(private = "file")
audio_ports_get :: proc "c" (
	plugin: ^claphost.Plugin,
	index: u32,
	is_input: bool,
	info: ^claphost.Audio_Port_Info,
) -> bool {
	s := slot_from_plugin(plugin)
	if s == nil || info == nil || index != 0 {return false}
	if is_input && s.kind == .Tone_Instrument {return false}

	info^ = {}
	info.id = 0
	copy_ascii(info.name[:], "Main In" if is_input else "Main Out")
	info.flags = claphost.AUDIO_PORT_IS_MAIN
	info.channel_count = 2
	info.port_type = claphost.PORT_STEREO
	info.in_place_pair = 0 if s.kind == .Gain_Effect else claphost.INVALID_ID
	return true
}

@(private = "file")
note_ports_count :: proc "c" (plugin: ^claphost.Plugin, is_input: bool) -> u32 {
	s := slot_from_plugin(plugin)
	if s == nil || s.kind != .Tone_Instrument {return 0}
	return 1 if is_input else 0
}

@(private = "file")
note_ports_get :: proc "c" (
	plugin: ^claphost.Plugin,
	index: u32,
	is_input: bool,
	info: ^claphost.Note_Port_Info,
) -> bool {
	s := slot_from_plugin(plugin)
	if s == nil || info == nil || s.kind != .Tone_Instrument || !is_input || index != 0 {
		return false
	}
	info^ = {}
	info.id = 0
	host_ports := (^claphost.Host_Note_Ports)(
		s.host.get_extension(s.host, claphost.EXT_NOTE_PORTS),
	)
	dialect := claphost.NOTE_DIALECT_MIDI if s.midi_only else claphost.NOTE_DIALECT_CLAP
	if host_ports == nil || host_ports.supported_dialects(s.host) & dialect == 0 {return false}
	info.supported_dialects = dialect | claphost.NOTE_DIALECT_MIDI
	info.preferred_dialect = dialect
	copy_ascii(info.name[:], "Note In")
	return true
}

// The marker and level are intentionally split across two writes. A read
// larger than the remaining state must return a short count and then EOF.
@(private = "file")
state_table := claphost.Plugin_State {
	save = proc "c" (plugin: ^claphost.Plugin, stream: ^claphost.State_Output) -> bool {
		s := slot_from_plugin(plugin)
		tag := [4]byte{'C', 'L', 'P', '1'}
		if s.window_open {fixture.window_save(s.seed)}
		if s.refuse_save {return false}
		if s.soft {tag[3] = '2'}
		level := s.param_value
		return(
			s.initialized &&
			!s.active &&
			stream.write(stream, &tag, 4) == 4 &&
			stream.write(stream, &level, 8) == 8 \
		)
	},
	load = proc "c" (plugin: ^claphost.Plugin, stream: ^claphost.State_Input) -> bool {
		s := slot_from_plugin(plugin)
		tag: [4]byte
		extra: [2]f64
		if !s.initialized ||
		   s.active ||
		   stream.read(stream, &tag, 4) != 4 ||
		   (tag != ([4]byte{'C', 'L', 'P', '1'}) && tag != ([4]byte{'C', 'L', 'P', '2'})) ||
		   stream.read(stream, &extra, 16) != 8 ||
		   stream.read(stream, &tag, 4) != 0 {return false}
		s.soft = tag[3] == '2'
		s.param_value = extra[0]
		return s.param_value >= 0 && s.param_value <= 2
	},
}

// Independent ABI declarations for the synthetic embedded view.
Fixture_Window :: struct {
	api:    cstring,
	handle: rawptr,
}
Fixture_Host :: struct {
	hints:      rawptr,
	resize:     proc "c" (host: ^claphost.Host, w, h: u32) -> bool,
	show, hide: rawptr,
	closed:     proc "c" (host: ^claphost.Host, destroyed: bool),
}
Fixture_Timers :: struct {
	register: proc "c" (host: ^claphost.Host, period: u32, id: ^u32) -> bool,
	stop:     proc "c" (host: ^claphost.Host, id: u32) -> bool,
}
Fixture_Timer :: struct {
	tick: proc "c" (p: ^claphost.Plugin, id: u32),
}
Fixture_GUI :: struct {
	supports:                            proc "c" (
		p: ^claphost.Plugin,
		api: cstring,
		floating: bool,
	) -> bool,
	preferred:                           rawptr,
	create:                              proc "c" (
		p: ^claphost.Plugin,
		api: cstring,
		floating: bool,
	) -> bool,
	destroy:                             proc "c" (p: ^claphost.Plugin),
	scale:                               rawptr,
	size:                                proc "c" (p: ^claphost.Plugin, w, h: ^u32) -> bool,
	can_resize,
	hints,
	adjust,
	set_size: rawptr,
	parent:                              proc "c" (
		p: ^claphost.Plugin,
		window: ^Fixture_Window,
	) -> bool,
	transient,
	title:                    rawptr,
	show,
	hide:                          proc "c" (p: ^claphost.Plugin) -> bool,
}

window_timer := Fixture_Timer {
	tick = proc "c" (p: ^claphost.Plugin, id: u32) {
		s := slot_from_plugin(p)
		timers := (^Fixture_Timers)(s.host.get_extension(s.host, "clap.timer-support"))
		if s.fd_ready && timers.stop(s.host, id) {s.host.request_callback(s.host)}
	},
}
fixture_gui := Fixture_GUI {
	supports = proc "c" (p: ^claphost.Plugin, api: cstring, floating: bool) -> bool {
		name := "cocoa" when ODIN_OS == .Darwin else "win32" when ODIN_OS == .Windows else "x11"
		return !floating && string(api) == name
	},
	create = proc "c" (p: ^claphost.Plugin, api: cstring, floating: bool) -> bool {
		s := slot_from_plugin(p)
		s.seed = s.param_value
		return !s.active && s.initialized && !floating
	},
	destroy = proc "c" (p: ^claphost.Plugin) {fixture.window_close(slot_from_plugin(p).seed)},
	size = proc "c" (p: ^claphost.Plugin, w, h: ^u32) -> bool {
		w^, h^ = 480, (0 if slot_from_plugin(p).seed == 0.25 else 240)
		return true
	},
	parent = proc "c" (p: ^claphost.Plugin, window: ^Fixture_Window) -> bool {
		s := slot_from_plugin(p)
		h := (^Fixture_Host)(s.host.get_extension(s.host, "clap.gui"))
		return(
			window != nil &&
			window.handle != nil &&
			window.api != nil &&
			h != nil &&
			!h.resize(s.host, 0, 400) &&
			h.resize(s.host, 512, 256) \
		)
	},
	show = proc "c" (p: ^claphost.Plugin) -> bool {
		s := slot_from_plugin(p)
		s.window_open = true
		when ODIN_OS != .Windows {
			h := (^FD_Host)(s.host.get_extension(s.host, "clap.posix-fd-support"))
			s.pipe = fixture.open_pipe()
			fd := s.pipe.fd
			if h == nil ||
			   !s.pipe.active ||
			   !h.register(s.host, fd, 2) ||
			   h.register(s.host, fd, 1) ||
			   !h.modify(s.host, fd, 1) {return false}
		} else {s.fd_ready = true}
		s.refuse_save = s.seed == 0.375
		if s.seed == 0.0625 {
			h := (^Fixture_Host)(s.host.get_extension(s.host, "clap.gui"))
			h.closed(s.host, true)
		}
		timers := (^Fixture_Timers)(s.host.get_extension(s.host, "clap.timer-support"))
		id: u32
		return timers != nil && timers.register(s.host, 1, &id)
	},
	hide = proc "c" (
		p: ^claphost.Plugin,
	) -> bool {slot_from_plugin(p).window_open = false; return true},
}

FD_Host :: struct {
	register, modify: proc "c" (host: ^claphost.Host, fd: i32, flags: u32) -> bool,
	unregister:       proc "c" (host: ^claphost.Host, fd: i32) -> bool,
}
FD_Support :: struct {
	notify: proc "c" (p: ^claphost.Plugin, fd: i32, flags: u32),
}
descriptor := FD_Support {
	notify = proc "c" (p: ^claphost.Plugin, fd: i32, flags: u32) {
		s := slot_from_plugin(p)
		h := (^FD_Host)(s.host.get_extension(s.host, "clap.posix-fd-support"))
		if h.unregister(s.host, fd) &&
		   flags == 1 &&
		   fixture.consume_pipe(&s.pipe, fd) {s.fd_ready = true}
	},
}
