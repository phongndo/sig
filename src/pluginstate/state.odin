// Sig instance snapshots pair one exact class ID with bounded opaque native
// state and explicit host parameter overrides. They never select a binary.
package pluginstate

import le "core:encoding/endian"
import "core:hash"
import "core:math"
import "core:strings"
import "core:unicode/utf8"

MAX_NATIVE_BYTES :: 8 << 20
MAX_SETTINGS :: 512
@(private)
STATE_HEADER :: 28
@(private)
STATE_MAGIC :: "SIGINST1"
MAX_STATE_BYTES :: STATE_HEADER + 1024 + MAX_SETTINGS * 12 + MAX_NATIVE_BYTES + 4

Setting :: struct {
	id:    u32,
	value: f64,
}

Native_State :: struct {
	component, controller: []byte,
	has_controller:        bool,
}

Snapshot :: struct {
	id:       string,
	native:   bool,
	blobs:    Native_State,
	controls: []Setting,
}

// Read a saved sound without searching for or loading any native module.
// The class ID and native blobs borrow raw, so retain it for the request.
inspect :: proc(raw: []byte) -> (format: string, state: Snapshot, why: string) {
	if len(raw) < STATE_HEADER + 4 || len(raw) > MAX_STATE_BYTES {
		return "", {}, "invalid plug-in state size"
	}
	switch raw[8] {
	case 1:
		format = "clap"
	case 2:
		format = "vst3"
	case:
		return "", {}, "unsupported plug-in state format"
	}
	state, why = decode(format, "", raw)
	return
}

// Fixed little-endian fields and exact lengths are checked before any
// native code runs. CRC32 catches damaged files, never establishes trust.
decode :: proc(format, id: string, raw: []byte) -> (Snapshot, string) {
	if format != "clap" && format != "vst3" {return {}, "state format mismatch"}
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

encode :: proc(format: string, s: Snapshot) -> []byte {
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
