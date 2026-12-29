// A window owns a fresh, inactive instance in its own process. Apply saved
// overrides before showing it and capture edited values before detaching.
// Never instantiate a GUI for inspect, render, live or state restoration.
package pluginhost

import clap "../claphost"
import vst "../vst3host"

Editor :: struct {
	instance: ^Instance,
	seed:     []Setting,
	live_on:  bool,
}

open_editor :: proc(
	format, path, id, state_path: string,
	controls: []Setting,
	parent, owner: rawptr,
	resize: proc "c" (owner: rawptr, w, h: u32) -> bool,
	scale: f64,
) -> (
	Editor,
	string,
) {
	if id == "" || parent == nil || resize == nil {return {}, "invalid plug-in editor request"}
	inst, why := open(format, path, id, state_path, editor = true)
	if why != "" {return {}, why}
	ok := false
	defer if !ok {close(inst)}
	seed, problem := merge_controls(inst, controls)
	if problem != "" {return {}, problem}
	if p := inst.vst_instance; p != nil {
		why = vst.attach_editor(p, seed, parent, owner, resize, scale)
	} else {
		p := inst.clap_instance
		if len(seed) != 0 {
			events := make([]clap.Param_Event, len(seed))
			for c, i in seed {
				events[i] = {
					param_id = c.id,
					value    = c.value,
				}
			}
			if _, _, err := clap.flush_params(p, events);
			   err != .None {return {}, "cannot restore CLAP editor controls"}
		}
		why = clap.attach_editor(p, parent, owner, resize, scale)
	}
	if why != "" {return {}, why}
	ok = true
	return {inst, seed, false}, ""
}

scale_editor :: proc(e: ^Editor, scale: f64) {
	if p := e.instance.vst_instance; p != nil {
		vst.scale_editor(p, scale)
	} else {
		clap.scale_editor(e.instance.clap_instance, scale)
	}
}

service_editor :: proc(e: ^Editor, now_ms: u64) -> (closed: bool, problem: string) {
	if p := e.instance.vst_instance; p != nil {
		vst.tick_editor(p, now_ms)
		return false, vst.service_editor(p)
	}
	return clap.service_editor(e.instance.clap_instance, now_ms)
}

// Enable live audio processing on an open plug-in editor so musicians hear
// every parameter tweak and MIDI note in real time while the native GUI is open.
activate_live_editor :: proc(e: ^Editor, rate, max_frames: int) -> string {
	if e == nil || e.instance == nil {return "missing plug-in editor"}
	if e.live_on {return ""}
	e.instance.live = true
	if why := prepare_live(e.instance, rate, max_frames, e.seed); why != "" {
		e.instance.live = false
		return why
	}
	e.live_on = true
	return ""
}

// Cleanly stop real-time audio processing before saving or closing the editor.
deactivate_live_editor :: proc(e: ^Editor) {
	if e == nil || e.instance == nil || !e.live_on {return}
	inst := e.instance
	if p := inst.vst_instance; p != nil {
		_ = vst.deactivate(p)
	} else if p := inst.clap_instance; p != nil {
		_ = clap.stop_processing(p)
		_ = clap.deactivate(p)
	}
	e.live_on = false
	inst.live = false
	inst.rate, inst.max_frames = 0, 0
}

// Pull recent GUI parameter changes and process one real-time stereo block so
// hardware MIDI controller notes and UI edits are heard while the window stays open.
process_editor_audio :: proc(
	e: ^Editor,
	input, output: [2][]f32,
	events: []Event,
	frame: int,
	tempo: f64,
) -> string {
	if e == nil ||
	   e.instance == nil ||
	   !e.live_on {return "plug-in editor live audio is not active"}
	inst := e.instance
	edits: [MAX_LIVE_SETTINGS]Setting
	n := 0
	if p := inst.vst_instance; p != nil && p.handler.editor != nil {
		if why := vst.service_editor(p); why != "" {return why}
		for s in vst.editor_values(p) {
			if n >= len(edits) {break}
			if param, ok := inst.controls[s.id]; ok && param.value != s.value {
				edits[n] = s
				n += 1
			}
		}
	} else if p := inst.clap_instance; p != nil {
		for param in inst.info.parameters {
			if !param.writable || n >= len(edits) {continue}
			if val, err := clap.param_value(p, param.id); err == .None && val != param.value {
				edits[n] = Setting{param.id, val}
				n += 1
			}
		}
	}
	if !process_live(inst, input, output, events, edits[:n], frame, tempo) {
		return live_error_message(inst.live_error)
	}
	return ""
}

save_editor :: proc(e: ^Editor, output: string) -> string {
	inst := e.instance
	// A controller-only VST3 change need never reach the inactive processor.
	// CLAP flushes queued editor changes while inactive. Compare all controls
	// for indirect preset changes, including those without a gesture.
	gestures: []Setting
	if p := inst.vst_instance; p != nil {
		if why := vst.service_editor(p); why != "" {return why}
		gestures = vst.editor_values(p)
		when #config(SIG_WINDOW_FIXTURE, false) || #config(SIG_PLUGIN_TEST, false) {
			if why := validate_settings(&inst.info, gestures); why != "" {return why}
		}
	} else {
		closed, why := clap.service_editor(inst.clap_instance, 0, saving = true)
		if why != "" {return why}
		if closed {return "CLAP editor closed before capture"}
	}
	changes := make([]Setting, MAX_SETTINGS)
	n := 0
	for param in inst.info.parameters {
		if !param.writable {continue}
		value: f64
		if p := inst.vst_instance; p != nil {
			t := p.controller
			value = t.v.get(t, param.id)
		} else {
			err: clap.Error
			value, err = clap.param_value(inst.clap_instance, param.id)
			if err != .None {return "cannot read edited CLAP controls"}
		}
		keep := value != param.value
		for s in e.seed {if param.id == s.id {keep = true; break}}
		for s in gestures {if param.id == s.id {value, keep = s.value, true; break}}
		if !keep {continue}
		when #config(SIG_WINDOW_FIXTURE, false) || #config(SIG_PLUGIN_TEST, false) {
			if n == len(changes) {return "more than 512 edited parameter overrides"}
		} else {
			// Real samplers (e.g. Kontakt 8) can change >512 host parameters on library load.
			// Clamp value cleanly and cap explicit overrides; save_state still writes the full native blob.
			if n == len(changes) {break}
			value = clamp(value, param.min, param.max)
		}
		changes[n] = {param.id, value}
		n += 1
	}
	_, why := save_state(inst, changes[:n], output)
	return why
}
