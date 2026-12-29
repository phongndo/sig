package pluginhost

import clap "../claphost"
import "../files"
import "../pluginstate"
import vst "../vst3host"

MAX_NATIVE_BYTES :: pluginstate.MAX_NATIVE_BYTES
MAX_SETTINGS :: pluginstate.MAX_SETTINGS
@(private)
Snapshot :: pluginstate.Snapshot

State_Report :: struct {
	ok:                                                bool,
	format, id, output, state_kind:                    string,
	state_controls, component_bytes, controller_bytes: int,
}

// Nil and the legacy empty path mean a fresh instance. A supplied byte
// slice is always a snapshot, even when empty or malformed.
State_Source :: union {
	string,
	[]byte,
}

@(private)
read_state :: proc(format, id: string, source: State_Source) -> (Snapshot, string) {
	if source == nil {return {}, ""}
	raw: []byte
	switch value in source {
	case string:
		if value == "" {return {}, ""}
		why: string
		raw, why = files.read(value, pluginstate.MAX_STATE_BYTES)
		if why != "" {return {}, why}
	case []byte:
		raw = value
	}
	return pluginstate.decode(format, id, raw)
}

open :: proc(
	format, path: string,
	id := "",
	source: State_Source = nil,
	live := false,
	editor := false,
) -> (
	^Instance,
	string,
) {
	state, read_err := read_state(format, id, source)
	if read_err != "" {return nil, read_err}
	class := state.id if state.id != "" else id
	if live && editor {return nil, "editor cannot share a live instance"}
	inst, err := open_native(format, path, class, &state, live, editor)
	if err != "" {return nil, err}
	if state.id != "" {
		if why := validate_settings(&inst.info, state.controls);
		   why != "" {close(inst); return nil, why}
		inst.saved = state.controls
		inst.info.state_kind = "native" if state.native else "parameters"
		inst.info.state_controls = len(state.controls)
		for &p in inst.info.parameters {
			for setting in state.controls {if setting.id == p.id {p.value = setting.value; break}}
		}
	}
	return inst, ""
}

// Explicit values win over saved values. Validate and deduplicate the final
// parameter queue once per request, outside all processing callbacks.
@(private)
merge_controls :: proc(inst: ^Instance, changes: []Setting) -> ([]Setting, string) {
	if why := validate_settings(&inst.info, changes); why != "" {return nil, why}
	if len(inst.saved) == 0 {return changes, ""}
	if len(changes) == 0 {return inst.saved, ""}
	result := make([]Setting, len(inst.saved) + len(changes))
	n := copy(result, inst.saved)
	for change in changes {
		i := 0
		for i < n && result[i].id != change.id {i += 1}
		if i == n {n += 1}
		result[i] = change
	}
	if n > MAX_SETTINGS {return nil, "more than 512 combined parameter overrides"}
	return result[:n], ""
}

// Capture inactive native state. Host overrides remain distinct because
// VST3 DSP parameters first take effect in the process queue. Saving must
// not synthesize an extra block or advance an instrument's clock.
save_state :: proc(inst: ^Instance, changes: []Setting, output: string) -> (State_Report, string) {
	if inst == nil || !inst.info.ok || output == "" {return {}, "invalid instance or destination"}
	controls, why := merge_controls(inst, changes)
	if why != "" {return {}, why}
	storage := make([]byte, MAX_NATIVE_BYTES)
	s := Snapshot {
		id       = inst.info.id,
		controls = controls,
	}
	if inst.vst_instance != nil {
		s.blobs, s.native, why = vst.save_native(inst.vst_instance, storage)
	} else {
		n: int
		n, s.native, why = clap.save_native(inst.clap_instance, storage)
		s.blobs.component = storage[:n]
	}
	if why != "" {return {}, why}
	if !s.native {
		if inst.info.state_kind == "native" {return {}, "native state can no longer be captured"}
		// With no native extension, retain all writable parameter values.
		values := make([]Setting, min(len(inst.info.parameters), MAX_SETTINGS))
		n := 0
		for p in inst.info.parameters {
			if !p.writable {continue}
			if n == len(values) {return {}, "parameter-only state exceeds 512 writable controls"}
			values[n] = {p.id, p.value}
			for c in changes {if p.id == c.id {values[n].value = c.value; break}}
			n += 1
		}
		if n == 0 {return {}, "plug-in has neither native state nor writable parameters"}
		s.controls = values[:n]
		if problem := validate_settings(&inst.info, s.controls); problem != "" {return {}, problem}
	}
	if err := files.publish(output, pluginstate.encode(inst.info.format, s));
	   err != "" {return {}, err}
	return {
			ok = true,
			format = inst.info.format,
			id = s.id,
			output = output,
			state_kind = "native" if s.native else "parameters",
			state_controls = len(s.controls),
			component_bytes = len(s.blobs.component),
			controller_bytes = len(s.blobs.controller),
		},
		""
}
