// Inert, pre-fader prints. A missing link invalidates a print without
// preventing the project from opening, or undo from restoring the link.
package model

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:mem"

MAX_FREEZES :: 32
FREEZE_RATE :: 48_000
MAX_FREEZE_FRAMES :: 600 * FREEZE_RATE

Frozen_Lane :: struct {
	track, sample, source_sha256, wav_sha256: string,
	frames:                                   int,
	bypassed:                                 bool,
}

freeze_index :: proc(p: ^Project, track, sample: string) -> int {
	for &f, i in p.freezes {
		if f.track == track && f.sample == sample {return i}
	}
	return -1
}

// A lane survives mute and temporary removal within a transaction.
// Check each referenced pattern at most once, including linked clips.
Lane_Presence :: enum {
	Absent,
	Muted,
	Audible,
}
freeze_presence :: proc(p: ^Project, f: ^Frozen_Lane) -> Lane_Presence {
	if p == nil || len(p.patterns) > MAX_ITEMS || len(p.clips) > MAX_CLIPS {return .Absent}
	checked, contains: [MAX_ITEMS]bool
	found := Lane_Presence.Absent
	for &c in p.clips {
		if c.track != f.track {continue}
		i := index(p.patterns, c.pattern)
		if i < 0 {continue}
		if !checked[i] {
			checked[i] = true
			for &n in p.patterns[i].notes {
				if n.sample == f.sample {contains[i] = true; break}
			}
		}
		if contains[i] {
			if !c.muted {return .Audible}
			found = .Muted
		}
	}
	return found
}

validate_freezes :: proc(p: ^Project) -> string {
	if len(p.freezes) > MAX_FREEZES {return "too many frozen lanes"}
	for &f, i in p.freezes {
		if index(p.tracks, f.track) < 0 {return "unknown frozen lane track"}
		s := index(p.samples, f.sample)
		if s < 0 || p.samples[s].kind != SOUND_MIDI {return "freeze requires a MIDI sound"}
		if !valid_preset_sha256(f.source_sha256) || !valid_preset_sha256(f.wav_sha256) {
			return "invalid frozen lane digest"
		}
		if f.frames < 1 || f.frames > MAX_FREEZE_FRAMES {return "invalid frozen lane length"}
		for &other in p.freezes[:i] {
			if other.track == f.track && other.sample == f.sample {return "duplicate frozen lane"}
			if other.wav_sha256 == f.wav_sha256 && other.frames != f.frames {
				return "inconsistent frozen WAV lengths"
			}
		}
	}
	return ""
}

freeze_hash :: proc(p: ^Project, track, sample: string) -> (string, string) {
	digest, why := freeze_digest(p, track, sample)
	if why != "" {return "", why}
	return string(hex.encode(digest[:])), ""
}

freeze_current :: proc(p: ^Project, f: ^Frozen_Lane) -> bool {
	if f == nil || !valid_preset_sha256(f.source_sha256) {return false}
	digest, why := freeze_digest(p, f.track, f.sample)
	if why != "" {return false}
	expected: Freeze_Digest
	hex.decode_into_buffer(transmute([]byte)f.source_sha256, expected[:])
	return digest == expected
}

@(private)
Freeze_Digest :: [sha2.DIGEST_SIZE_256]byte

// Versioned little-endian input to the hash. Boundaries are fixed-width or
// length-prefixed. Never serialize native structs, pointers, editor labels,
// effect settings or project revisions into the identity of a MIDI take.
@(private)
freeze_word :: proc(h: ^sha2.Context_256, n: int) {
	word := [1]u32le{u32le(n)}
	sha2.update(h, mem.slice_to_bytes(word[:]))
}

@(private)
freeze_text :: proc(h: ^sha2.Context_256, text: string) {
	freeze_word(h, len(text))
	sha2.update(h, transmute([]byte)text)
}

// Append a tagged map only for mapped projects. The empty-map digest
// remains byte-for-byte identical to the original constant-tempo one.
@(private)
freeze_tempos :: proc(h: ^sha2.Context_256, p: ^Project) {
	if len(p.meter_points) != 0 {
		freeze_text(h, "Sig meter points v1")
		freeze_word(h, len(p.meter_points))
		for pt in p.meter_points {
			freeze_word(h, pt.tick)
			freeze_word(h, pt.numerator)
			freeze_word(h, pt.denominator)
		}
	}
	if len(p.tempo_points) == 0 {return}
	freeze_text(h, "Sig tempo points v1")
	freeze_word(h, len(p.tempo_points))
	for pt in p.tempo_points {
		freeze_word(h, pt.tick)
		freeze_word(h, pt.tempo_milli)
	}
}

@(private)
Freeze_Pattern :: struct {
	checked: bool,
	notes:   int,
	digest:  Freeze_Digest,
}

// Hash each placed pattern once. Linked repetitions cost one tick and one
// digest each, even if the expanded score would exceed the host note cap.
@(private)
freeze_pattern :: proc(pattern: ^Pattern, sample: string) -> Freeze_Pattern {
	result := Freeze_Pattern {
		checked = true,
	}
	for &n in pattern.notes {if n.sample == sample {result.notes += 1}}
	if result.notes == 0 {return result}
	h: sha2.Context_256
	sha2.init_256(&h)
	freeze_word(&h, pattern.length)
	freeze_word(&h, result.notes)
	for &n in pattern.notes {
		if n.sample != sample {continue}
		words := [4]u32le{u32le(n.tick), u32le(n.key), u32le(n.velocity), u32le(n.duration)}
		sha2.update(&h, mem.slice_to_bytes(words[:]))
	}
	freeze_word(&h, len(pattern.expression))
	for &e in pattern.expression {
		freeze_text(&h, e.kind)
		freeze_word(&h, expression_order(e.phase))
		freeze_word(&h, e.tick)
		freeze_word(&h, e.value)
	}
	sha2.final(&h, result.digest[:])
	return result
}

// Mirror the scheduled instrument's source selection, prior to track
// mute/solo, routing and inserts. Placement order determines note IDs;
// controller order breaks ties. Clip and note names/IDs are immaterial.
@(private)
freeze_digest :: proc(p: ^Project, track, sample: string) -> (Freeze_Digest, string) {
	if p == nil || len(p.patterns) > MAX_ITEMS || len(p.clips) > MAX_CLIPS {
		return {}, "invalid freeze project"
	}
	if !valid_meters(meter_map(p)) {return {}, "invalid meter map"}
	if len(p.tempo_points) > 0 && !valid_clock(clock(p)) {return {}, "invalid tempo map"}
	ti := index(p.tracks, track)
	if ti < 0 {return {}, "unknown frozen lane track"}
	si := index(p.samples, sample)
	if si < 0 || p.samples[si].kind != SOUND_MIDI {return {}, "freeze requires a MIDI sound"}
	pi := index(p.plugin_presets, p.samples[si].preset)
	if pi < 0 {return {}, "Link a project preset before freezing"}
	preset := &p.plugin_presets[pi]
	meter := resolved_meter(p.meter)
	h: sha2.Context_256
	sha2.init_256(&h)
	freeze_text(&h, "Sig MIDI freeze v1")
	freeze_word(&h, FREEZE_RATE)
	freeze_word(&h, PPQ)
	freeze_word(&h, p.tempo_milli)
	freeze_word(&h, meter.numerator)
	freeze_word(&h, meter.denominator)
	freeze_word(&h, export_channel(p.tracks[ti]))
	for text in ([?]string{track, sample, preset.id, preset.format, preset.class_id, preset.sha256}) {
		freeze_text(&h, text)
	}

	patterns: [MAX_ITEMS]Freeze_Pattern
	total, controls := 0, 0
	for &c in p.clips {
		if c.track != track || c.muted {continue}
		i := index(p.patterns, c.pattern)
		if i < 0 {return {}, "unknown frozen lane pattern"}
		pat := &p.patterns[i]
		part := &patterns[i]
		if !part.checked {part^ = freeze_pattern(pat, sample)}
		if part.notes == 0 {continue}
		if len(pat.expression) > 0 && part.notes != len(pat.notes) {
			return {}, "Use one sound per expressive pattern"
		}
		total += part.notes
		controls += len(pat.expression)
		if total > MAX_NOTES || controls > MAX_NOTES {
			return {}, "MIDI lane exceeds 32768 notes or controllers including repeats"
		}
		freeze_word(&h, c.tick)
		sha2.update(&h, part.digest[:])
	}
	if total == 0 {return {}, "No unmuted notes on this MIDI lane"}
	freeze_tempos(&h, p)
	digest: Freeze_Digest
	sha2.final(&h, digest[:])
	return digest, ""
}
