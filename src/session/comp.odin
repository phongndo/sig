package session

import "../model"
import "core:fmt"

MAX_TAKES :: 32

// All IDs address the chosen interval again after a cut. This lets a
// second choice between the same takes reuse the exact boundaries.
Clip_Comp :: struct {
	id:                   string,
	ids:                  []string,
	start_tick, end_tick: int,
	from_take:            Maybe(string),
	crossfade_ms:         Maybe(int),
}

@(private)
comp_clips :: proc(d: ^Draft, op: Clip_Comp) -> string {
	if len(op.ids) < 2 || len(op.ids) > MAX_TAKES {return "choose 2 to 32 recording takes"}
	if op.start_tick < 0 || op.end_tick <= op.start_tick || op.end_tick > model.MAX_TICK {
		return "expected a nonempty take range inside the timeline"
	}
	if len(d.clips) > model.MAX_CLIPS {return "arrangement exceeds 2048 clips"}
	// Validate all source windows before changing any bound or mute.
	Take :: struct {
		row, first, last: int,
	}
	takes: [MAX_TAKES]Take
	selected := false
	extra := 0
	for id, i in op.ids {
		row := model.index(d.clips[:], id)
		if row < 0 {return "unknown take clip"}
		if id not_in d.audio {return "takes require linear recordings"}
		c := d.clips[row]
		for prior in takes[:i] {
			if d.clips[prior.row].track == c.track {return "choose one take per track"}
		}
		a, err := recording(d, c)
		if err != "" {return err}
		first := model.source_at_tick(a, d.tempo, op.start_tick)
		last := model.source_at_tick(a, d.tempo, op.end_tick)
		if first < a.start_frame || last > a.end_frame || first >= last {
			return fmt.aprintf("take %s does not cover the entire range", c.id)
		}
		if first > a.start_frame {extra += 1}
		if last < a.end_frame {extra += 1}
		takes[i] = {row, first, last}
		selected = selected || id == op.id
	}
	if !selected {return "chosen take must be in ids"}
	if extra > model.MAX_CLIPS - len(d.clips) {return "arrangement exceeds 2048 clips"}

	if why := update_blend(d, op, takes[0].row, takes[1].row); why != "" {return why}

	// Mark existing generated names once. At most MAX_CLIPS can be
	// occupied after all cuts, independent of user-provided ID lengths.
	used: [model.MAX_CLIPS + 1]bool
	if extra > 0 {
		for c in d.clips {
			if n, ok := numbered_id(c.id, "take-"); ok && n <= model.MAX_CLIPS {used[n] = true}
		}
	}
	next := 1
	for take in takes[:len(op.ids)] {
		c := d.clips[take.row]
		middle := d.audio[c.id]
		outside: [2]model.Audio_Clip
		if take.first >
		   middle.start_frame {outside[0], middle = split_recording(middle, take.first)}
		if take.last < middle.end_frame {middle, outside[1] = split_recording(middle, take.last)}
		d.audio[c.id] = middle
		d.clips[take.row].tick = model.tick_at_source(middle, d.tempo, middle.start_frame)
		d.clips[take.row].muted = op.from_take == nil && c.id != op.id
		for part in outside {
			if part.id == "" {continue}
			for used[next] {next += 1}
			side, audio := c, part
			side.id = fmt.aprintf("take-%d", next)
			next += 1
			side.tick = model.tick_at_source(part, d.tempo, part.start_frame)
			audio.id = side.id
			append(&d.clips, side)
			d.audio[side.id] = audio
		}
	}
	return ""
}

// Only a deliberate choice across the same two center windows may
// replace a blend. A hard choice removes it. A failed command discards
// the whole draft, including this edit to the transition table.
@(private)
update_blend :: proc(d: ^Draft, op: Clip_Comp, first, second: int) -> string {
	from, source_set := op.from_take.?
	ms, fade_set := op.crossfade_ms.?
	if !source_set && !fade_set && len(d.blends) == 0 {return ""}
	if source_set != fade_set {return "set from_take and crossfade_ms together"}
	index := -1
	for b, i in d.blends {
		for id in op.ids {
			if b.from != id && b.to != id {continue}
			if len(op.ids) != 2 ||
			   (op.ids[0] != b.from && op.ids[1] != b.from) ||
			   (op.ids[0] != b.to && op.ids[1] != b.to) ||
			   b.start_tick != op.start_tick ||
			   b.end_tick != op.end_tick {
				return "choose a hard cut on the existing pair and range before recutting"
			}
			index = i
			break
		}
		if index >= 0 {break}
	}
	if !fade_set {
		if index >= 0 {ordered_remove(&d.blends, index)}
		return ""
	}
	if len(op.ids) != 2 || from == op.id || (from != op.ids[0] && from != op.ids[1]) {
		return "a crossfade needs two takes, from_take and a different winner"
	}
	b := model.Blend{from, op.id, op.start_tick, op.end_tick, ms}
	if !model.valid_blend_time(b, d.tempo) {
		return "choose a 1..100 ms crossfade and leave at least 2 ms beyond the two fades"
	}
	if index >= 0 {
		if d.blends[index].from != from {return "choose a hard cut before reversing the blend"}
		d.blends[index] = b
		return ""
	}
	old, winner := d.clips[first], d.clips[second]
	if old.id != from {old, winner = winner, old}
	if old.muted ||
	   !winner.muted {return "unmute from_take and mute the winning take before blending"}
	if len(d.blends) >= model.MAX_BLENDS {return "too many take blends"}
	append(&d.blends, b)
	return ""
}
