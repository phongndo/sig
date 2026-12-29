package model

import "core:unicode/utf8"

MAX_NOTES :: 65536
MAX_ITEMS :: 256
MAX_CLIPS :: 8192

valid_id :: proc(id: string) -> bool {
	if len(id) < 1 || len(id) > 64 {return false}
	for c in id {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '_' || c == '-') {return false}
	}
	return true
}

// The model checks the shape even when the WAV is offline. The asset
// adapter checks the actual end frame when setting a loop.
valid_loop :: proc(start, end: int) -> bool {
	return(
		(start == 0 && end == 0) ||
		(start >= 0 && end <= 16 << 20 && end >= start && end - start >= 32) \
	)
}

valid_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 128 || !utf8.valid_string(name) {return false}
	for c in name {
		if c < 32 || c == 127 {return false}
	}
	return true
}

index :: proc(items: []$T, id: string) -> int {
	for item, i in items {
		if item.id == id {return i}
	}
	return -1
}

unique :: proc(items: []$T) -> bool {
	seen := make(map[string]bool, len(items))
	defer delete(seen)
	return index_unique(items, &seen)
}

@(private)
index_unique :: proc(items: []$T, seen: ^map[string]bool) -> bool {
	for item in items {
		if !valid_id(item.id) || item.id in seen^ {return false}
		seen^[item.id] = true
	}
	return true
}

validate :: proc(p: ^Project) -> string {
	if !valid_name(p.name) {return "invalid project name"}
	if !valid_meters(meter_map(p)) {return "invalid time signature"}
	if p.tempo_milli < 20000 ||
	   p.tempo_milli > 400000 {return "tempo must be 20000..400000 milli-BPM"}
	if !valid_clock(clock(p)) {return "invalid or unindexed tempo map"}
	if max(len(p.tracks), len(p.patterns), len(p.samples)) > MAX_ITEMS ||
	   len(p.clips) > MAX_CLIPS {return "project entity limit exceeded"}
	// Reuse the sample index across every note in this snapshot.
	sample_ids := make(map[string]bool, len(p.samples))
	defer delete(sample_ids)
	if !unique(p.tracks) ||
	   !unique(p.patterns) ||
	   !index_unique(p.samples, &sample_ids) ||
	   !unique(p.clips) {return "invalid or duplicate entity ID"}
	for t in p.tracks {
		if !valid_midi_channel(t.midi_channel) {return "invalid MIDI channel"}
		if !(t.output_gain_db >= -120 &&
			   t.output_gain_db <= 0) {return "output gain must be -120..0 dB"}
		if !valid_name(t.name) ||
		   !(t.gain_db >= -120 &&
				   t.gain_db <= 12 &&
				   t.pan >= -1 &&
				   t.pan <= 1) {return "invalid track name, gain (-120..12 dB) or pan (-1..1)"}
	}
	for s in p.samples {
		if !valid_name(s.name) {return "invalid sample name"}
		if s.preset != "" {
			if s.kind != SOUND_MIDI {return "only MIDI sounds can use a plug-in preset"}
			if index(p.plugin_presets, s.preset) <
			   0 {return "MIDI sound refers to missing plug-in preset"}
		}
		if s.kind != "" {
			if !valid_sound(s.kind) {return "unknown sound kind"}
			if s.loop_start != 0 || s.loop_end != 0 {return "sample loops require a WAV"}
			sample_ids[s.id] = false // Present and playable as notes, never as recording data.
		}
		if !valid_loop(
			s.loop_start,
			s.loop_end,
		) {return "expected a loop of at least 32 source frames or 0,0 to disable"}
	}
	count, events := 0, 0
	for pattern in p.patterns {
		if !valid_name(pattern.name) ||
		   pattern.length < 1 ||
		   pattern.length > MAX_TICK {return "invalid pattern name or length"}
		if len(pattern.expression) > 0 {
			events += len(pattern.expression)
			if events > MAX_EXPRESSION_EVENTS {return "too many MIDI expression events"}
			if !unique(pattern.expression) {return "invalid or duplicate expression ID"}
			for e in pattern.expression {
				if !valid_expression(e) ||
				   e.tick >
					   pattern.length {return "invalid expression event or tick outside pattern"}
			}
		}
		count += len(pattern.notes)
		if count > MAX_NOTES {return "too many notes"}
		if !unique(pattern.notes) {return "invalid or duplicate note ID"}
		for n in pattern.notes {
			if n.tick < 0 ||
			   n.tick >= pattern.length ||
			   n.key < 0 ||
			   n.key > 127 ||
			   n.velocity < 1 ||
			   n.velocity > 127 {return "invalid note position, key (0..127) or velocity (1..127)"}
			if n.duration < 0 ||
			   n.duration > pattern.length - n.tick {return "note duration outside pattern"}
			if n.sample not_in sample_ids {return "note refers to missing sample"}
			if n.articulation != "" &&
			   !valid_id(n.articulation) {return "invalid note articulation ID"}
		}
	}
	if len(p.audio_clips) > len(p.clips) {return "too many audio clips"}
	sources := make(map[string]^Audio_Clip, min(len(p.samples), len(p.audio_clips)))
	defer delete(sources)
	for &a, i in p.audio_clips {
		if i > 0 && p.audio_clips[i - 1].id >= a.id {return "unsorted or duplicate audio clip"}
		if !sample_ids[a.sample] {return "audio clips require a WAV"}
		if prev, ok := sources[a.sample]; ok && (prev.rate != a.rate || prev.frames != a.frames) {
			return "inconsistent recording metadata"
		}
		sources[a.sample] = &a
	}
	edits := 0
	for c in p.clips {
		i := index(p.patterns, c.pattern)
		if i < 0 || index(p.tracks, c.track) < 0 {return "clip refers to missing track or pattern"}
		if a, ok := audio_clip(p, c.id); ok {
			if !valid_audio_clip(a, c, p.patterns[i], clock(p)) {
				return "audio clip requires the original recording and valid frame bounds"
			}
			edits += 1
		} else if c.tick < 0 ||
		   c.tick > MAX_TICK - p.patterns[i].length {return "clip outside timeline"}
	}
	if edits != len(p.audio_clips) {return "unknown audio clip"}
	if err := validate_blends(p); err != "" {return err}
	if len(p.routes) > 0 {
		if _, err := compile_routing(p.tracks, p.routes, p.automation); err != "" {return err}
	} else if len(p.automation) > 0 {
		if err := validate_automation(p); err != "" {return err}
	}
	if len(p.plugin_presets) > 0 {
		if err := validate_presets(p.tracks, p.plugin_presets); err != "" {return err}
	}
	if len(p.freezes) > 0 {
		if err := validate_freezes(p); err != "" {return err}
	}
	if len(p.prints) > 0 {
		if err := validate_prints(p); err != "" {return err}
	}
	if len(p.effects) > 0 {
		if err := validate_effects(p.tracks, p.samples, p.effects); err != "" {return err}
	}
	if len(p.track_delays) > 0 {
		if err := validate_track_delays(p.tracks, p.track_delays); err != "" {return err}
	}
	if len(p.articulations) > 0 {
		if err := validate_articulations(p.tracks, p.articulations); err != "" {return err}
	}
	if len(p.cc_fanout) > 0 {
		if err := validate_cc_fanout(p.tracks, p.cc_fanout); err != "" {return err}
	}
	if len(p.plugin_slots) > 0 {
		if err := validate_plugin_slots(p); err != "" {return err}
	}
	if len(p.macros) > 0 {
		if err := validate_macros(p); err != "" {return err}
	}
	if len(p.track_colors) > 0 {
		if err := validate_track_colors(p.tracks, p.track_colors); err != "" {return err}
	}
	if len(p.track_groups) > 0 {
		if err := validate_track_groups(p.tracks, p.track_groups); err != "" {return err}
	}
	if len(p.note_details) > 0 {
		if err := validate_note_details(p); err != "" {return err}
	}
	return ""
}
