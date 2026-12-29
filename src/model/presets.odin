// Inert references to immutable SIGINST1 assets. The class identifies a
// processor within a user-chosen module. It is never a path or a Sig ID.
package model

import "core:unicode"
import "core:unicode/utf8"

MAX_PLUGIN_PRESETS :: 128
MAX_PLUGIN_CLASS_BYTES :: 1024
MAX_PRESET_BYTES :: 28 + MAX_PLUGIN_CLASS_BYTES + 512 * 12 + (8 << 20) + 4
MAX_PROJECT_PRESET_BYTES :: 128 << 20

Plugin_Preset :: struct {
	id, name, track:          string,
	format, class_id, sha256: string,
	bytes:                    int,
}

// Track tags organize the bank. MIDI sounds and channel prints retain links.
preset_in_use :: proc(p: ^Project, id: string) -> bool {
	if id == "" {return false}
	for &s in p.samples {if s.preset == id {return true}}
	for &c in p.prints {if c.preset == id {return true}}
	return false
}

valid_plugin_class :: proc(format, id: string) -> bool {
	switch format {
	case "vst3":
		if len(id) != 32 {return false}
		for c in id {
			if !(c >= '0' && c <= '9' || c >= 'A' && c <= 'F') {return false}
		}
	case "clap":
		if len(id) == 0 ||
		   len(id) > MAX_PLUGIN_CLASS_BYTES ||
		   !utf8.valid_string(id) {return false}
		for c in id {if !unicode.is_print(c) {return false}}
	case:
		return false
	}
	return true
}

valid_preset_sha256 :: proc(hash: string) -> bool {
	if len(hash) != 64 {return false}
	for c in hash {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
	}
	return true
}

@(private)
validate_presets :: proc(tracks: []Track, presets: []Plugin_Preset) -> string {
	if len(presets) > MAX_PLUGIN_PRESETS {return "too many plug-in presets"}
	if !unique(presets) {return "invalid or duplicate preset ID"}
	// Each referenced file counts once, even when several tracks use it.
	seen := make(map[string]int, len(presets))
	defer delete(seen)
	total := 0
	for &p, i in presets {
		if !valid_name(p.name) {return "invalid preset name"}
		if p.track != "" && index(tracks, p.track) < 0 {return "unknown preset track"}
		if !valid_plugin_class(p.format, p.class_id) {return "invalid preset format or class ID"}
		if !valid_preset_sha256(p.sha256) {return "invalid preset digest"}
		if p.bytes < 32 + len(p.class_id) ||
		   p.bytes > MAX_PRESET_BYTES {return "invalid preset size"}
		if j, ok := seen[p.sha256]; ok {
			q := &presets[j]
			if p.format != q.format || p.class_id != q.class_id || p.bytes != q.bytes {
				return "inconsistent preset asset metadata"
			}
			continue
		}
		seen[p.sha256] = i
		total += p.bytes
		if total > MAX_PROJECT_PRESET_BYTES {return "preset assets exceed 128 MiB"}
	}
	return ""
}
