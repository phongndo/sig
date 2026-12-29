package audio

import "../model"
import "core:mem"
import "core:slice"

@(private)
keys_release :: proc(n: model.Note, length: int) -> int {
	if n.duration > 0 {return n.tick + n.duration}
	return min(n.tick + model.PPQ / 4, length)
}

@(private)
Pedal_Edge :: struct {
	tick, order, serial: int,
	down:                bool,
}

@(private)
Pedal_Attack :: struct {
	sound, key, tick: int,
}

@(private)
compare_attacks :: proc(a, b: Pedal_Attack) -> slice.Ordering {
	if a.sound != b.sound {return .Less if a.sound < b.sound else .Greater}
	if a.key != b.key {return .Less if a.key < b.key else .Greater}
	return .Less if a.tick < b.tick else .Greater if a.tick > b.tick else .Equal
}

// Resolve CC64 in pattern ticks once for all linked placements. The scratch
// copy keeps note order, so a held tail uses the same gate taper, voice
// assignment and absolute frame rounding as a hand-written long note.
@(private)
pedal_notes :: proc(
	notes: []model.Note,
	expression: []model.Expression_Event,
	length: int,
	samples: map[string]Sample_Slot,
	temp: mem.Allocator,
) -> (
	[]model.Note,
	string,
) {
	if length < 1 || length > model.MAX_TICK {return nil, "invalid pattern length"}
	pressed := false
	for e in expression {
		if !model.valid_expression(e) || e.tick > length {return nil, "invalid expression event"}
		if e.kind == "sustain" && e.value >= 64 {pressed = true}
	}
	if !pressed || len(notes) == 0 {return notes, ""}

	edges := make([dynamic]Pedal_Edge, 0, len(expression) + 1, temp)
	for e, i in expression {
		if e.kind != "sustain" {continue}
		append(&edges, Pedal_Edge{e.tick, model.expression_order(e.phase), i, e.value >= 64})
	}
	append(&edges, Pedal_Edge{length, 4, len(expression), false})
	slice.sort_by(edges[:], proc(a, b: Pedal_Edge) -> bool {
		if a.tick != b.tick {return a.tick < b.tick}
		if a.order != b.order {return a.order < b.order}
		return a.serial < b.serial
	})
	// Alternate down/up, ending with a forced lift at the pattern edge.
	// Then the next transition after a release describes its entire hold.
	down := false
	count := 0
	for edge in edges {
		if edge.down == down {continue}
		edges[count] = edge
		count += 1
		down = edge.down
	}
	attacks := make([dynamic]Pedal_Attack, 0, len(notes), temp)
	for n in notes {
		if !valid_note(n, length) {return nil, "invalid note"}
		slot := samples[n.sample]
		if slot.kind == model.SOUND_KEYS || slot.loop_end > 0 {
			append(&attacks, Pedal_Attack{slot.index, n.key, n.tick})
		}
	}
	slice.sort_by(
		attacks[:],
		proc(a, b: Pedal_Attack) -> bool {return compare_attacks(a, b) == .Less},
	)
	result: []model.Note
	for n, i in notes {
		slot := samples[n.sample]
		end := n.tick + n.duration
		if slot.kind == model.SOUND_KEYS {
			end = keys_release(n, length)
		} else if n.duration == 0 || slot.loop_end == 0 {continue}

		// Releases fall between 'before' and 'attack'. A lift in 'attack'
		// or 'after' still stops a newly sustained gate at this tick.
		j, _ := slice.binary_search_by(
			edges[:count],
			end,
			proc(e: Pedal_Edge, tick: int) -> slice.Ordering {
				if e.tick < tick || e.tick == tick && e.order == 0 {return .Less}
				return .Greater
			},
		)
		if j == count || edges[j].down || edges[j].tick <= end {continue}
		stop := edges[j].tick
		// Ignore attacks before the physical release, even for overlapping
		// keys. A retrigger of the same sound and pitch clears pedaled tails.
		key := Pedal_Attack{slot.index, n.key, end}
		k, _ := slice.binary_search_by(attacks[:], key, compare_attacks)
		if k < len(attacks) && attacks[k].sound == slot.index && attacks[k].key == n.key {
			stop = min(stop, attacks[k].tick)
		}
		if stop == end {continue}
		if result == nil {result = slice.clone(notes, temp)}
		result[i].duration = stop - n.tick
	}
	if result == nil {return notes, ""}
	return result, ""
}
