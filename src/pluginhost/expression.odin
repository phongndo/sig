package pluginhost

import "../model"
import vst "../vst3host"
import "core:slice"

// All sorting, pedal expansion and storage belong to the worker's plan
// arena. Playback only consumes the resulting ordered, bounded packets.
@(private)
Controller_Point :: struct {
	frame, order, index: int,
	msg:                 u32, // zero ends a placement, including pending pedal releases
}

@(private)
expression_message :: proc(kind: string, value, channel: int) -> u32 {
	ch, v := u32(channel), u32(value)
	switch kind {
	case "mod":
		return 0x1b0 | ch | v << 16
	case "pressure":
		return 0xd0 | ch | v << 8
	case "bend":
		return 0xe0 | ch | (v & 127) << 8 | (v >> 7) << 16
	case "sustain":
		return 0x40b0 | ch | v << 16
	}
	unreachable()
}

@(private)
observe_controller :: proc(resets: ^[3]u32, msg: u32) {
	i := 0
	switch msg & 0xf0 {
	case 0xd0:
		i = 1
	case 0xe0:
		i = 2
	}
	kinds := [3]string{"mod", "pressure", "bend"}
	kind := kinds[i]
	neutral := expression_message(kind, model.expression_neutral(kind), int(msg & 15))
	resets[i] = 0 if msg == neutral else neutral
}

@(private)
controller_points :: proc(
	p: ^model.Project,
	track: string,
	rate: int,
	lane: [][]model.Note,
	channel: int,
	count: int,
) -> (
	[]Controller_Point,
	string,
) {
	Placement :: struct {
		start, end: int,
		pattern:    ^model.Pattern,
	}
	placements := make([]Placement, len(p.clips))
	n := 0
	for c in p.clips {
		if c.muted || c.track != track {continue}
		i := model.index(p.patterns, c.pattern)
		if len(lane[i]) == 0 {continue}
		pat := &p.patterns[i]
		placements[n] = {c.tick, c.tick + pat.length, pat}
		n += 1
	}
	placements = placements[:n]
	slice.sort_by(placements, proc(a, b: Placement) -> bool {return a.start < b.start})
	points := make([]Controller_Point, count + n)
	last, expressive, used := 0, 0, 0
	for clip in placements {
		pat := clip.pattern
		if clip.start < expressive || len(pat.expression) != 0 && clip.start < last {
			return nil, "Separate overlapping clips with MIDI expression"
		}
		last = max(last, clip.end)
		if len(pat.expression) == 0 {continue}
		expressive = clip.end
		base := used
		for e in pat.expression {
			if !model.valid_expression(e) ||
			   e.tick > pat.length {return nil, "Invalid MIDI expression"}
			points[used] = {
				model.frame(clip.start + e.tick, model.clock(p), rate),
				model.expression_order(e.phase),
				used,
				expression_message(e.kind, e.value, channel),
			}
			used += 1
		}
		run := points[base:used]
		slice.sort_by(run, proc(a, b: Controller_Point) -> bool {
			if a.frame != b.frame {return a.frame < b.frame}
			if a.order != b.order {return a.order < b.order}
			return a.index < b.index
		})
		// Sort each placement before merging with releases (1) and attacks (3).
		// At a boundary any releases belong to the old clip, any attacks to the
		// next. Finish the old gestures, reset and only then start the next.
		start := model.frame(clip.start, model.clock(p), rate)
		end := model.frame(clip.end, model.clock(p), rate)
		for &e in run {
			if e.frame == start && e.order == 0 || e.frame == end && e.order == 4 {e.order = 2}
		}
		points[used] = {end, 2, used, 0}
		used += 1
	}
	return points[:used], ""
}

@(private)
expressive_score :: proc(sorted: []Event, gestures: []Controller_Point) -> []Event {
	notes, points := sorted, gestures
	channel := notes[0].channel
	// One off per original gate, at most three neutral values per boundary.
	out := make(
		[dynamic]Event,
		0,
		len(notes) + len(points) + 2 * min(len(points), model.MAX_CLIPS),
	)
	resets: [3]u32
	held: [128][dynamic]Event
	pedal := false
	for len(notes) > 0 || len(points) > 0 {
		if len(notes) > 0 {
			note := notes[0]
			order := 1 if note.velocity == 0 else 3
			if len(points) == 0 ||
			   note.offset < points[0].frame ||
			   note.offset == points[0].frame && order < points[0].order {
				notes = notes[1:]
				if note.velocity == 0 && pedal {
					append(&held[note.key], note)
					continue
				}
				// A retrigger ends any pedal-held copy before sounding again.
				if note.velocity != 0 {lift(&held[note.key], note.offset, &out)}
				append(&out, note)
				continue
			}
		}
		e := points[0]
		points = points[1:]
		if e.msg == 0 || e.msg & 0xfff0 == 0x40b0 {
			down := e.msg >> 16 >= 64
			if pedal && !down {
				for &gates in held {lift(&gates, e.frame, &out)}
			}
			pedal = down
			if e.msg == 0 {
				for msg in resets {
					if msg == 0 {continue}
					append(&out, Event{offset = e.frame, channel = channel, midi = msg})
				}
				resets = {}
			}
		} else {
			observe_controller(&resets, e.msg)
			append(&out, Event{offset = e.frame, channel = channel, midi = e.msg})
		}
	}
	return out[:]
}

@(private)
lift :: proc(gates: ^[dynamic]Event, frame: int, out: ^[dynamic]Event) {
	for off in gates^ {
		event := off
		event.offset = frame
		append(out, event)
	}
	clear(gates)
}

// VST3 bindings are available only after prepare_live. Refuse an incomplete
// performance before running the first block, even for late gestures.
@(private)
check_expression :: proc(q: ^Rehearsal, inst: ^Instance) -> string {
	for e in q.events {
		if e.midi == 0 {continue}
		if p := inst.clap_instance; p != nil && !p.ports.supports_midi {
			return "CLAP instrument needs MIDI input for expression"
		}
		if p := inst.vst_instance; p != nil && !vst.supports_midi(p, e.midi) {
			switch e.midi & 0xf0 {
			case 0xb0:
				return "VST3 has no modulation mapping on this channel"
			case 0xd0:
				return "VST3 has no pressure mapping on this channel"
			case 0xe0:
				return "VST3 has no pitch bend mapping on this channel"
			}
		}
	}
	return ""
}
