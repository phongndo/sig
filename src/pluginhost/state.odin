// Sig instance snapshots pair one exact class ID with bounded opaque native
// state and explicit host parameter overrides. They never select a binary.
package pluginhost

import clap "../claphost"
import "../files"
import vst "../vst3host"
import le "core:encoding/endian"
import "core:hash"
import "core:math"
import "core:strings"
import "core:unicode/utf8"

MAX_NATIVE_BYTES :: vst.MAX_NATIVE_BYTES
@(private)
STATE_HEADER :: 28
@(private)
STATE_MAGIC :: "SIGINST1"
@(private)
MAX_STATE_BYTES :: STATE_HEADER + 1024 + MAX_SETTINGS * 12 + MAX_NATIVE_BYTES + 4

State_Report :: struct {
	ok:                                                bool,
	format, id, output, state_kind:                    string,
	state_controls, component_bytes, controller_bytes: int,
}

@(private)
Snapshot :: struct {
	id:       string,
	native:   bool,
	blobs:    vst.Native_State,
	controls: []Setting,
}

// Fixed little-endian fields and exact lengths are checked before any
// native code runs. CRC32 catches damaged files, never establishes trust.
@(private)
read_snapshot :: proc(format, id, path: string) -> (Snapshot, string) {
	raw, err := files.read(path, MAX_STATE_BYTES)
	if err != "" {return {}, err}
	if len(raw) < STATE_HEADER + 4 ||
	   string(raw[:8]) != STATE_MAGIC ||
	   raw[10] != 0 ||
	   raw[11] != 0 ||
	   hash.crc32(raw[:len(raw) - 4]) != le.unchecked_get_u32le(raw[len(raw) - 4:]) {
		return {}, "invalid or damaged Sig plug-in state"
	}
	if (format == "clap" && raw[8] != 1) ||
	   (format == "vst3" && raw[8] != 2) {return {}, "state format mismatch"}
	flags := raw[9]
	class_len := int(le.unchecked_get_u32le(raw[12:]))
	n := int(le.unchecked_get_u32le(raw[16:]))
	a := int(le.unchecked_get_u32le(raw[20:]))
	b := int(le.unchecked_get_u32le(raw[24:]))
	if class_len < 1 ||
	   class_len > 1024 ||
	   n > MAX_SETTINGS ||
	   a + b > MAX_NATIVE_BYTES ||
	   STATE_HEADER + class_len + n * 12 + a + b + 4 != len(raw) ||
	   flags > 3 ||
	   flags == 2 ||
	   flags == 0 && (a != 0 || n == 0) ||
	   flags != 3 && b != 0 ||
	   format == "clap" && flags == 3 {
		return {}, "invalid plug-in state layout"
	}
	at := STATE_HEADER + class_len
	class := string(raw[STATE_HEADER:at])
	if format == "vst3" {
		if len(class) != 32 {return {}, "invalid VST3 state class ID"}
		for ch in class {
			if !strings.contains_rune(
				"0123456789ABCDEF",
				ch,
			) {return {}, "invalid VST3 state class ID"}
		}
	}
	if strings.contains(class, "\x00") ||
	   !utf8.valid_string(class) ||
	   (id != "" && id != class && !(format == "vst3" && strings.equal_fold(id, class))) {
		return {}, "state class ID mismatch"
	}
	result := Snapshot {
		id       = class,
		native   = flags & 1 != 0,
		controls = make([]Setting, n),
	}
	seen := make(map[u32]bool)
	for &setting in result.controls {
		setting.id = le.unchecked_get_u32le(raw[at:])
		setting.value = transmute(f64)le.unchecked_get_u64le(raw[at + 4:])
		if setting.id in seen ||
		   math.is_nan(setting.value) ||
		   math.is_inf(setting.value) {return {}, "invalid saved parameter"}
		seen[setting.id] = true
		at += 12
	}
	result.blobs = {raw[at:at + a], raw[at + a:at + a + b], flags & 2 != 0}
	return result, ""
}

@(private)
encode_snapshot :: proc(format: string, s: Snapshot) -> []byte {
	a, b := s.blobs.component, s.blobs.controller
	raw := make([]byte, STATE_HEADER + len(s.id) + 12 * len(s.controls) + len(a) + len(b) + 4)
	copy(raw, STATE_MAGIC)
	raw[8] = 1 if format == "clap" else 2
	raw[9] = byte(s.native) | (byte(s.blobs.has_controller) << 1)
	le.unchecked_put_u32le(raw[12:], u32(len(s.id)))
	le.unchecked_put_u32le(raw[16:], u32(len(s.controls)))
	le.unchecked_put_u32le(raw[20:], u32(len(a)))
	le.unchecked_put_u32le(raw[24:], u32(len(b)))
	at := STATE_HEADER + copy(raw[STATE_HEADER:], s.id)
	for c in s.controls {
		le.unchecked_put_u32le(raw[at:], c.id)
		le.unchecked_put_u64le(raw[at + 4:], transmute(u64)c.value)
		at += 12
	}
	at += copy(raw[at:], a)
	at += copy(raw[at:], b)
	le.unchecked_put_u32le(raw[at:], hash.crc32(raw[:at]))
	return raw
}

open :: proc(
	format, path: string,
	id := "",
	state_path := "",
	live := false,
) -> (
	^Instance,
	string,
) {
	state: Snapshot
	class := id
	if state_path != "" {
		why: string
		state, why = read_snapshot(format, id, state_path)
		if why != "" {return nil, why}
		class = state.id
	}
	inst, err := open_native(format, path, class, &state, live)
	if err != "" {return nil, err}
	if state_path != "" {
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
	if err := files.publish(output, encode_snapshot(inst.info.format, s));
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
