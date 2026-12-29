package main

import "../../src/model"
import "core:slice"

TAKE_HITS :: 256
TAKE_WHEEL_GAP :: "Wheel data incomplete · Keep again for notes only"

// One UI-owned log shared across all channels, independent of the audio
// callback. A copied take contains no pointers into the live recording.
Take_Wheel :: struct {
	hits:              [TAKE_HITS]struct {
		first, last: u64,
		initial:     i16,
		channel:     u8, // 1..16 for hardware Keys, 0 otherwise
		gap:         bool,
	},
	events:            [model.MAX_EXPRESSION_EVENTS]Take_Bend,
	next:              u64,
	latest, evicted:   [16]u64, // one past the last change on each channel
	warned, warned_at: u64,
	warned_bars:       int,
}
Take_Bend :: struct {
	ns:      u64,
	tick:    i32,
	value:   i16,
	channel: u8,
}

@(private)
remember_wheel :: proc(
	t: ^Take,
	channel: u8,
	value: i16,
	tick, tempo: int,
	playing: bool,
	ns: u64,
) {
	w := t.wheel
	if t.count == 0 || w == nil {return}
	dst := &w.events[w.next % len(w.events)]
	if w.next >= len(w.events) {w.evicted[dst.channel - 1] = w.next - len(w.events) + 1}
	at := tick if playing && t.running && t.tempo == tempo else -1
	dst^ = {ns, i32(at), value, channel}
	w.next += 1
	w.warned = 0
	w.latest[channel - 1] = w.next
}

@(private)
take_wheel_gap :: proc(t: ^Take) {
	if t.wheel == nil {return}
	// The capture queue reserves note-off space and emits just one gap
	// record per overflow. Any currently held channel could be affected.
	for &entry in t.held {
		if !entry.active {continue}
		h := &t.notes[entry.index]
		if h.seq == entry.seq {t.wheel.hits[entry.index].gap = true}
	}
}

@(private)
Wheel_Point :: struct {
	group, tick: int,
	order:       u64,
	value:       i16,
}
@(private)
Wheel_Plan :: struct {
	groups:   [TAKE_HITS]int,
	channels: [18]int, // WAV, unbent instruments, up to 16 expressive lanes
	points:   []Wheel_Point,
}

@(private)
take_wheels :: proc(
	t: ^Take,
	p: ^model.Project,
	start, length: int,
	notes_only: bool,
) -> (
	plan: Wheel_Plan,
	why: string,
) {
	Source :: struct {
		id:      string,
		channel: u8,
	}
	w := t.wheel
	if w == nil || notes_only {
		why = take_channels(p, &plan, 0, true)
		return
	}
	sources := make(map[Source]int, context.temp_allocator)
	points := make(
		[dynamic]Wheel_Point,
		0,
		min(int(w.next), len(w.events)) + t.count,
		context.temp_allocator,
	)
	through: [TAKE_HITS + 1]u64
	requested: [TAKE_HITS + 1]int
	for i in 0 ..< t.count {
		index := (t.head - t.count + len(t.notes) + i) % len(t.notes)
		h, bend := &t.notes[index], &w.hits[index]
		if h.tick < start || bend.channel == 0 {continue}
		if bend.gap ||
		   bend.last > 0 && w.evicted[bend.channel - 1] > bend.first {return {}, TAKE_WHEEL_GAP}
		source := Source{string(h.sample[:h.size]), bend.channel}
		g := sources[source]
		if g == 0 {
			g = len(sources) + 1
			sources[source] = g
			requested[g] = int(bend.channel)
		}
		plan.groups[i] = g
		// The attack snapshots the actual pitch, including any wheel move
		// during silence or before the selected retrospective window.
		append(
			&points,
			Wheel_Point{g, h.tick - start, bend.first * (TAKE_HITS + 1) + u64(i), bend.initial},
		)
		// Gates for the same sound on the same input channel share moves.
		// Never replay a chord's wheel sweep once per note.
		first := max(through[g], bend.first, w.next - min(w.next, len(w.events)))
		for j in first ..< bend.last {
			b := &w.events[j % len(w.events)]
			if b.channel != bend.channel {continue}
			at := int(b.tick)
			if !t.running {at = elapsed_ticks(t.started, b.ns, t.tempo)} else if at < h.tick {at = h.tick + elapsed_ticks(h.started_ns, b.ns, t.tempo)}
			if at < h.tick + h.duration && at < start + length {
				append(
					&points,
					Wheel_Point{g, at - start, j * (TAKE_HITS + 1) + TAKE_HITS, b.value},
				)
				// An event quantized to one voice's release tick may
				// still sound under a longer voice in the chord.
				through[g] = j + 1
			}
		}
	}
	slice.sort_by(points[:], proc(a, b: Wheel_Point) -> bool {
		if a.group != b.group {return a.group < b.group}
		if a.tick != b.tick {return a.tick < b.tick}
		return a.order < b.order
	})
	// A tick can have one audible value. Keep the last one, then discard
	// repeated values and fold entirely neutral parts into the normal lane.
	mapped: [TAKE_HITS + 1]int
	last: [TAKE_HITS + 1]i16
	n, count := 0, 0
	for point, i in points {
		g := point.group
		if i + 1 < len(points) &&
		   points[i + 1].group == g &&
		   points[i + 1].tick == point.tick {continue}
		if point.value == last[g] {continue}
		last[g] = point.value
		if mapped[g] == 0 {
			if count == 16 {return {}, "Too many expressive sounds · Keep a shorter take"}
			count += 1
			mapped[g] = count + 1
			plan.channels[count + 1] = requested[g]
		}
		points[n] = point
		points[n].group = mapped[g]
		n += 1
	}
	plan.points = points[:n]
	plain := false
	for i in 0 ..< t.count {
		h := &t.notes[(t.head - t.count + len(t.notes) + i) % len(t.notes)]
		if h.tick < start {continue}
		plan.groups[i] = mapped[plan.groups[i]]
		if plan.groups[i] == 0 {plain = true}
	}
	if n > 0 {
		free := model.MAX_EXPRESSION_EVENTS
		for pat in p.patterns {free -= len(pat.expression)}
		if n >
		   free {return {}, "Too many wheel movements · Free project expression space or keep fewer bars"}
	}
	why = take_channels(p, &plan, count, plain)
	return
}

// The MIDI file has one shared controller state per output channel. Protect
// existing parts, including muted placements. Reserve requested channels
// before assigning alternatives, so a fallback cannot steal a later request.
@(private)
take_channels :: proc(p: ^model.Project, plan: ^Wheel_Plan, count: int, plain: bool) -> string {
	if count == 0 {
		expressive := false
		for pat in p.patterns {if len(pat.expression) > 0 {expressive = true; break}}
		if !expressive {return ""}
	}
	used, expression: Channel_Set
	for c in p.clips {
		if _, audio := model.audio_clip(p, c.id); audio {continue}
		pat := &p.patterns[model.index(p.patterns, c.pattern)]
		if len(pat.notes) == 0 {continue}
		n := model.export_channel(p.tracks[model.index(p.tracks, c.track)])
		used += {n}
		if len(pat.expression) > 0 {expression += {n}}
	}
	for &n in plan.channels[2:2 + count] {
		if n in used {n = 0; continue}
		used += {n}
		expression += {n}
	}
	find := proc(taken: Channel_Set) -> int {
		for n in 1 ..= 16 {if n != 10 && n not_in taken {return n}}
		return 10 if 10 not_in taken else 0
	}
	for &n in plan.channels[2:2 + count] {
		if n != 0 {continue}
		n = find(used)
		if n == 0 {return "No free MIDI channel for wheel · Free a channel and retry"}
		used += {n}
		expression += {n}
	}
	if plain && 1 in expression {
		n := find(expression)
		if n == 0 {return "No free MIDI channel for unbent notes"}
		plan.channels[0], plan.channels[1] = n, n
	}
	return ""
}
