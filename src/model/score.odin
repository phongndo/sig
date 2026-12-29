package model

// Portable musical data for one externally rendered instrument part.
// Ticks stay relative to the pattern. The clip origin permits rounding
// absolute endpoints on the same frame grid as the project renderer.
Score_Note :: struct {
	tick, duration, key, velocity: int,
}

Clip_Score :: struct {
	version, revision:               int,
	clip, sample:                    string,
	whole_pattern:                   bool,
	tempo_milli, start_tick, length: int,
	notes:                           []Score_Note,
	meter:                           Meter,
	tempo_points:                    []Tempo_Point `json:",omitempty"`,
	meter_points:                    []Meter_Point `json:",omitempty"`,
}

MAX_SCORE_NOTES :: MAX_NOTES
MAX_SCORE_BYTES :: 4 << 20

validate_score :: proc(s: ^Clip_Score) -> string {
	if (s.version < 1 || s.version > 4) ||
	   s.revision < 0 ||
	   !valid_id(s.clip) ||
	   s.whole_pattern != (s.sample == "") ||
	   !s.whole_pattern && !valid_id(s.sample) {
		return "invalid score version, source or revision"
	}
	// Version 1 omitted the signature and always used common time.
	if (s.version == 1 && s.meter != {}) || (s.version >= 2 && !valid_meter(s.meter)) {
		return "invalid score time signature"
	}
	// Version 4 always carries meter changes. Its tempo may be constant.
	if (s.version == 4) != (len(s.meter_points) > 0) ||
	   (s.version == 4 && !valid_meters({s.meter, s.meter_points})) {
		return "invalid score meter map"
	}
	if (s.version < 3 && len(s.tempo_points) > 0) ||
	   (s.version == 3 && len(s.tempo_points) == 0) ||
	   (len(s.tempo_points) > 0 && !valid_clock({s.tempo_milli, s.tempo_points})) {
		return "invalid score tempo map"
	}
	if s.tempo_milli < 20_000 ||
	   s.tempo_milli > 400_000 ||
	   s.length < 1 ||
	   s.length > MAX_TICK ||
	   s.start_tick < 0 ||
	   s.start_tick > MAX_TICK - s.length {
		return "invalid score tempo or span"
	}
	if len(s.notes) < 1 ||
	   len(s.notes) > MAX_SCORE_NOTES {return "expected 1 to 32768 notes in the selected part"}
	for n in s.notes {
		if n.tick < 0 ||
		   n.tick >= s.length ||
		   n.duration < 1 ||
		   n.duration > s.length - n.tick ||
		   n.key < 0 ||
		   n.key > 127 ||
		   n.velocity < 1 ||
		   n.velocity > 127 {return "invalid score note"}
	}
	return ""
}

clip_score :: proc(
	p: ^Project,
	revision: int,
	clip, sample: string,
	whole_pattern: bool,
) -> (
	Clip_Score,
	string,
) {
	if whole_pattern != (sample == "") {return {}, "specify one sample lane or the whole pattern"}
	ci := index(p.clips, clip)
	if ci < 0 {return {}, "unknown clip"}
	if _, ok := audio_clip(p, clip); ok {return {}, "audio clips have no instrument score"}
	c := p.clips[ci]
	pi := index(p.patterns, c.pattern)
	if pi < 0 {return {}, "unknown pattern"}
	pattern := p.patterns[pi]
	s := Clip_Score {
		version       = 2,
		meter         = resolved_meter(p.meter),
		revision      = revision,
		clip          = clip,
		sample        = sample,
		whole_pattern = whole_pattern,
		tempo_milli   = p.tempo_milli,
		start_tick    = c.tick,
		length        = pattern.length,
	}
	if len(p.tempo_points) > 0 {
		if !valid_clock(clock(p)) {return {}, "invalid score tempo map"}
		s.version = 3
		s.tempo_points = make([]Tempo_Point, len(p.tempo_points))
		copy(s.tempo_points, p.tempo_points)
	}
	if len(p.meter_points) > 0 {
		if !valid_meters(meter_map(p)) {return {}, "invalid score meter map"}
		s.version = 4
		s.meter_points = make([]Meter_Point, len(p.meter_points))
		copy(s.meter_points, p.meter_points)
	}
	notes := make([]Score_Note, min(len(pattern.notes), MAX_SCORE_NOTES))
	count := 0
	for n in pattern.notes {
		if !whole_pattern && n.sample != sample {continue}
		if count >= MAX_SCORE_NOTES {return {}, "selected part exceeds 32768 notes"}
		duration := n.duration
		if duration == 0 {duration = min(PPQ / 4, pattern.length - n.tick)}
		notes[count] = {n.tick, duration, n.key, n.velocity}
		count += 1
	}
	s.notes = notes[:count]
	return s, validate_score(&s)
}
