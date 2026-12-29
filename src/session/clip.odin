package session

import "../model"
import "core:fmt"
import "core:strings"

// Linear edits are single transactions on the existing pattern/clip model.
// Optional pattern IDs let a batch refer to new notes by a predictable name.
Clip_Create :: struct {
	id, track:     string,
	tick, length:  int,
	pattern, name: Maybe(string),
}
Clip_Duplicate :: struct {
	id, source:     string,
	track, pattern: Maybe(string),
	tick, offset:   Maybe(int),
	linked:         Maybe(bool),
}
Clip_Resize :: struct {
	id:      string,
	length:  int,
	pattern: Maybe(string),
}

@(private)
new_pattern :: proc(
	d: ^Draft,
	id, name: string,
	length: int,
	notes: []model.Note = nil,
) -> string {
	if id in d.lanes {return "duplicate pattern"}
	if length < 1 || length > model.MAX_TICK {return "invalid pattern length"}
	if !add_lane(d, id, notes) {return "note budget exceeded"}
	append(&d.patterns, model.Pattern{id = id, name = name, length = length})
	return ""
}

// IDs occupy separate namespaces. Prefer the clip ID and never replace an
// explicit choice. Probe at most one more candidate than the pattern limit.
@(private = "file")
fresh_pattern :: proc(d: ^Draft, clip: string, requested: Maybe(string)) -> (string, string) {
	if !model.valid_id(clip) {return "", "invalid clip ID"}
	if len(d.patterns) >= model.MAX_ITEMS {return "", "too many patterns"}
	if id, ok := requested.?; ok {
		if !model.valid_id(id) {return "", "invalid pattern ID"}
		if id in d.lanes {return "", "duplicate pattern"}
		return id, ""
	}
	if clip not_in d.lanes {return clip, ""}
	buf: [64]byte
	for i in 1 ..= len(d.patterns) + 1 {
		id := fmt.bprintf(buf[:], "%s-%d", clip[:min(60, len(clip))], i)
		if id not_in d.lanes {return strings.clone(id), ""}
	}
	return "", "could not assign a pattern ID"
}

@(private)
create_clip :: proc(d: ^Draft, c: Clip_Create) -> string {
	id, err := fresh_pattern(d, c.id, c.pattern)
	if err != "" {return err}
	name, ok := c.name.?
	if !ok {name = c.id}
	if why := new_pattern(d, id, name, c.length); why != "" {return why}
	return edit(d, Clip_Insert{id = c.id, track = c.track, pattern = id, tick = c.tick})
}

@(private)
duplicate_clip :: proc(d: ^Draft, c: Clip_Duplicate) -> string {
	i := model.index(d.clips[:], c.source)
	if i < 0 {return "unknown source clip"}
	src := d.clips[i]
	pi := model.index(d.patterns[:], src.pattern)
	if pi < 0 {return "unknown source pattern"}
	pat := d.patterns[pi]
	tick, absolute := c.tick.?
	offset, relative := c.offset.?
	if absolute && relative {return "specify tick or offset, not both"}
	a, audio := d.audio[src.id]
	adjacent := audio && !absolute && !relative
	if adjacent {
		// Keep the same clock as the original. Subtracting one window
		// makes this start and its predecessor's end the same source
		// boundary at every output rate, even for one-frame repeats.
		a.id = c.id
		a.origin_frame -= a.end_frame - a.start_frame
		if a.origin_frame < -model.MAX_AUDIO_PREROLL {
			return "recording repeat exceeds anchor range"
		}
		tick = model.tick_at_source(a, d.tempo, a.start_frame)
	} else if !absolute {
		if !relative {offset = pat.length}
		// A preceding move in the same batch may itself still be invalid.
		if src.tick < 0 ||
		   src.tick > model.MAX_TICK ||
		   offset < -src.tick ||
		   offset > model.MAX_TICK - src.tick {return "clip offset outside timeline"}
		tick = src.tick + offset
	}
	track, override := c.track.?
	if !override {track = src.track}
	pattern := src.pattern
	if linked, _ := c.linked.?; linked {
		if c.pattern != nil {return "a linked duplicate uses the source pattern"}
	} else {
		id, err := fresh_pattern(d, c.id, c.pattern)
		if err != "" {return err}
		if why := edit(d, Pattern_Clone{id, pat.name, pat.id}); why != "" {return why}
		pattern = id
	}
	if why := edit(d, Clip_Insert{c.id, track, pattern, tick, src.muted}); why != "" {return why}
	if adjacent {
		d.audio[c.id] = a
	} else {
		copy_recording(d, src, d.clips[len(d.clips) - 1])
	}
	return ""
}

@(private)
resize_clip :: proc(d: ^Draft, c: Clip_Resize) -> string {
	i := model.index(d.clips[:], c.id)
	if i < 0 {return "unknown clip"}
	original := d.clips[i].pattern
	pi := model.index(d.patterns[:], original)
	if pi < 0 {return "unknown source pattern"}
	pat := d.patterns[pi]
	if pat.length != c.length {
		for clip, j in d.clips {
			if j == i || clip.pattern != original {continue}
			id, err := fresh_pattern(d, c.id, c.pattern)
			if err != "" {return err}
			if why := edit(d, Pattern_Clone{id, pat.name, original}); why != "" {return why}
			d.clips[i].pattern = id
			return edit(d, Pattern_Resize{id, c.length})
		}
	}
	if c.pattern != nil {return "a fresh pattern ID requires resizing a shared clip"}
	// Note starts and durations are validated against the final pattern at
	// commit so a batch can reposition affected notes in the same transaction.
	return edit(d, Pattern_Resize{original, c.length})
}
