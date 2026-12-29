package session

import "../model"
import "core:slice"

MAX_TRANSFORM_IDS :: 4096

Note_Transform :: struct {
	pattern: string,
	ids:     []string,
	mode:    string,
	amount:  int,
}

@(private = "file")
hash_note_id :: proc(id: string) -> u64 {
	h: u64 = 14695981039346656037
	for i in 0 ..< len(id) {
		h ~= u64(id[i])
		h *= 1099511628211
	}
	h ~= h >> 30
	h *= 0xbf58476d1ce4e5b9
	h ~= h >> 27
	h *= 0x94d049bb133111eb
	h ~= h >> 31
	return h
}

// Apply one bounded, atomic piano-roll transformation to an explicit set of
// unique note IDs in a single pattern without reordering lane storage.
transform_notes :: proc(d: ^Draft, op: Note_Transform) -> string {
	if d == nil {return "invalid draft"}
	lane := d.lanes[op.pattern]
	if lane == nil {return "unknown pattern"}
	pat_idx := model.index(d.patterns[:], op.pattern)
	if pat_idx < 0 {return "unknown pattern"}
	pat_len := d.patterns[pat_idx].length
	if pat_len < 1 || pat_len > model.MAX_TICK {return "invalid pattern length"}
	if len(op.ids) < 1 || len(op.ids) > MAX_TRANSFORM_IDS {
		return "expected 1..4096 target note IDs"
	}

	switch op.mode {
	case "legato", "reverse":
		if op.amount != 0 {return "transform mode requires amount 0"}
	case "strum":
		if op.amount == 0 || op.amount < -240 || op.amount > 240 {
			return "strum amount must be -240..-1 or 1..240"
		}
	case "transpose":
		if op.amount == 0 || op.amount < -127 || op.amount > 127 {
			return "transpose amount must be -127..-1 or 1..127"
		}
	case "velocity":
		if op.amount == 0 || op.amount < -126 || op.amount > 126 {
			return "velocity amount must be -126..-1 or 1..126"
		}
	case "humanize":
		if op.amount < 1 || op.amount > 48 {
			return "humanize amount must be 1..48"
		}
	case:
		return "unknown transform mode"
	}

	d.scanned_notes += len(op.ids)
	if d.scanned_notes > 8 * model.MAX_NOTES {return "note operation budget exceeded"}

	seen := make(map[int]struct{}, len(op.ids))
	defer delete(seen)
	targets := make([]int, len(op.ids))
	defer delete(targets)
	next := make([]model.Note, len(op.ids))
	defer delete(next)

	for id, k in op.ids {
		if id == "" {return "invalid note ID"}
		idx, ok := lane.by_id[id]
		if !ok || idx < 0 || idx >= len(lane.notes) || lane.notes[idx].id == "" {
			return "unknown note"
		}
		if idx in seen {return "duplicate target note ID"}
		seen[idx] = {}
		n := lane.notes[idx]
		if n.tick < 0 || n.tick >= pat_len || n.duration < 0 || n.duration > pat_len - n.tick {
			return "note outside pattern"
		}
		if n.key < 0 || n.key > 127 || n.velocity < 1 || n.velocity > 127 {
			return "invalid note"
		}
		targets[k] = idx
		next[k] = n
	}

	switch op.mode {
	case "legato":
		Item :: struct {
			tick, k: int,
		}
		items := make([]Item, len(next))
		defer delete(items)
		for n, k in next {
			items[k] = {
				tick = n.tick,
				k    = k,
			}
		}
		slice.sort_by(items, proc(a, b: Item) -> bool {return a.tick < b.tick})
		later := pat_len
		group_tick := items[len(items) - 1].tick
		for i := len(items) - 1; i >= 0; i -= 1 {
			t := items[i].tick
			if t < group_tick {
				later = group_tick
				group_tick = t
			}
			next[items[i].k].duration = later - t
		}

	case "reverse":
		first, last := next[0].tick, next[0].tick
		for n in next[1:] {
			first = min(first, n.tick)
			last = max(last, n.tick)
		}
		for &n in next {
			rev_tick := first + (last - n.tick)
			if n.duration > pat_len - rev_tick {
				return "reversed note duration exceeds pattern"
			}
			n.tick = rev_tick
		}

	case "strum":
		Item :: struct {
			tick, key, lane_idx, k: int,
		}
		items := make([]Item, len(next))
		defer delete(items)
		for n, k in next {
			items[k] = {
				tick     = n.tick,
				key      = n.key,
				lane_idx = targets[k],
				k        = k,
			}
		}
		if op.amount > 0 {
			slice.sort_by(items, proc(a, b: Item) -> bool {
				if a.tick != b.tick {return a.tick < b.tick}
				if a.key != b.key {return a.key < b.key}
				return a.lane_idx < b.lane_idx
			})
		} else {
			slice.sort_by(items, proc(a, b: Item) -> bool {
				if a.tick != b.tick {return a.tick < b.tick}
				if a.key != b.key {return a.key > b.key}
				return a.lane_idx < b.lane_idx
			})
		}
		spacing := op.amount if op.amount > 0 else -op.amount
		group_tick := items[0].tick
		rank := 0
		for item in items {
			if item.tick != group_tick {
				group_tick = item.tick
				rank = 0
			}
			shift := rank * spacing
			n := &next[item.k]
			if shift > pat_len - 1 - n.tick {
				return "strummed note exceeds pattern"
			}
			new_tick := n.tick + shift
			if n.duration > 0 {
				if shift < n.duration {
					n.duration -= shift
				} else {
					n.duration = min(n.duration, pat_len - new_tick)
				}
			}
			n.tick = new_tick
			rank += 1
		}

	case "transpose":
		for &n in next {
			k := n.key + op.amount
			if k < 0 || k > 127 {return "transposed key outside MIDI range 0..127"}
			n.key = k
		}

	case "velocity":
		for &n in next {
			n.velocity = clamp(n.velocity + op.amount, 1, 127)
		}

	case "humanize":
		vel_span := (op.amount + 3) / 4
		tick_mod := u32(2 * op.amount + 1)
		vel_mod := u32(2 * vel_span + 1)
		for &n in next {
			h := hash_note_id(n.id)
			dt := int(u32(h) % tick_mod) - op.amount
			dv := int(u32(h >> 32) % vel_mod) - vel_span
			max_tick := pat_len - n.duration if n.duration > 0 else pat_len - 1
			n.tick = clamp(n.tick + dt, 0, max_tick)
			n.velocity = clamp(n.velocity + dv, 1, 127)
		}
	}

	for idx, k in targets {
		lane.notes[idx] = next[k]
	}
	return ""
}
