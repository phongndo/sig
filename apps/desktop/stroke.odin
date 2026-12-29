package main

import "../../src/model"
import "core:fmt"
import "core:strings"

Stroke :: struct {
	active, erase, velocity, timing, forced_erase: bool,
	pattern:                                       ^model.Pattern,
	page, revision:                                int,
	row:                                           int,
	values:                                        [model.MAX_BAR_STEPS]int,
}

#assert(len(Stroke{}.values) == model.MAX_BAR_STEPS)

@(private = "file")
Stroke_Ids :: struct {
	ready: bool,
	base:  string,
	next:  int,
	used:  map[string]bool,
}

@(private = "file")
next_stroke_id :: proc(ids: ^Stroke_Ids, notes: []model.Note, revision: int) -> string {
	if !ids.ready {
		ids.used = make(map[string]bool, len(notes) + model.MAX_BAR_STEPS, context.temp_allocator)
		for note in notes {ids.used[note.id] = true}
		ids.base = fmt.tprintf("step-%d", revision + 1)
		ids.ready = true
	}
	if ids.next == 0 {
		ids.next = 1
		if ids.base not_in ids.used {
			ids.used[ids.base] = true
			return ids.base
		}
	}
	for {
		candidate := fmt.tprintf("%s-%d", ids.base, ids.next)
		ids.next += 1
		if candidate not_in ids.used {
			ids.used[candidate] = true
			return candidate
		}
	}
}

// Produce one comma-separated batch of canonical edit commands for a 16th-note
// lane stroke without disk I/O or mutating the grid or snapshot.
stroke_commands :: proc(g: ^Grid, s: ^Snapshot, stroke: Stroke) -> string {
	if g == nil || s == nil || s.project == nil || g.pattern == nil {return ""}
	if stroke.row < 0 || stroke.row >= len(g.rows) || stroke.row >= len(s.project.samples) {
		return ""
	}
	pattern := g.pattern
	sample := s.project.samples[stroke.row].id
	row := &g.rows[stroke.row]

	b := strings.builder_make(context.temp_allocator)
	ids: Stroke_Ids

	first := page_tick(g)
	for col in 0 ..< page_steps(g) {
		v := stroke.values[col]
		if v == 0 {continue}
		at := first + col * STEP
		if at < 0 || at >= pattern.length {continue}
		note := row[col].top
		cmd: string
		if stroke.erase {
			if note == nil {continue}
			cmd = encode(struct {
				op, id, pattern: string,
			}{"note.remove", note.id, pattern.id})
		} else if note != nil {
			if !stroke.velocity {continue}
			cmd = encode(struct {
				op, id, pattern, sample: string,
				tick, key, velocity:     int,
			}{"note.update", note.id, pattern.id, sample, note.tick, note.key, clamp(v, 1, 127)})
		} else {
			id := next_stroke_id(&ids, pattern.notes, s.revision)
			cmd = encode(struct {
				op, id, pattern, sample: string,
				tick, key, velocity:     int,
			}{"note.insert", id, pattern.id, sample, at, 60, clamp(v, 1, 127)})
		}
		if strings.builder_len(b) > 0 {strings.write_byte(&b, ',')}
		strings.write_string(&b, cmd)
	}
	return strings.to_string(b)
}

// Keep gesture ownership on the original immutable lane through release.
current_stroke :: proc(e: ^Editor, st: ^Stroke) -> bool {
	return(
		st.active &&
		st.pattern == e.grid.pattern &&
		st.page == e.grid.page &&
		st.revision == e.current.revision &&
		st.row >= 0 &&
		st.row < len(e.grid.rows) \
	)
}

// Nudging never sends a hit to an invisible bar or shortens its gate.
step_nudge :: proc(note: ^model.Note, length, dx: int, bar := model.BAR) -> int {
	first := note.tick / bar * bar
	last := min(first + bar - 1, length - max(1, note.duration))
	return clamp(note.tick + dx, first, last)
}
