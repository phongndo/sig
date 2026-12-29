package main

import "../../src/model"
import "core:strings"

@(private = "file")
phrase_context_ok :: proc(e: ^Editor) -> bool {
	if e == nil || e.current == nil || e.current.project == nil {return false}
	if e.view == .Mixer || e.swap.active || e.drag.action.op != .None || e.rename.active {
		return false
	}
	p := e.current.project
	g := &e.grid
	if g.pattern == nil || len(g.rows) == 0 || g.row < 0 || g.row >= len(p.samples) {
		return false
	}
	pat_idx := model.index(p.patterns, g.pattern.id)
	return pat_idx >= 0 && &p.patterns[pat_idx] == g.pattern
}

@(private = "file")
phrase_params_ok :: proc(mode: string, amount: int) -> (ok: bool, msg: string) {
	switch mode {
	case "legato", "reverse":
		if amount != 0 {return false, "Transform mode requires amount 0"}
	case "strum":
		if amount == 0 || amount < -240 || amount > 240 {
			return false, "Strum spacing must be -240..-1 or 1..240 ticks"
		}
	case "transpose":
		if amount == 0 || amount < -127 || amount > 127 {
			return false, "Transpose amount must be -127..-1 or 1..127 semitones"
		}
	case "velocity":
		if amount == 0 || amount < -126 || amount > 126 {
			return false, "Velocity offset must be -126..-1 or 1..126"
		}
	case "humanize":
		if amount < 1 || amount > 48 {
			return false, "Humanize amount must be 1..48 ticks"
		}
	case:
		return false, "Unknown note transform"
	}
	return true, ""
}

@(private = "file")
phrase_matches :: proc(
	e: ^Editor,
	n: model.Note,
	i: int,
	sample: string,
	first, last: int,
) -> bool {
	if n.sample != sample {return false}
	if e.view == .Roll {
		if e.roll.selection.count > 0 {return has_note(&e.roll.selection, i)}
		return n.tick < last && n.tick + max(1, n.duration) > first
	}
	return n.tick >= first && n.tick < last
}

@(private = "file")
phrase_window :: proc(e: ^Editor) -> (first, last: int) {
	first = e.grid.page * model.BAR
	last = first + model.BAR
	if e.view == .Roll {first, last = visible_ticks(roll_window(e))}
	last = min(e.grid.pattern.length, last)
	return first, last
}

// Allocation-free readiness probe for desktop UI controls.
phrase_ready :: proc(e: ^Editor) -> bool {
	if !phrase_context_ok(e) {return false}
	sample := e.current.project.samples[e.grid.row].id
	first, last := phrase_window(e)
	count := 0
	for n, i in e.grid.pattern.notes {
		if phrase_matches(e, n, i, sample, first, last) {
			count += 1
			if count > ROLL_LIMIT {return false}
		}
	}
	return count > 0
}

// Bridge current piano-roll selection (or visible sample notes) or sequencer
// lane bar into one atomic note.transform edit via the standard API path.
phrase_tool :: proc(e: ^Editor, mode: string, amount: int) {
	if e == nil || e.current == nil || e.current.project == nil {return}
	if e.view == .Mixer || e.swap.active || e.drag.action.op != .None || e.rename.active {return}
	if !phrase_context_ok(e) {
		notice(e, "Select a pattern and sound before transforming notes", true)
		return
	}
	if ok, msg := phrase_params_ok(mode, amount); !ok {
		notice(e, msg, true)
		return
	}

	p := e.grid.pattern
	sample := e.current.project.samples[e.grid.row].id
	first, last := phrase_window(e)
	had_selection := e.view == .Roll && e.roll.selection.count > 0
	ids := make([dynamic]string, 0, min(len(p.notes), ROLL_LIMIT), context.temp_allocator)
	for n, i in p.notes {
		if !phrase_matches(e, n, i, sample, first, last) {continue}
		if len(ids) >= ROLL_LIMIT {
			notice(e, "Select at most 4096 notes per edit", true)
			return
		}
		append(&ids, strings.clone(n.id, context.temp_allocator))
	}
	if len(ids) == 0 {
		notice(e, "No notes to transform", true)
		return
	}

	pat_id := strings.clone(p.id, context.temp_allocator)
	prev_rev := e.current.revision
	prev_focused := e.roll.focused
	cmd := encode(struct {
		op, pattern, mode: string,
		ids:               []string,
		amount:            int,
	}{"note.transform", pat_id, mode, ids[:], amount})
	edit(e, cmd)
	if e.current.revision == prev_rev {return}

	if had_selection && e.grid.pattern != nil && e.grid.pattern.id == pat_id {
		wanted := make(map[string]struct{}, len(ids), context.temp_allocator)
		for id in ids {wanted[id] = {}}
		for n, i in e.grid.pattern.notes {
			if n.id in wanted {mark_note(&e.roll.selection, i)}
		}
		e.roll.focused = prev_focused
	}
	if mode == "transpose" {focus_pitch(e)}
}
