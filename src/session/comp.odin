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
		d.clips[take.row].muted = c.id != op.id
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
