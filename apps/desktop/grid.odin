package main

import "../../src/model"
import "core:encoding/json"
import "core:fmt"
import "core:slice"

STEP :: model.PPQ / 4
SIDE :: 232
TITLE_HEIGHT :: 28 when ODIN_OS == .Linux else 0
TOOLBAR :: 28 when ODIN_OS == .Darwin else 36
HEADER :: TITLE_HEIGHT + TOOLBAR
FOOT :: 22
GUTTER :: 184
LEFT :: SIDE + GUTTER
PAD :: 8

// Both pointers belong to the displayed revision. Retain the previous hit so
// erasing the top voice can preview the next one without a per-frame scan.
Step_Hit :: struct {
	top, under: ^model.Note,
	count:      int,
}

// Selection is transient. Commands use entity IDs from the displayed revision.
Grid :: struct {
	epoch:                                u64,
	page, clip_index, row, column, first: int,
	clip:                                 ^model.Clip,
	track:                                ^model.Track,
	pattern:                              ^model.Pattern,
	meter:                                model.Meter,
	rows:                                 [dynamic][model.MAX_BAR_STEPS]Step_Hit,
}

project_meter :: proc(e: ^Editor) -> model.Meter {
	if e.current == nil || e.current.project == nil {return e.grid.meter}
	return e.current.project.meter
}

// A reusable pattern has no conductor. Use its placement's starting
// signature for every page, even when the song changes meter inside it.
// A blank editor uses the nominal opening meter until it has a placement.
clip_meter :: proc(p: ^model.Project, index: int) -> model.Meter {
	m := model.meter_map(p)
	if index < 0 || index >= len(p.clips) {return m.base}
	return model.meter_at(m, p.clips[index].tick)
}

pattern_meter :: proc(e: ^Editor) -> model.Meter {
	return e.grid.meter if e.grid.clip != nil else project_meter(e)
}

bar_ticks :: proc(e: ^Editor) -> int {return model.bar_ticks(pattern_meter(e))}
beat_ticks :: proc(e: ^Editor) -> int {return model.beat_ticks(pattern_meter(e))}

page_tick :: proc(g: ^Grid) -> int {return g.page * model.bar_ticks(g.meter)}

// A final, short page keeps the same cell spacing. Only steps with an
// onset inside the pattern accept focus, scrubbing or a paint gesture.
page_steps :: proc(g: ^Grid) -> int {
	if g.pattern == nil {return 0}
	bar := model.bar_ticks(g.meter)
	return (clamp(g.pattern.length - g.page * bar, 0, bar) + STEP - 1) / STEP
}

pages :: proc(g: ^Grid) -> int {
	if g.pattern == nil {return 0}
	bar := model.bar_ticks(g.meter)
	return (g.pattern.length + bar - 1) / bar
}

// Nearest legal onset in the note's own bar. Midpoints round forward.
// A pickup in the last half-step stays on this page, even in a partial bar.
step_column :: proc(tick, length: int, bar := model.BAR) -> int {
	at := tick % bar
	last := min(bar, length - (tick - at)) - 1
	return min((at + STEP / 2) / STEP, last / STEP)
}

reindex :: proc(g: ^Grid, p: ^model.Project) {
	g.epoch += 1
	if len(p.clips) > 0 {g.clip_index = clamp(g.clip_index, 0, len(p.clips) - 1)}
	meter := clip_meter(p, g.clip_index)
	bar := model.bar_ticks(meter)
	if g.pattern != nil && g.meter != meter {
		// A signature change moves bar lines, not the selected onset.
		at := page_tick(g) + g.column * STEP
		g.page, g.column = at / bar, at % bar / STEP
	}
	g.meter = meter
	g.clip, g.pattern, g.track = nil, nil, nil
	if len(p.clips) > 0 {
		g.clip = &p.clips[g.clip_index]
		for &pattern in p.patterns {
			if pattern.id == g.clip.pattern {g.pattern = &pattern; break}
		}
		for &track in p.tracks {
			if track.id == g.clip.track {g.track = &track; break}
		}
	}
	g.page = clamp(g.page, 0, max(0, pages(g) - 1))
	g.column = clamp(g.column, 0, max(0, page_steps(g) - 1))
	g.row = clamp(g.row, 0, max(0, len(p.samples) - 1))
	// Once per snapshot or page change, never once per visible cell.
	resize(&g.rows, len(p.samples))
	for &lane in g.rows {lane = {}}
	if g.pattern == nil {return}
	indices := make(map[string]int, len(p.samples), context.temp_allocator)
	for sample, i in p.samples {indices[sample.id] = i}
	first := bar * g.page
	last := min(first + bar, g.pattern.length)
	for &note in g.pattern.notes {
		if note.tick < first || note.tick >= last {continue}
		if i, ok := indices[note.sample]; ok {
			hit := &g.rows[i][step_column(note.tick, g.pattern.length, bar)]
			hit.under, hit.top = hit.top, &note
			hit.count += 1
		}
	}
}


Box :: struct {
	x, y, w, h: int,
}

inside :: proc(b: Box, x, y: int) -> bool {
	return b.x <= x && x < b.x + b.w && b.y <= y && y < b.y + b.h
}

cell :: proc(width, column, y, height: int, meter: model.Meter = {}) -> Box {
	span := width - PAD - LEFT
	count := model.bar_ticks(meter) / STEP
	x := LEFT + span * column / count
	next := LEFT + span * (column + 1) / count
	w := next - x
	if w < 9 {return {x, y, max(1, w - 1), height}}
	accent := column % (model.beat_ticks(meter) / STEP) == 0 && w >= 16
	return {x + (3 if accent else 1), y, w - (5 if accent else 2), height}
}

// Invert the same floor projection used by cell(), even on odd widths.
step_at :: proc(g: ^Grid, x, width: int) -> int {
	count := model.bar_ticks(g.meter) / STEP
	return clamp(((x + 1) * count - 1) / max(1, width), 0, max(0, page_steps(g) - 1))
}

// Editor requests live only until the end of the UI frame.
encode :: proc(v: any) -> string {
	b, err := json.marshal(v, {spec = .JSON}, context.temp_allocator)
	assert(err == nil)
	return string(b)
}

// Other clients are free to supply IDs matching the editor's first choice.
fresh_id :: proc(items: []$T, prefix: string, revision: int) -> string {
	base := fmt.tprintf("%s-%d", prefix, revision + 1)
	if model.index(items, base) < 0 {return base}
	used := make(map[string]bool, len(items), context.temp_allocator)
	for item in items {used[item.id] = true}
	for i in 1 ..= len(items) {
		candidate := fmt.tprintf("%s-%d", base, i)
		if candidate not_in used {return candidate}
	}
	unreachable()
}

// A nonzero velocity sets an absolute value instead of toggling the note.
note_edit :: proc(g: ^Grid, s: ^Snapshot, velocity: int, fallback := 108) -> string {
	if g.pattern == nil || len(g.rows) == 0 {return ""}
	if g.column < 0 || g.column >= page_steps(g) {return ""}
	at := page_tick(g) + g.column * STEP
	if at >= g.pattern.length {return ""}
	note := g.rows[g.row][g.column].top
	if note != nil && velocity == 0 {
		return encode(struct {
			op, id, pattern: string,
		}{"note.remove", note.id, g.pattern.id})
	}
	op, id, key := "note.insert", "", 60
	if note != nil {
		op, id, key = "note.update", note.id, note.key
		at = note.tick
	} else {
		id = fresh_id(g.pattern.notes, "step", s.revision)
	}
	return encode(struct {
		op, id, pattern, sample: string,
		tick, key, velocity:     int,
	} {
		op,
		id,
		g.pattern.id,
		s.project.samples[g.row].id,
		at,
		key,
		velocity if velocity != 0 else fallback,
	})
}

// A pointer or a pending wheel packet belongs to the placement that was
// drawn. In particular, two linked clips can share a pattern and page but
// have different snap slots and pad counts.
cancel_pattern_gesture :: proc(e: ^Editor, regrid := true) {
	#partial switch e.drag.action.op {
	case .Toggle, .Velocity, .Pitch, .ResizeNote, .ControlPoint, .NoteLevel:
		cancel_drag(e)
	case .Seek:
		if e.drag.action.seek == .Piano || e.drag.action.seek == .Steps {cancel_drag(e)}
	}
	e.roll.menu = .Closed
	if !regrid {return}
	// A hidden roll must not override the reindexed pad position.
	if e.view != .Roll {e.nav.piano = {}}
	e.nav.pending.changed -= {.Roll}
	if e.nav.target == .Roll {e.nav.pinching = false}
}

// Only retain a note index set when its clip, lane and complete note order
// still agree. Check the old snapshot before any of its slices can retire.
prepare_pattern_change :: proc(e: ^Editor, p: ^model.Project, meter_changed: bool) {
	g := &e.grid
	same :=
		g.clip != nil &&
		g.pattern != nil &&
		g.clip_index >= 0 &&
		g.clip_index < len(p.clips) &&
		g.clip.id == p.clips[g.clip_index].id &&
		g.pattern.id == p.clips[g.clip_index].pattern
	cancel_pattern_gesture(e, !same || g.meter != clip_meter(p, g.clip_index))
	if same &&
	   (meter_changed || g.clip.tick != p.clips[g.clip_index].tick) &&
	   (e.roll.focused || e.roll.selection.count > 0) {
		old := e.current.project
		i := model.index(p.patterns, g.pattern.id)
		if g.row >= 0 &&
		   g.row < len(old.samples) &&
		   g.row < len(p.samples) &&
		   old.samples[g.row].id == p.samples[g.row].id &&
		   i >= 0 &&
		   g.pattern.length == p.patterns[i].length &&
		   slice.equal(g.pattern.notes, p.patterns[i].notes) {return}
	}
	reset_selection(e)
}

// Keep a visible cursor in view across a change of page size. Don't
// undo a deliberate pan away from it when another client edits the map.
reindex_pattern :: proc(e: ^Editor) {
	reveal := e.roll.focused && e.view == .Roll
	if reveal {
		first, last := visible_ticks(roll_window(e))
		reveal = e.roll.cursor >= first && e.roll.cursor < last
	}
	reindex(&e.grid, e.current.project)
	limit_page(e)
	if reveal {show_cursor(e, e.roll.cursor, e.roll.pitch, false)}
}
