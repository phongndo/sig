package session

import "../model"
import "core:fmt"
import "core:slice"

MAX_TRANSFORM_IDS :: 4096

Note_Transform :: struct {
	pattern:  string,
	ids:      []string,
	mode:     string,
	amount:   int,
	end_tick: Maybe(int),
}

// A phrase resolves note onsets in the current draft, including earlier
// changes in this same transaction. Never select by array position on wire.
Note_Phrase :: struct {
	pattern, mode:                                string,
	amount, start_tick, end_tick:                 int,
	sample:                                       Maybe(string),
	min_key, max_key, min_velocity, max_velocity: Maybe(int),
}

// Read-only queries and phrase edits use the same predicate.
Note_Filter :: struct {
	sample:                                       string,
	start_tick, end_tick:                         int,
	min_key, max_key, min_velocity, max_velocity: int,
}

valid_note_bounds :: proc(f: Note_Filter) -> bool {
	return(
		f.min_key >= 0 &&
		f.min_key <= f.max_key &&
		f.max_key <= 127 &&
		f.min_velocity >= 1 &&
		f.min_velocity <= f.max_velocity &&
		f.max_velocity <= 127 \
	)
}

note_matches :: proc(f: Note_Filter, n: model.Note) -> bool {
	return(
		n.id != "" &&
		n.tick >= f.start_tick &&
		n.tick < f.end_tick &&
		(f.sample == "" || n.sample == f.sample) &&
		n.key >= f.min_key &&
		n.key <= f.max_key &&
		n.velocity >= f.min_velocity &&
		n.velocity <= f.max_velocity \
	)
}

// The discovery schema and session validator share the same limits.
Transform_Mode :: struct {
	name, unit:             string,
	min_amount, max_amount: int,
	nonzero:                bool,
	description:            string,
}

transform_modes :: proc() -> []Transform_Mode {
	@(static) modes := [?]Transform_Mode {
		{
			"legato",
			"none",
			0,
			0,
			false,
			"Gate each selected chord until the next selected onset or the cutoff.",
		},
		{
			"reverse",
			"none",
			0,
			0,
			false,
			"Reflect onsets between the first and last selected starts. Keep durations.",
		},
		{
			"strum",
			"ticks",
			-240,
			240,
			true,
			"Delay successive selected chord tones, low to high for positive amounts and high to low for negative.",
		},
		{
			"transpose",
			"semitones",
			-127,
			127,
			true,
			"Shift keys. Reject any result outside 0..127.",
		},
		{"velocity", "velocity", -126, 126, true, "Add to each velocity and clamp to 1..127."},
		{
			"humanize",
			"ticks",
			1,
			48,
			true,
			"Vary timing by up to amount ticks and velocity by up to ceil(amount/4), deterministically by note ID.",
		},
	}
	return modes[:]
}

@(private = "file")
transform_options :: proc(mode: string, amount: int) -> string {
	for spec in transform_modes() {
		if spec.name != mode {continue}
		if amount < spec.min_amount || amount > spec.max_amount || spec.nonzero && amount == 0 {
			if spec.max_amount == 0 {return "transform mode requires amount 0"}
			if spec.nonzero && spec.min_amount < 0 {
				return fmt.aprintf(
					"%s amount must be %d..-1 or 1..%d",
					mode,
					spec.min_amount,
					spec.max_amount,
				)
			}
			return fmt.aprintf("%s amount must be %d..%d", mode, spec.min_amount, spec.max_amount)
		}
		return ""
	}
	return(
		"unknown transform mode, expected legato, reverse, strum, transpose, velocity or humanize" \
	)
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

	if why := transform_options(op.mode, op.amount); why != "" {return why}
	last := pat_len
	if end, supplied := op.end_tick.?; supplied {
		if op.mode != "legato" {return "end_tick requires legato with explicit IDs"}
		if end < 1 || end > pat_len {return "legato end_tick outside pattern"}
		last = end
	}

	d.scanned_notes += len(op.ids)
	if d.scanned_notes > MAX_NOTE_SCANS {return "note operation budget exceeded"}

	seen := make(map[int]struct{}, len(op.ids))
	defer delete(seen)
	targets := make([]int, len(op.ids))
	defer delete(targets)

	for id, k in op.ids {
		if id == "" {return "invalid note ID"}
		idx, ok := lane.by_id[id]
		if !ok || idx < 0 || idx >= len(lane.notes) || lane.notes[idx].id == "" {
			return "unknown note"
		}
		if idx in seen {return "duplicate target note ID"}
		seen[idx] = {}
		targets[k] = idx
	}
	return apply_transform(lane, targets, op.mode, op.amount, pat_len, last)
}

@(private)
transform_phrase :: proc(d: ^Draft, op: Note_Phrase) -> string {
	lane := d.lanes[op.pattern]
	if lane == nil {return "unknown pattern"}
	length := d.patterns[model.index(d.patterns[:], op.pattern)].length
	if op.start_tick < 0 || op.start_tick >= op.end_tick || op.end_tick > length {
		return "expected a nonempty phrase inside the pattern"
	}
	if why := transform_options(op.mode, op.amount); why != "" {return why}
	if sample, ok := op.sample.?;
	   ok && (!model.valid_id(sample) || model.index(d.samples[:], sample) < 0) {
		return "unknown sample"
	}
	f := Note_Filter {
		sample       = op.sample.? or_else "",
		start_tick   = op.start_tick,
		end_tick     = op.end_tick,
		min_key      = op.min_key.? or_else 0,
		max_key      = op.max_key.? or_else 127,
		min_velocity = op.min_velocity.? or_else 1,
		max_velocity = op.max_velocity.? or_else 127,
	}
	if !valid_note_bounds(f) {return "expected ordered key (0..127) and velocity (1..127) bounds"}
	d.scanned_notes += len(lane.notes)
	if d.scanned_notes > MAX_NOTE_SCANS {return "note operation budget exceeded"}
	targets := make([]int, min(len(lane.notes), MAX_TRANSFORM_IDS))
	defer delete(targets)
	count := 0
	for n, i in lane.notes {
		if !note_matches(f, n) {continue}
		if count == MAX_TRANSFORM_IDS {return "phrase exceeds 4096 matching notes"}
		targets[count] = i
		count += 1
	}
	if count == 0 {return "no notes match the phrase"}
	return apply_transform(lane, targets[:count], op.mode, op.amount, length, op.end_tick)
}

// Work on a private selection so a rejected note cannot affect the draft.
@(private = "file")
apply_transform :: proc(
	lane: ^Lane,
	targets: []int,
	mode: string,
	amount, pat_len, legato_end: int,
) -> string {
	next := make([]model.Note, len(targets))
	defer delete(next)
	for idx, k in targets {
		n := lane.notes[idx]
		if n.tick < 0 || n.tick >= pat_len || n.duration < 0 || n.duration > pat_len - n.tick {
			return "note outside pattern"
		}
		if mode == "legato" &&
		   n.tick >= legato_end {return "legato end_tick must follow all selected onsets"}
		if n.key < 0 || n.key > 127 || n.velocity < 1 || n.velocity > 127 {
			return "invalid note"
		}
		next[k] = n
	}

	switch mode {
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
		later := legato_end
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
		if amount > 0 {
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
		spacing := amount if amount > 0 else -amount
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
			k := n.key + amount
			if k < 0 || k > 127 {return "transposed key outside MIDI range 0..127"}
			n.key = k
		}

	case "velocity":
		for &n in next {
			n.velocity = clamp(n.velocity + amount, 1, 127)
		}

	case "humanize":
		vel_span := (amount + 3) / 4
		tick_mod := u32(2 * amount + 1)
		vel_mod := u32(2 * vel_span + 1)
		for &n in next {
			h := hash_note_id(n.id)
			dt := int(u32(h) % tick_mod) - amount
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
