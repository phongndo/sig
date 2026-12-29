// Explicit hosting for trusted native code. The caller owns a request
// arena for all metadata and scratch, and calls close before releasing it.
// Modules and instances belong exclusively to the host, never the mixer.
package pluginhost

import clap "../claphost"
import "../model"
import vst "../vst3host"
import "core:fmt"
import "core:math"
import "core:strings"

BLOCK_FRAMES :: 1024
MAX_NOTES :: model.MAX_SCORE_NOTES
MAX_LIVE_NOTE_IDS :: 256
MAX_BLOCK_EVENTS :: clap.MAX_EVENTS_PER_BLOCK
#assert(MAX_BLOCK_EVENTS == vst.MAX_MIDI_EVENTS)
MAX_MS :: 600_000

Class :: vst.Class

Parameter :: struct {
	id:                u32,
	name:              string,
	min, max:          f64,
	default_value:     f64 `json:"default"`,
	value:             f64,
	writable, stepped: bool,
	step:              f64,
}

Info :: struct {
	state_kind:                      string,
	state_controls:                  int,
	ok:                              bool,
	format, id, name, vendor:        string,
	classes:                         []Class,
	has_audio_input, has_note_input: bool,
	parameter_count:                 int,
	parameters:                      []Parameter,
}

Setting :: vst.Setting

Event :: struct {
	offset, note_id, key, velocity: int,
	channel:                        int,
	// A nonzero packed controller message replaces all note fields.
	midi:                           u32,
}

Instance :: struct {
	saved:                        []Setting,
	info:                         Info,
	latency, tail:                int,
	clap_module:                  clap.Module,
	clap_instance:                ^clap.Instance,
	vst_instance:                 ^vst.Instance,
	clap_events:                  []clap.Event,
	vst_events:                   []vst.Event,
	vst_midi:                     []vst.Midi_Event,
	live:                         bool,
	live_error:                   Live_Error,
	rate, max_frames, next_frame: int,
	controls:                     map[u32]^Parameter,
}

@(private)
open_native :: proc(
	format, path, id: string,
	state: ^Snapshot,
	live, editor: bool,
) -> (
	^Instance,
	string,
) {
	inst := new(Instance)
	inst.info.format = format
	inst.live = live
	ok := false
	defer if !ok {close(inst)}
	if format == "vst3" {
		p, why := vst.open(path, id, &state.blobs if state.native else nil, live, editor)
		if why != "" {return nil, why}
		inst.vst_instance = p
		params := make([]Parameter, len(p.parameters))
		for param, i in p.parameters {
			params[i] = {
				id            = param.id,
				name          = param.name,
				min           = 0,
				max           = 1,
				default_value = param.default_value,
				value         = param.value,
				writable      = param.writable,
				stepped       = param.steps > 0,
				step          = 1 / f64(param.steps) if param.steps > 0 else 0,
			}
		}
		inst.info = {
			ok              = true,
			format          = format,
			id              = p.selected.id,
			name            = p.selected.name,
			vendor          = p.vendor,
			classes         = p.classes,
			has_audio_input = p.audio_input,
			has_note_input  = p.note_input,
			parameters      = params,
			parameter_count = len(params),
		}
		ok = true
		return inst, ""
	}
	if format != "clap" {return nil, "unsupported native plug-in format"}
	mod, err := clap.open(path)
	if err == .Duplicate_Descriptor {return nil, "duplicate CLAP class ID"}
	if err != .None {return nil, fmt.aprintf("cannot load CLAP module (%v)", err)}
	inst.clap_module = mod
	info := &inst.info
	info.classes = make([]Class, len(mod.descriptors))
	for desc, i in mod.descriptors {
		info.classes[i] = {desc.id, desc.name}
		if desc.id == id || (id == "" && i == 0) {
			info.id, info.name, info.vendor = desc.id, desc.name, desc.vendor
		}
	}
	if info.id == "" {return nil, "unknown plug-in ID"}
	gui: ^clap.Editor
	if editor {gui = new(clap.Editor)}
	p, init_err := clap.create(&inst.clap_module, info.id, editor = gui)
	if init_err == .Unexpected_Descriptor {return nil, "CLAP factory returned the wrong class"}
	if init_err != .None {return nil, fmt.aprintf("cannot create CLAP instance (%v)", init_err)}
	inst.clap_instance = p
	if state.native {
		if why := clap.restore_native(p, state.blobs.component); why != "" {return nil, why}
	}
	if live || editor {clap.begin_discovery(p)}
	info.has_audio_input = p.ports.audio_in_count != 0
	info.has_note_input = clap.accepts_notes(p)
	n, count_err := clap.param_count(p)
	if count_err != .None && count_err != .Unsupported_Extension {
		return nil, "invalid CLAP parameter count"
	}
	info.parameters = make([]Parameter, n)
	seen := make(map[u32]bool)
	for i in 0 ..< n {
		param, query_err := clap.param_info(p, i)
		if query_err != .None || param.id in seen {return nil, "invalid CLAP parameter"}
		seen[param.id] = true
		v, get_err := clap.param_value(p, param.id)
		if get_err != .None {return nil, "cannot read CLAP parameter"}
		stepped := param.flags & clap.PARAM_IS_STEPPED != 0
		info.parameters[i] = {
			id            = param.id,
			name          = strings.clone(clap.param_info_name(&param)),
			min           = param.min_value,
			max           = param.max_value,
			default_value = param.default_value,
			value         = v,
			writable      = param.flags & (clap.PARAM_IS_HIDDEN | clap.PARAM_IS_READONLY) == 0,
			stepped       = stepped,
			step          = 1 if stepped else 0,
		}
	}
	info.parameter_count = n
	info.ok = true
	ok = true
	return inst, ""
}

close :: proc(inst: ^Instance) {
	if inst == nil {return}
	if inst.vst_instance != nil {
		vst.detach_editor(inst.vst_instance)
		vst.close(inst.vst_instance)
	}
	if inst.clap_instance != nil {clap.detach_editor(inst.clap_instance)}
	if inst.clap_instance != nil {_ = clap.teardown(inst.clap_instance)}
	if inst.clap_module.loaded {_ = clap.close(&inst.clap_module)}
	inst^ = {}
}

@(private)
validate_settings :: proc(info: ^Info, settings: []Setting) -> string {
	if len(settings) > MAX_SETTINGS {return "too many parameter settings"}
	seen := make(map[u32]bool)
	for s in settings {
		if s.id in seen {return fmt.aprintf("duplicate parameter ID %d", s.id)}
		seen[s.id] = true
		valid := false
		for p in info.parameters {
			if p.id != s.id {continue}
			if !p.writable {return fmt.aprintf("parameter %d is read-only", p.id)}
			if !(s.value >= p.min && s.value <= p.max) {
				return fmt.aprintf("parameter %d outside [%g, %g]", p.id, p.min, p.max)
			}
			if !valid_step(p, s.value) {return fmt.aprintf("invalid step for parameter %d", p.id)}
			valid = true
			break
		}
		if !valid {return fmt.aprintf("unknown parameter ID %d", s.id)}
	}
	return ""
}

@(private)
valid_step :: proc(p: Parameter, value: f64) -> bool {
	if !p.stepped {return true}
	steps := (value - p.min) / p.step
	return abs(steps - math.round(steps)) <= 1e-6
}

prepare :: proc(inst: ^Instance, rate: int, overrides: []Setting) -> string {
	if inst == nil || inst.live {return "invalid offline plug-in instance"}
	return prepare_native(inst, rate, BLOCK_FRAMES, overrides)
}

@(private)
prepare_native :: proc(inst: ^Instance, rate, max_frames: int, overrides: []Setting) -> string {
	if inst == nil || !inst.info.ok {return "invalid plug-in instance"}
	settings, problem := merge_controls(inst, overrides)
	if problem != "" {return problem}
	if p := inst.vst_instance; p != nil {
		inst.vst_events = make([]vst.Event, MAX_BLOCK_EVENTS)
		if inst.live && p.note_input {inst.vst_midi = make([]vst.Midi_Event, MAX_BLOCK_EVENTS)}
		if why := vst.prepare(p, rate, max_frames, settings); why != "" {return why}
		inst.latency, inst.tail = p.latency, p.tail
		return ""
	}
	p := inst.clap_instance
	inst.clap_events = make([]clap.Event, MAX_BLOCK_EVENTS)
	if clap.set_render_mode(p, !inst.live) != .None {
		if inst.live {return "CLAP plug-in does not support real-time processing"}
		return "CLAP plug-in does not support offline rendering"
	}
	if len(settings) > 0 {
		changes: [MAX_SETTINGS]clap.Param_Event
		for s, i in settings {changes[i] = {
				param_id = s.id,
				value    = s.value,
			}}
		_, _, why := clap.flush_params(p, changes[:len(settings)])
		if why != .None {return "cannot apply CLAP parameters"}
	}
	req := clap.take_host_requests(p)
	if inst.live && clap.requires_reopen(req) {return "CLAP configuration changed during setup"}
	if req.callback_requested {_ = clap.dispatch_main_thread_callback(p)}
	if req.params_flush_requested {_, _, _ = clap.flush_params(p, nil)}
	if clap.activate(p, f64(rate), 1, u32(max_frames)) !=
	   .None {return "cannot activate CLAP plug-in"}
	inst.latency, inst.tail = clap.timing(p)
	if clap.start_processing(p) != .None {return "cannot start CLAP processing"}
	return ""
}

@(private)
processor_timing :: proc(inst: ^Instance) -> (latency, tail: int) {
	if p := inst.vst_instance; p != nil {return vst.timing(p)}
	return clap.timing(inst.clap_instance)
}

@(private)
valid_controller :: proc(msg: u32) -> bool {
	if msg & 0xff808000 != 0 {return false}
	switch msg & 0xf0 {
	case 0xb0:
		return (msg >> 8) & 127 == 1
	case 0xd0:
		return msg >> 16 == 0
	case 0xe0:
		return true
	}
	return false
}

@(private)
valid_events :: proc(events: []Event, frames, n_settings, id_limit: int) -> bool {
	if len(events) + n_settings > MAX_BLOCK_EVENTS {return false}
	for e, i in events {
		if e.channel < 0 ||
		   e.channel >= 16 ||
		   (e.midi != 0 && !valid_controller(e.midi)) ||
		   e.key < 0 ||
		   e.key > 127 ||
		   e.velocity < 0 ||
		   e.velocity > 127 ||
		   e.offset < 0 ||
		   (i > 0 && e.offset < events[i - 1].offset) ||
		   e.offset >= frames ||
		   e.note_id < 0 ||
		   e.note_id >= id_limit {return false}
	}
	return true
}

// Planar f32. The host reuses per-instance event buffers for each block.
@(private)
process :: proc(
	inst: ^Instance,
	input, output: [2][]f32,
	events: []Event,
	pos: Position,
	settings: []Setting = nil,
) -> bool {
	if !inst.live && !valid_events(events, len(output[0]), 0, MAX_NOTES) {return false}
	if p := inst.vst_instance; p != nil {
		notes := inst.vst_events
		n, mapped := 0, 0
		for e in events {
			if e.midi != 0 {
				if !inst.live {return false}
				inst.vst_midi[mapped] = {i32(e.offset), e.midi}
				mapped += 1
				continue
			}
			// Keep single-channel instruments playable from any keyboard.
			ch := i16(e.channel) if e.channel < p.note_channels else 0
			i := n
			n += 1
			notes[i] = {
				offset = i32(e.offset),
				flags  = u16(inst.live && !pos.scheduled),
			}
			if e.velocity > 0 {
				notes[i].data.on = {
					channel  = ch,
					pitch    = i16(e.key),
					id       = i32(e.note_id),
					velocity = f32(e.velocity) / 127,
				}
			} else {
				notes[i].kind = 1
				notes[i].data.off = {
					channel = ch,
					pitch   = i16(e.key),
					id      = i32(e.note_id),
				}
			}
		}
		bar_start := -1.0
		if len(pos.grid.points) > 0 {
			bar_start = pos.bar_start
			// Quantized note edges must agree with the block clock even
			// when a tick falls between samples. Reuse the beat for ties.
			beat, offset := pos.beat, i32(0)
			for &note in notes[:n] {
				if !pos.paused && note.offset != offset {
					offset = note.offset
					beat = beat_at(pos, int(pos.frame) + int(offset))
				}
				note.beat = beat
			}
		}
		p.transport.tempo = pos.tempo
		p.transport.numerator = i32(pos.meter.numerator)
		p.transport.denominator = i32(pos.meter.denominator)
		p.transport.project_frame = pos.frame
		p.transport.continuous_frame = pos.continuous
		p.transport.cycle_start = beat_at(pos, pos.cycle[0])
		p.transport.cycle_end = beat_at(pos, pos.cycle[1])
		p.transport.flags &~= 1 << 1 | 1 << 2 | 1 << 12
		if !pos.paused {p.transport.flags |= 1 << 1}
		if pos.cycle[1] > pos.cycle[0] {p.transport.flags |= 1 << 2 | 1 << 12}
		ok := vst.process(
			p,
			input,
			output,
			notes[:n],
			pos.beat,
			settings,
			inst.vst_midi[:mapped],
			bar_start,
		)
		if !ok && inst.live {
			inst.live_error = .VST3_Restart if vst.reopen_requested(p) else .VST3_Process
		}
		return ok
	}
	if inst.live {
		switch clap.service_live(inst.clap_instance) {
		case .Ready:
		case .Restart_Requested:
			inst.live_error = .CLAP_Restart
			return false
		case .Parameters_Changed:
			inst.live_error = .CLAP_Parameters
			return false
		case .Invalid_State:
			inst.live_error = .CLAP_Service
			return false
		}
	}
	notes := inst.clap_events[:len(settings) + len(events)]
	for s, i in settings {
		notes[i] = clap.Param_Event {
			param_id = s.id,
			value    = s.value,
			flags    = clap.EVENT_IS_LIVE,
		}
	}
	used := len(settings)
	for e in events {
		if e.midi != 0 {
			if !inst.live {return false}
			if !inst.clap_instance.ports.supports_midi {continue}
			notes[used] = clap.Midi_Event {
				flags         = 0 if pos.scheduled else clap.EVENT_IS_LIVE,
				sample_offset = u32(e.offset),
				data          = {u8(e.midi), u8(e.midi >> 8), u8(e.midi >> 16)},
			}
			used += 1
			continue
		}
		notes[used] = clap.Note_Event {
			channel       = i16(e.channel),
			flags         = clap.EVENT_IS_LIVE if inst.live && !pos.scheduled else 0,
			sample_offset = u32(e.offset),
			note_id       = i32(e.note_id),
			key           = i16(e.key),
			kind          = .Note_On if e.velocity > 0 else .Note_Off,
			velocity      = f64(e.velocity) / 127,
		}
		used += 1
	}
	notes = notes[:used]
	clock := clap_transport(pos)
	_, err := clap.process(
		inst.clap_instance,
		u32(len(output[0])),
		{input[0], input[1]},
		{output[0], output[1]},
		notes,
		transport = &clock,
	)
	if err != .None && inst.live {
		inst.live_error = .Bad_Events if err == .Event_Invalid else .CLAP_Process
	}
	return err == .None
}
