package main

import "../../src/model"
import "core:encoding/json"
import "core:fmt"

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

bar_ticks :: proc(e: ^Editor) -> int {return model.bar_ticks(project_meter(e))}
beat_ticks :: proc(e: ^Editor) -> int {return model.beat_ticks(project_meter(e))}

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
	bar := model.bar_ticks(p.meter)
	if g.pattern != nil && g.meter != p.meter {
		// A signature change moves bar lines, not the selected onset.
		at := page_tick(g) + g.column * STEP
		g.page, g.column = at / bar, at % bar / STEP
	}
	g.meter = p.meter
	g.clip, g.pattern, g.track = nil, nil, nil
	if len(p.clips) > 0 {
		g.clip_index = clamp(g.clip_index, 0, len(p.clips) - 1)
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

follow_row :: proc(g: ^Grid, visible: int) {
	g.first = clamp(g.first, max(0, g.row - visible + 1), g.row)
	g.first = min(g.first, max(0, len(g.rows) - visible))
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
