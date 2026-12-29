// A channel print replaces local sources before the native rack. All
// identities are portable. The project never names a plug-in binary.
package model

import "core:crypto/sha2"
import "core:encoding/hex"

MAX_PRINTS :: 16

Channel_Print :: struct {
	track, preset, source_sha256, media_sha256, wav_sha256: string,
	frames:                                                 int,
	bypassed:                                               bool,
}

Print_Source :: struct {
	sha256:                string,
	// Both masks index p.samples in this snapshot only. Hash actual
	// WAV bytes for samples. Use participants for per-sound listening.
	samples, participants: [MAX_ITEMS]bool,
}

print_index :: proc(p: ^Project, track: string) -> int {
	for &c, i in p.prints {if c.track == track {return i}}
	return -1
}

// A stale or bypassed print remains removable and undoable. Check its
// references here, without requiring a fresh source or available media.
validate_prints :: proc(p: ^Project) -> string {
	if len(p.prints) > MAX_PRINTS {return "too many channel prints"}
	for &c, i in p.prints {
		if index(p.tracks, c.track) < 0 {return "unknown channel print track"}
		if index(p.plugin_presets, c.preset) < 0 {return "unknown channel print preset"}
		if !valid_preset_sha256(c.source_sha256) ||
		   !valid_preset_sha256(c.media_sha256) ||
		   !valid_preset_sha256(c.wav_sha256) {return "invalid channel print digest"}
		if c.frames < 1 || c.frames > MAX_FREEZE_FRAMES {return "invalid channel print length"}
		for &other in p.prints[:i] {
			if c.track == other.track {return "duplicate channel print"}
			if c.wav_sha256 == other.wav_sha256 && c.frames != other.frames {
				return "inconsistent printed WAV lengths"
			}
		}
		for &f in p.freezes {
			if c.wav_sha256 == f.wav_sha256 && c.frames != f.frames {
				return "inconsistent printed WAV lengths"
			}
		}
	}
	return ""
}

@(private)
Print_Pattern :: struct {
	checked, playable: bool,
	digest:            Freeze_Digest,
}

// The scheduler removes silent MIDI notes before applying the pedal
// and pitch wheel. Hash actual frozen voices separately below.
@(private)
print_pattern :: proc(
	p: ^Project,
	pat: ^Pattern,
	by_id: map[string]int,
	src: ^Print_Source,
) -> (
	Print_Pattern,
	string,
) {
	h: sha2.Context_256
	sha2.init_256(&h)
	part := Print_Pattern {
		checked = true,
	}
	keys, gated_loop := false, false
	for &n in pat.notes {
		i, ok := by_id[n.sample]
		if !ok {return {}, "unknown channel print sample"}
		src.participants[i] = true
		s := &p.samples[i]
		if s.kind == SOUND_MIDI {continue}
		if s.kind == SOUND_KEYS {
			keys = true
		} else if s.kind == "" {
			src.samples[i] = true
			if n.duration > 0 && s.loop_end > 0 {gated_loop = true}
		} else {return {}, "unknown channel print sound"}
		part.playable = true
		freeze_text(&h, s.id)
		freeze_text(&h, s.kind)
		for v in ([?]int{n.tick, n.key, n.velocity, n.duration}) {freeze_word(&h, v)}
		if s.kind == "" && n.duration > 0 {
			freeze_word(&h, s.loop_start)
			freeze_word(&h, s.loop_end)
		}
	}
	if !part.playable {return part, ""}
	freeze_word(&h, 0) // zero-length sample ID ends the note list
	if keys || gated_loop {
		// The pattern edge releases held gates. Only Keys bend.
		freeze_word(&h, pat.length)
		for &e in pat.expression {
			if e.kind != "sustain" && !(keys && e.kind == "bend" && e.tick < pat.length) {continue}
			freeze_text(&h, e.kind)
			freeze_word(&h, expression_order(e.phase))
			freeze_word(&h, e.tick)
			freeze_word(&h, e.value)
		}
	}
	sha2.final(&h, part.digest[:])
	return part, ""
}

@(private)
print_window :: proc(h: ^sha2.Context_256, a: Audio_Clip) {
	for n in ([?]int{a.rate, a.origin_tick, a.origin_frame, a.start_frame, a.end_frame}) {
		freeze_word(h, n)
	}
}

// Both sides of a blend use the intersection of their resampled clocks.
// The peer's source, gain, ramps and mutes never enter this channel.
@(private)
print_recording :: proc(h: ^sha2.Context_256, p: ^Project, a: Audio_Clip) -> string {
	print_window(h, a)
	for n in ([?]int{a.frames, a.fade_start, a.fade_end, a.fade_in, a.fade_out}) {freeze_word(h, n)}
	i := blend_index(p, a.id)
	if i < 0 {freeze_word(h, 0); return ""}
	b := p.blends[i]
	incoming := b.to == a.id
	peer, ok := audio_clip(p, b.from if incoming else b.to)
	if !ok {return "missing channel print blend partner"}
	freeze_word(h, 2 if incoming else 1)
	for n in ([?]int{b.start_tick, b.end_tick, b.milliseconds}) {freeze_word(h, n)}
	print_window(h, peer)
	return ""
}

// Versioned, length-prefixed strings and little-endian 32-bit words as
// in freeze_digest. Each pattern is processed once, independently of the
// number of linked placements. Keep arrangement order for coincident
// voices. The caller combines this with the selected WAV media digest.
print_source :: proc(p: ^Project, track, preset: string) -> (Print_Source, string) {
	if p == nil ||
	   max(len(p.tracks), len(p.samples), len(p.patterns)) > MAX_ITEMS ||
	   len(p.clips) > MAX_CLIPS ||
	   len(p.audio_clips) > len(p.clips) ||
	   len(p.freezes) > MAX_FREEZES ||
	   len(p.blends) > MAX_BLENDS {return {}, "invalid channel print project"}
	if !valid_meters(meter_map(p)) {return {}, "invalid meter map"}
	if len(p.tempo_points) > 0 && !valid_clock(clock(p)) {return {}, "invalid tempo map"}
	if index(p.tracks, track) < 0 {return {}, "unknown channel print track"}
	for &r in p.routes {
		if r.destination == track {return {}, "choose a source track without incoming routes"}
	}
	pi := index(p.plugin_presets, preset)
	if pi < 0 {return {}, "unknown channel print preset"}
	fx := &p.plugin_presets[pi]
	if !valid_plugin_class(fx.format, fx.class_id) || !valid_preset_sha256(fx.sha256) {
		return {}, "invalid channel print preset"
	}
	meter := resolved_meter(p.meter)
	h: sha2.Context_256
	sha2.init_256(&h)
	freeze_text(&h, "Sig pre-insert v1")
	for v in ([?]int{FREEZE_RATE, PPQ, p.tempo_milli, meter.numerator, meter.denominator}) {freeze_word(&h, v)}
	for text in ([?]string{track, preset, fx.format, fx.class_id, fx.sha256}) {freeze_text(&h, text)}

	src: Print_Source
	by_id := make(map[string]int, len(p.samples))
	defer delete(by_id)
	for &s, i in p.samples {by_id[s.id] = i}
	patterns: [MAX_ITEMS]Print_Pattern
	notes, controls := 0, 0
	playable := false
	for &c in p.clips {
		if c.track != track || c.muted {continue}
		i := index(p.patterns, c.pattern)
		if i < 0 {return {}, "unknown channel print pattern"}
		part := &patterns[i]
		if !part.checked {
			pat := &p.patterns[i]
			notes += len(pat.notes)
			controls += len(pat.expression)
			if notes > MAX_NOTES ||
			   controls >
				   MAX_EXPRESSION_EVENTS {return {}, "channel print pattern limits exceeded"}
			why: string
			part^, why = print_pattern(p, pat, by_id, &src)
			if why != "" {return {}, why}
		}
		if !part.playable {continue}
		playable = true
		freeze_word(&h, 1)
		freeze_word(&h, c.tick)
		sha2.update(&h, part.digest[:])
		a, edited := audio_clip(p, c.id)
		freeze_word(&h, int(edited))
		if edited {
			if why := print_recording(&h, p, a); why != "" {return {}, why}
		}
	}
	// Match audio.frozen_events. A muted lane contributes no voices.
	// A changed channel, MIDI arrangement or linked instrument requires
	// the underlying freeze to be repaired before it can be printed.
	for &f in p.freezes {
		if f.track != track || f.bypassed {continue}
		if !freeze_current(p, &f) {
			if freeze_presence(p, &f) == .Muted {continue}
			return {}, "reprint, bypass or thaw the stale MIDI lane first"
		}
		playable = true
		freeze_word(&h, 2)
		freeze_text(&h, f.sample)
		freeze_text(&h, f.source_sha256)
		freeze_text(&h, f.wav_sha256)
		freeze_word(&h, f.frames)
	}
	if !playable {return {}, "no unmuted audio on this source track"}
	freeze_tempos(&h, p)
	digest: Freeze_Digest
	sha2.final(&h, digest[:])
	src.sha256 = string(hex.encode(digest[:]))
	return src, ""
}
