// A window owns a fresh, inactive instance in its own process. Apply saved
// overrides before showing it and capture edited values before detaching.
// Never instantiate a GUI for inspect, render, live or state restoration.
package pluginhost

import clap "../claphost"
import vst "../vst3host"

Editor :: struct {
	instance: ^Instance,
	seed:     []Setting,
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
	return {inst, seed}, ""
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

save_editor :: proc(e: ^Editor, output: string) -> string {
	inst := e.instance
	// A controller-only VST3 change need never reach the inactive processor.
	// CLAP flushes queued editor changes while inactive. Compare all controls
	// for indirect preset changes, including those without a gesture.
	gestures: []Setting
	if p := inst.vst_instance; p != nil {
		if why := vst.service_editor(p); why != "" {return why}
		gestures = vst.editor_values(p)
		if why := validate_settings(&inst.info, gestures); why != "" {return why}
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
		if n == len(changes) {return "more than 512 edited parameter overrides"}
		changes[n] = {param.id, value}
		n += 1
	}
	_, why := save_state(inst, changes[:n], output)
	return why
}
