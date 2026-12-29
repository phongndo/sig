package session

import "../model"
import "core:fmt"

MAX_REPEAT_COPIES :: 64

Arrangement_Repeat :: struct {
	start_tick, end_tick, copies: int,
}

@(private)
numbered_id :: proc(id, prefix: string) -> (int, bool) {
	if len(id) <= len(prefix) || id[:len(prefix)] != prefix {return 0, false}
	digits := id[len(prefix):]
	if digits[0] < '1' || digits[0] > '9' {return 0, false}
	n := 0
	for i in 0 ..< len(digits) {
		c := digits[i]
		if c < '0' || c > '9' {return 0, false}
		d := int(c - '0')
		if n > (max(int) - d) / 10 {return 0, false}
		n = n * 10 + d
	}
	return n, true
}

// Duplicate all clips strictly inside [start_tick, end_tick) across all tracks
// into 1..64 contiguous linked copies starting at end_tick. Validates before
// mutating the draft so failed repeats leave state untouched.
repeat_section :: proc(d: ^Draft, op: Arrangement_Repeat) -> string {
	if d == nil {return "invalid draft"}
	if op.start_tick < 0 || op.end_tick <= op.start_tick || op.end_tick > model.MAX_TICK {
		return "invalid section range"
	}
	if op.copies < 1 || op.copies > MAX_REPEAT_COPIES {
		return "expected 1..64 section copies"
	}
	span := op.end_tick - op.start_tick
	if op.copies > (model.MAX_TICK - op.end_tick) / span {
		return "repeated section exceeds timeline"
	}
	if len(d.clips) > model.MAX_CLIPS {
		return "arrangement exceeds 2048 clips"
	}
	target_end := op.end_tick + op.copies * span

	// Scratch is bounded independently of the number of repeats in a batch.
	// Only numbers through MAX_CLIPS can ever be needed for generated IDs.
	if len(d.tracks) > model.MAX_ITEMS ||
	   len(d.patterns) > model.MAX_ITEMS {return "project entity limit exceeded"}
	occupied, involved: [model.MAX_ITEMS]bool
	used: [model.MAX_CLIPS + 1]bool
	sources: [model.MAX_CLIPS]int
	count := 0
	for c, i in d.clips {
		tr := model.index(d.tracks[:], c.track)
		if tr < 0 {return "clip refers to missing track"}
		pi := model.index(d.patterns[:], c.pattern)
		if pi < 0 {return "clip refers to missing pattern"}
		length := draft_length(d, c, d.patterns[pi].length)
		if length < 1 ||
		   length > model.MAX_TICK ||
		   c.tick < 0 ||
		   c.tick > model.MAX_TICK - length {return "clip outside timeline"}
		clip_end := c.tick + length
		if n, ok := numbered_id(c.id, "section-"); ok && n <= model.MAX_CLIPS {used[n] = true}
		if clip_end > op.start_tick && c.tick < op.end_tick {
			if c.tick < op.start_tick ||
			   clip_end > op.end_tick {return "clip crosses section boundary"}
			involved[tr] = true
			sources[count] = i
			count += 1
		}
		if c.tick < target_end && clip_end > op.end_tick {occupied[tr] = true}
	}
	if count == 0 {return "section contains no clips"}
	if count >
	   (model.MAX_CLIPS - len(d.clips)) / op.copies {return "arrangement exceeds 2048 clips"}
	for busy, i in occupied {if busy && involved[i] {return "repeated section overlaps existing clip"}}

	// Repeating a blended phrase must never turn it into two full-volume
	// overlapping clips. Keep both source IDs together under the new pair.
	original := len(d.blends)
	remap: map[string]string
	if original > 0 {remap = make(map[string]string, count)}
	reserve(&d.clips, len(d.clips) + count * op.copies)
	next_id := 1
	for copy_num in 1 ..= op.copies {
		for index in sources[:count] {
			for used[next_id] {next_id += 1}
			dup := d.clips[index]
			dup.id = fmt.aprintf("section-%d", next_id)
			dup.tick += copy_num * span
			next_id += 1
			// Translate the common source anchor, so a section containing
			// adjacent fragments keeps its original sample boundaries.
			if a, ok := d.audio[d.clips[index].id]; ok {
				a.id = dup.id
				a.origin_tick += copy_num * span
				dup.tick = model.tick_at_source(a, d.tempo, a.start_frame)
				d.audio[a.id] = a
			}
			if original > 0 {remap[d.clips[index].id] = dup.id}
			append(&d.clips, dup)
		}
		for i in 0 ..< original {
			b := d.blends[i]
			from, to := remap[b.from], remap[b.to]
			if from == "" && to == "" {continue}
			if from == "" || to == "" {return "section crosses a take blend"}
			b.from, b.to = from, to
			b.start_tick += copy_num * span
			b.end_tick += copy_num * span
			append(&d.blends, b)
		}
	}
	return ""
}
