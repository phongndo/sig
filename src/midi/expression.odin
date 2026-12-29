package midi

import "../model"
import "core:mem"
import "core:slice"

// Preserve MIDI wire values. A bend is an unsigned 14-bit number; the
// signed offset below is only for zero-initialized controller state.
@(private)
EXPRESSION_KINDS := [4]string{"sustain", "mod", "bend", "pressure"}

@(private)
Imp_Expression :: struct {
	events:              [dynamic]model.Expression_Event,
	values:              [4]int,
	tick:                int,
	phase, last_written: int,
}

// Called after PPQ conversion. Refuse to move a pedal across key releases
// when rounding or original wire order interleaves a single tie group.
@(private)
imp_expression :: proc(
	s: ^Imp_Expression,
	count: ^int,
	tick: int,
	msg, a, b: u8,
	temp: mem.Allocator,
	order := 0,
) -> string {
	if s.tick != tick {
		s.tick, s.phase, s.last_written = tick, 0, 0
	}
	if order != 0 {
		if s.last_written > order {
			return "expression interleaved within simultaneous note attacks or releases"
		}
		s.phase = max(s.phase, order + 1)
	}
	index, value := -1, int(b)
	switch msg {
	case 0xD0:
		index, value = 3, int(a)
	case 0xE0:
		index, value = 2, int(a) | (int(b) << 7)
	case 0xB0:
		switch a {
		case 1:
			index = 1
		case 64:
			index = 0
		case 120:
			// All Sound Off cuts held and pedaled notes but leaves the
			// controller state intact. Lift and restore after the old offs,
			// before any new strike, preserving the exact CC64 value.
			pedal := s.values[0]
			if pedal < 64 {return ""}
			// A gate rounded up to one tick would release only after the
			// restore, sustaining the very note CC120 just silenced.
			if s.phase == 4 {
				return "All Sound Off follows an attack on the same tick with sustain down"
			}
			if why := imp_controller(s, count, 0, 0, temp); why != "" {return why}
			return imp_controller(s, count, 0, pedal, temp)
		case 121:
			for offset, i in s.values {
				if offset == 0 {continue}
				if why := imp_controller(
					s,
					count,
					i,
					model.expression_neutral(EXPRESSION_KINDS[i]),
					temp,
				); why != "" {return why}
			}
		}
	}
	if index < 0 {return ""}
	return imp_controller(s, count, index, value, temp)
}

@(private)
imp_controller :: proc(
	s: ^Imp_Expression,
	count: ^int,
	index, value: int,
	temp: mem.Allocator,
) -> string {
	if count^ >= model.MAX_EXPRESSION_EVENTS {return "MIDI file exceeds 16384 expression events"}
	count^ += 1
	if len(s.events) == 0 {s.events = make([dynamic]model.Expression_Event, 0, 8, temp)}
	kind := EXPRESSION_KINDS[index]
	s.values[index] = value - model.expression_neutral(kind)
	s.last_written = s.phase
	phases := [3]string{"before", "attack", "after"}
	append(&s.events, model.Expression_Event{"", kind, phases[s.phase / 2], s.tick, value})
	return ""
}

// Each channel with expression must belong to exactly one musical SMF
// track. SMF cannot order simultaneous events across two MTrk chunks.
@(private)
Controller :: struct {
	tick, index, phase: int,
	kind:               string,
	value:              int,
}

@(private)
Controller_Streams :: [16][dynamic]Controller

@(private)
expression_streams :: proc(
	p: ^model.Project,
	clips: []model.Clip,
	tracks, patterns: map[string]int,
	spans: []Lane_Span,
	budget: int,
	temp: mem.Allocator,
) -> (
	streams: Controller_Streams,
	why: string,
) {
	active: [16]bool
	have := false
	for clip in clips {
		pat := p.patterns[patterns[clip.pattern]]
		if len(pat.expression) == 0 {continue}
		if len(pat.notes) == 0 {return {}, "expression requires a note in each placed pattern"}
		active[model.export_channel(p.tracks[tracks[clip.track]]) - 1] = true
		have = true
	}
	if !have {return}
	owned: [16]bool
	for span in spans {
		ch := model.export_channel(p.tracks[int(span.lane) / len(p.samples)]) - 1
		if active[ch] && owned[ch] {
			return {}, "expression needs a unique MIDI channel per track and sound"
		}
		owned[ch] = true
	}

	// The input order is stable arrangement order, not necessarily time.
	ordered := slice.clone(clips, temp)
	slice.sort_by(ordered, proc(a, b: model.Clip) -> bool {return a.tick < b.tick})
	last_end, last_expression: [16]int
	remaining := budget
	for clip in ordered {
		ch := model.export_channel(p.tracks[tracks[clip.track]]) - 1
		if !active[ch] {continue}
		pat := p.patterns[patterns[clip.pattern]]
		if len(pat.notes) == 0 {continue}
		if clip.tick < last_expression[ch] || len(pat.expression) > 0 && clip.tick < last_end[ch] {
			return {}, "MIDI expression clips must not overlap other clips on the same channel"
		}
		end := clip.tick + pat.length
		last_end[ch] = max(last_end[ch], end)
		if len(pat.expression) == 0 {continue}
		last_expression[ch] = end
		if len(pat.expression) > remaining {
			return {}, "too many expanded MIDI events including expression"
		}
		s := &streams[ch]
		if len(s^) == 0 {s^ = make([dynamic]Controller, 0, len(pat.expression), temp)}
		base := len(s^)
		for e, i in pat.expression {
			order := model.expression_order(e.phase)
			// At adjacent edges, finish the old placement before the next
			// clip's initial expression and attacks, even if clips were
			// created in reverse order. Releases at that tick belong to
			// the old clip. Attacks always belong to the next.
			append(s, Controller{clip.tick + e.tick, i, order, e.kind, e.value})
		}
		run := s^[base:]
		slice.sort_by(run, proc(a, b: Controller) -> bool {
			if a.tick != b.tick {return a.tick < b.tick}
			if a.phase != b.phase {return a.phase < b.phase}
			return a.index < b.index
		})
		remaining -= len(run)
		// Clear only non-neutral state, including after manual event edits.
		state := [4]int{0, 0, 8192, 0}
		for &e in run {
			// Clamp only after sorting so original phases still break ties.
			if e.tick == clip.tick && e.phase == 0 || e.tick == end && e.phase == 4 {e.phase = 2}
			for kind, j in EXPRESSION_KINDS {
				if e.kind == kind {state[j] = e.value; break}
			}
		}
		for kind, j in EXPRESSION_KINDS {
			neutral := model.expression_neutral(kind)
			if state[j] == neutral {continue}
			if remaining == 0 {
				return {}, "too many expanded MIDI events including expression resets"
			}
			remaining -= 1
			append(s, Controller{end, 0, 2, kind, neutral})
		}
	}
	return
}

// Merge two sorted streams without expanding controller events for
// individual notes. A channel pressure message has just one data byte.
@(private)
write_events :: proc(
	buf: ^[dynamic]byte,
	notes: []MIDI_Event,
	controllers: []Controller,
	ch: u8,
) -> bool {
	prev, i, j := 0, 0, 0
	for i < len(notes) || j < len(controllers) {
		controller := j < len(controllers)
		if controller && i < len(notes) {
			e, n := controllers[j], notes[i]
			order := 1 if n.kind == EVENT_NOTE_OFF else 3
			controller = e.tick < n.tick || (e.tick == n.tick && e.phase < order)
		}
		if controller {
			e := controllers[j]
			if !append_vlq(buf, e.tick - prev) {return false}
			switch e.kind {
			case "pressure":
				append(buf, 0xD0 | ch, byte(e.value))
			case "sustain":
				append(buf, 0xB0 | ch, 64, byte(e.value))
			case "mod":
				append(buf, 0xB0 | ch, 1, byte(e.value))
			case "bend":
				append(buf, 0xE0 | ch, byte(e.value & 127), byte(e.value >> 7))
			case:
				if cc, ok := model.parse_cc_kind(e.kind); ok {
					append(buf, 0xB0 | ch, byte(cc), byte(e.value))
				}
			}
			prev = e.tick
			j += 1
		} else {
			n := notes[i]
			if !append_vlq(buf, n.tick - prev) {return false}
			status: byte = 0x90 if n.kind == EVENT_NOTE_ON else 0x80
			append(buf, status | ch, n.key, n.velocity)
			prev = n.tick
			i += 1
		}
	}
	return true
}
