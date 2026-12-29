// A roll acts on the selected sample in one pattern. Selections are indices
// into one pattern. Reusing them across a meter edit requires identical notes.
// The clipboard owns only notes' numerical values, so it can outlive a project.
package main

import "../../src/model"
import "core:fmt"
import "core:strings"
import s "vendor:sdl3"

ROLL_LIMIT :: 4096
Roll :: struct {
	selection:                           Note_Set,
	bounds:                              Box,
	clipboard:                           []Phrase_Note,
	grid, size, last, zoom:              int,
	cursor, pitch:                       int,
	focused, expanded, center, has_last: bool,
	form:                                Controller_Form,
	data:                                Controller_View,
	choice:                              int,
	menu:                                Roll_Menu,
}

Roll_Menu :: enum {
	Closed,
	Grid,
	Length,
	Span,
	Data,
}
Roll_Mode :: enum {
	None,
	Write,
	Move,
	Copy,
	Resize,
	Marquee,
}
Roll_Drag :: struct {
	mode:             Roll_Mode,
	anchor, duration: int,
	dt, dk, dd:       int,
	loose, add:       bool,
	box:              Box,
}

Note_Set :: struct {
	words: [model.MAX_NOTES / 64]u64,
	count: int,
}
Phrase_Note :: struct {
	tick, key, velocity, duration: int,
}

has_note :: proc(set: ^Note_Set, i: int) -> bool {
	return i >= 0 && i < model.MAX_NOTES && (set.words[i / 64] & (u64(1) << uint(i % 64))) != 0
}

mark_note :: proc(set: ^Note_Set, i: int, on := true) {
	if i < 0 || i >= model.MAX_NOTES || has_note(set, i) == on {return}
	set.words[i / 64] ~= u64(1) << uint(i % 64)
	set.count += 1 if on else -1
}

reset_selection :: proc(e: ^Editor) {
	e.roll.selection = {}
	e.roll.focused = false
	e.roll.menu = .Closed
}

snap_ticks :: proc(e: ^Editor) -> int {
	values := [7]int{240, 120, 160, 320, 480, 640, 960}
	return values[e.roll.grid]
}

// Restart the snap grid on every downbeat. The final cell in a bar can
// be shorter than the selected division (e.g. quarters in 7/8).
Roll_Snap :: struct {
	bar, step, count: int,
}

roll_snap :: proc(e: ^Editor) -> Roll_Snap {
	bar, step := bar_ticks(e), snap_ticks(e)
	return {bar, step, (bar + step - 1) / step}
}

snap_slot :: proc(grid: Roll_Snap, tick: int) -> int {
	return tick / grid.bar * grid.count + tick % grid.bar / grid.step
}

snap_onset :: proc(grid: Roll_Snap, slot: int) -> int {
	return slot / grid.count * grid.bar + slot % grid.count * grid.step
}

// A Grid-length note in a short cell ends on the downbeat. Explicit
// note lengths and the duration of an existing note never change here.
snap_width :: proc(grid: Roll_Snap, tick: int) -> int {
	if tick % grid.bar % grid.step != 0 {return grid.step}
	return min(grid.step, grid.bar - tick % grid.bar)
}

snap_advance :: proc(grid: Roll_Snap, first, last: int) -> int {
	if first % grid.bar % grid.step != 0 {
		// Preserve the relative offset of a free-timed phrase.
		return first + (last - first + grid.step - 1) / grid.step * grid.step
	}
	return snap_onset(grid, snap_slot(grid, last - 1) + 1)
}

nearest_onset :: proc(grid: Roll_Snap, tick: int) -> int {
	if tick <= 0 {return 0}
	slot := snap_slot(grid, tick)
	left, right := snap_onset(grid, slot), snap_onset(grid, slot + 1)
	return left if tick - left < right - tick else right
}

roll_bars :: proc(e: ^Editor) -> int {
	if e.view != .Roll {return 1}
	_, last := visible_ticks(roll_window(e))
	return max(1, (last - 1) / bar_ticks(e) - e.grid.page + 1)
}

// Quantize whole bars in one undo step. Uneven divisions need a fresh
// anchor on each downbeat, including a short final page.
quantize_view :: proc(e: ^Editor, strength: int) {
	g := &e.grid
	bar := bar_ticks(e)
	first := page_tick(g)
	length, spacing := roll_bars(e) * bar, STEP
	if e.view == .Roll {spacing = snap_ticks(e)}
	last := min(g.pattern.length, first + length)
	span := length if bar % spacing == 0 else bar
	id := e.current.project.samples[g.row].id
	batch := strings.builder_make(context.temp_allocator)
	for from := first; from < last; from += span {
		end := min(last, from + span)
		for note in g.pattern.notes {
			if note.sample != id ||
			   note.tick < from ||
			   note.tick >= end ||
			   (note.tick - from) % spacing == 0 {continue}
			if strings.builder_len(batch) > 0 {strings.write_byte(&batch, ',')}
			strings.write_string(&batch, encode(struct {
					op, pattern, sample:                string,
					from_tick, to_tick, grid, strength: int,
				} {
					"note.quantize",
					g.pattern.id,
					id,
					from,
					end,
					min(end - from, spacing),
					strength,
				}))
			break
		}
	}
	if strings.builder_len(batch) ==
	   0 {notice(e, "No off-grid notes for this sound in view"); return}
	edit(e, strings.to_string(batch))
}

can_turn_page :: proc(e: ^Editor, forward: bool) -> bool {
	if e.view == .Roll {
		v := roll_window(e)
		return v.first < last_roll_origin(e, v.span) if forward else v.first > 0
	}
	return e.grid.page + 1 < pages(&e.grid) if forward else e.grid.page > 0
}

roll_span :: proc(e: ^Editor) -> int {
	first, last := visible_ticks(roll_window(e))
	return last - first
}

limit_page :: proc(e: ^Editor) {
	g := &e.grid
	if e.nav.piano.span > 0 {
		set_roll_window(e, e.nav.piano)
		return
	}
	page := clamp(g.page, 0, max(0, pages(g) - roll_bars(e)))
	if page != g.page {g.page = page; reindex(g, e.current.project)}
}

remember_length :: proc(e: ^Editor, value: int) {
	e.roll.last = value
	e.roll.has_last = true
}

length_ticks :: proc(e: ^Editor, tick: int) -> int {
	width := snap_width(roll_snap(e), tick)
	lengths := [9]int {
		width,
		e.roll.last if e.roll.has_last else width,
		0,
		120,
		240,
		480,
		960,
		1920,
		bar_ticks(e),
	}
	return lengths[e.roll.size]
}

unit :: proc(ticks, bar: int) -> string {
	if ticks == bar {return "1 bar"}
	switch ticks {
	case 0:
		return "One-shot"
	case 120:
		return "1/32"
	case 160:
		return "1/16 T"
	case 240:
		return "1/16"
	case 320:
		return "1/8 T"
	case 480:
		return "1/8"
	case 640:
		return "1/4 T"
	case 960:
		return "1/4"
	case 1920:
		return "1/2"
	case 3840:
		return "1/1"
	}
	return fmt.tprintf("%d t", ticks)
}

roll_tick :: proc(c: ^Canvas, e: ^Editor, x: int) -> int {
	span := max(1, c.w - LEFT - PAD)
	return int(time_at(roll_window(e), x - LEFT, span))
}

roll_x :: proc(c: ^Canvas, e: ^Editor, tick: int) -> int {
	return LEFT + time_x(roll_window(e), tick, c.w - LEFT - PAD)
}

nearest :: proc(tick, step: int) -> int {
	return ((tick + (step / 2 if tick >= 0 else -step / 2)) / step) * step
}

active_roll :: proc(e: ^Editor) -> bool {
	return(
		e.view == .Roll &&
		e.grid.pattern != nil &&
		e.grid.row >= 0 &&
		e.grid.row < len(e.grid.rows) \
	)
}

note_cmd :: proc(op, id, pattern, sample: string, n: Phrase_Note) -> string {
	return encode(struct {
		op, id, pattern, sample:       string,
		tick, key, velocity, duration: int,
	}{op, id, pattern, sample, n.tick, n.key, n.velocity, n.duration})
}

phrase_note :: proc(n: model.Note) -> Phrase_Note {
	return {n.tick, n.key, n.velocity, n.duration}
}

// Apply the same displacement to every selected voice. Pitch and time
// differences are preserved. A boundary stops the entire chord together.
constrain :: proc(e: ^Editor, d: ^Roll_Drag) {
	if !active_roll(e) {return}
	p := e.grid.pattern
	sample := e.current.project.samples[e.grid.row].id
	grid := roll_snap(e)
	for n, i in p.notes {
		if !has_note(&e.roll.selection, i) || n.sample != sample {continue}
		d.dk = clamp(d.dk, -n.key, 127 - n.key)
		d.dt = clamp(d.dt, -n.tick, p.length - n.tick - max(n.duration, 1))
		base := n.duration if n.duration > 0 else min(STEP, p.length - n.tick)
		step := 1 if d.loose else snap_width(grid, n.tick)
		d.dd = clamp(d.dd, min(base, step) - base, p.length - n.tick - base)
	}
}

transformed :: proc(n: model.Note, d: Roll_Drag, limit: int) -> Phrase_Note {
	out := phrase_note(n)
	if d.mode == .Resize {
		base := n.duration if n.duration > 0 else min(STEP, limit - n.tick)
		out.duration = base + d.dd
	} else {
		out.tick += d.dt
		out.key += d.dk
	}
	return out
}

// New notes are appended in source order. IDs are allocated once in the
// request arena, with a deterministic fallback for user-chosen collisions.
paste_phrase :: proc(
	e: ^Editor,
	notes: []Phrase_Note,
	tick: int,
	follow := Roll_Follow{},
) -> bool {
	if !active_roll(e) || len(notes) == 0 {return false}
	if len(notes) >
	   ROLL_LIMIT {notice(e, "Select at most 4096 notes per edit", true); return false}
	p := e.grid.pattern
	sample := e.current.project.samples[e.grid.row].id
	revision := e.current.revision
	existing := len(p.notes)
	occupied := make(map[[2]int]bool, existing, context.temp_allocator)
	for n in p.notes {if n.sample == sample {occupied[{n.tick, n.key}] = true}}
	used := make(map[string]bool, existing, context.temp_allocator)
	for n in p.notes {used[n.id] = true}
	batch := strings.builder_make(context.temp_allocator)
	next := 0
	for v, i in notes {
		n := v
		n.tick += tick
		if n.tick < 0 || n.tick > p.length - max(n.duration, 1) || n.key < 0 || n.key > 127 {
			notice(e, "Phrase would cross the pattern boundary", true)
			return false
		}
		if occupied[{n.tick, n.key}] {notice(e, "Another note starts at this pitch and time", true); return false}
		id: string
		for {
			id = fmt.tprintf("n-%d-%d", revision + 1, next)
			next += 1
			if id not_in used {break}
		}
		if i > 0 {strings.write_byte(&batch, ',')}
		strings.write_string(&batch, note_cmd("note.insert", id, p.id, sample, n))
	}
	if !edit(e, strings.to_string(batch)) {return false}
	change := Roll_Result {
		follow = follow,
	}
	if !follow.toggle {
		for i in 0 ..< len(notes) {mark_note(&change.selection, existing + i)}
	}
	on_edited(e, change, roll_done)
	return true
}

selected_notes :: proc(e: ^Editor) -> ([]Phrase_Note, int, int) {
	if !active_roll(e) {return nil, 0, 0}
	sample := e.current.project.samples[e.grid.row].id
	notes := make([]Phrase_Note, e.roll.selection.count, context.temp_allocator)
	grid := roll_snap(e)
	first, last, count := model.MAX_TICK, 0, 0
	for n, i in e.grid.pattern.notes {
		if !has_note(&e.roll.selection, i) || n.sample != sample {continue}
		first = min(first, n.tick)
		last = max(last, n.tick + (n.duration if n.duration > 0 else snap_width(grid, n.tick)))
		notes[count] = phrase_note(n)
		count += 1
	}
	for &n in notes[:count] {n.tick -= first}
	return notes[:count], first, last
}

copy_selection :: proc(e: ^Editor, cut := false) -> bool {
	if e.roll.selection.count == 0 ||
	   e.roll.selection.count >
		   ROLL_LIMIT {notice(e, "Select 1 to 4096 notes to copy"); return false}
	notes, first, last := selected_notes(e)
	if len(notes) == 0 {return false}
	delete(e.roll.clipboard)
	e.roll.clipboard = make([]Phrase_Note, len(notes))
	copy(e.roll.clipboard, notes)
	next := snap_advance(roll_snap(e), first, last)
	show_cursor(e, first if cut || next >= e.grid.pattern.length else next, notes[0].key)
	notice(e, fmt.tprintf("Copied %d notes   ·   Paste into the selected sound", len(notes)))
	return true
}

repeat_selection :: proc(e: ^Editor) {
	if e.roll.selection.count == 0 {notice(e, "Select notes to duplicate"); return}
	notes, first, last := selected_notes(e)
	if len(notes) == 0 {return}
	next := snap_advance(roll_snap(e), first, last)
	paste_phrase(e, notes, next, {cursor = true, tick = next, key = notes[0].key})
}

roll_mutation :: proc(
	e: ^Editor,
	d: Roll_Drag,
	remove := false,
	velocity := 0,
	to_shot := false,
	follow := Roll_Follow{},
) {
	if !active_roll(e) {return}
	selection := e.roll.selection
	if selection.count == 0 {return}
	if selection.count > ROLL_LIMIT {notice(e, "Select at most 4096 notes per edit", true); return}
	if d.mode == .Copy {
		notes, first, _ := selected_notes(e)
		if len(notes) == 0 {return}
		for &n in notes {n.key += d.dk}
		target := follow
		if !target.cursor {target = {
				cursor = true,
				tick   = first + d.dt,
				key    = notes[0].key,
			}}
		paste_phrase(e, notes, first + d.dt, target)
		return
	}
	p := e.grid.pattern
	sample := e.current.project.samples[e.grid.row].id
	occupied: map[[2]int]bool
	if d.mode == .Move {
		occupied = make(map[[2]int]bool, len(p.notes), context.temp_allocator)
		for n, i in p.notes {if n.sample == sample && !has_note(&selection, i) {occupied[{n.tick, n.key}] = true}}
	}
	batch := strings.builder_make(context.temp_allocator)
	for n, i in p.notes {
		if !has_note(&selection, i) || n.sample != sample {continue}
		cmd: string
		if remove {
			cmd = encode(struct {
				op, id, pattern: string,
			}{"note.remove", n.id, p.id})
		} else {
			v := transformed(n, d, p.length)
			if velocity != 0 {v.velocity = clamp(v.velocity + velocity, 1, 127)}
			if to_shot {v.duration = 0}
			if v == phrase_note(n) {continue}
			if d.mode == .Move &&
			   occupied[{v.tick, v.key}] {notice(e, "Another note starts at this pitch and time", true); return}
			cmd = note_cmd("note.update", n.id, p.id, n.sample, v)
		}
		if strings.builder_len(batch) > 0 {strings.write_byte(&batch, ',')}
		strings.write_string(&batch, cmd)
	}
	change := Roll_Result {
		focused = e.roll.focused,
		follow  = follow,
	}
	if !remove {change.selection = selection}
	edit_after(e, strings.to_string(batch), change, roll_done)
}

@(private)
Roll_Result :: struct {
	selection:          Note_Set,
	focused, transpose: bool,
	follow:             Roll_Follow,
}

@(private)
Roll_Follow :: struct {
	tick, key, length:                    int,
	cursor, fixed_pitch, toggle, preview: bool,
	first, resize:                        bool,
}

// The session keeps transform/update indices stable and appends inserts.
// Never update the cursor, audition a pitch or change the preferred length
// in anticipation of an edit that may still be rejected.
@(private)
roll_done :: proc(e: ^Editor, result: Roll_Result) {
	e.roll.selection = result.selection
	e.roll.focused = result.focused
	if result.transpose {focus_pitch(e)}
	f := result.follow
	if f.first {
		for n, i in e.grid.pattern.notes {
			if has_note(&e.roll.selection, i) {
				f.cursor, f.tick, f.key = true, n.tick, n.key
				if f.resize {remember_length(e, n.duration)}
				break
			}
		}
	}
	if f.cursor {show_cursor(e, f.tick, f.key, !f.fixed_pitch)}
	if f.length > 0 {remember_length(e, f.length)}
	if f.preview && e.device {preview(e, f.key)}
}

show_cursor :: proc(e: ^Editor, tick, key: int, reveal_pitch := true) {
	if !active_roll(e) {return}
	r := &e.roll
	g := &e.grid
	r.cursor = clamp(tick, 0, g.pattern.length - 1)
	r.pitch = clamp(key, 0, 127)
	r.focused = true
	first, last := visible_ticks(roll_window(e))
	if r.cursor < first || r.cursor >= last {
		if e.nav.piano.span > 0 {
			v := roll_window(e)
			v.first = f64(r.cursor) - v.span / 2
			set_roll_window(e, v)
		} else {
			g.page = clamp(r.cursor / bar_ticks(e), 0, max(0, pages(g) - roll_bars(e)))
			reindex(g, e.current.project)
		}
	}
	if reveal_pitch {
		visible := e.visible_keys if e.visible_keys > 0 else 13
		if axis := &e.nav.keys; axis.span > 0 {
			reveal_row(axis, 127 - r.pitch)
			e.base = 128 - visible - row_goal(axis)
		} else if r.pitch < e.base || r.pitch >= e.base + visible {
			e.base = clamp(r.pitch - visible / 2, 0, 128 - visible)
		}
	}
	g.column = min(r.cursor % bar_ticks(e) / STEP, max(0, page_steps(g) - 1))
}

roll_key :: proc(e: ^Editor, event: s.KeyboardEvent) -> bool {
	if !active_roll(e) {return false}
	key := event.key
	r := &e.roll
	p := e.grid.pattern
	first, last := visible_ticks(roll_window(e))
	shift := event.mod & s.KMOD_SHIFT != {}
	modifier := event.mod & (s.KMOD_GUI | s.KMOD_CTRL) != {}
	fine := event.mod & s.KMOD_ALT != {}
	if modifier {
		switch key {
		case s.K_A:
			r.selection = {}
			id := e.current.project.samples[e.grid.row].id
			for n, i in p.notes {
				if n.sample == id && (shift || (n.tick >= first && n.tick < last)) {
					mark_note(&r.selection, i)
				}
			}
			return true
		case s.K_C, s.K_X:
			if !event.repeat {if copy_selection(e, key == s.K_X) && key == s.K_X {roll_mutation(e, {}, true)}}
			return true
		case s.K_V:
			if !event.repeat && len(r.clipboard) > 0 {
				tick := r.cursor if r.focused else first
				grid := roll_snap(e)
				end := tick
				for n in r.clipboard {
					start := tick + n.tick
					end = max(
						end,
						start + (n.duration if n.duration > 0 else snap_width(grid, start)),
					)
				}
				next := snap_advance(grid, tick, end)
				paste_phrase(
					e,
					r.clipboard,
					tick,
					{
						cursor = true,
						tick = next if next < e.grid.pattern.length else tick,
						key = r.clipboard[0].key,
					},
				)
			}
			return true
		case s.K_B:
			if !event.repeat {repeat_selection(e)}
			return true
		case s.K_UP, s.K_DOWN:
		case:
			return false
		}
	}
	if !r.focused && r.selection.count == 0 {
		switch key {
		case s.K_RETURN, s.K_LEFT, s.K_RIGHT, s.K_UP, s.K_DOWN:
			show_cursor(e, first, clamp(e.base + max(1, e.visible_keys) / 2, 0, 127))
			return true
		}
	}
	step := 1 if fine else snap_ticks(e)
	switch key {
	case s.K_DELETE, s.K_BACKSPACE:
		if !event.repeat {roll_mutation(e, {}, true)}
		return true
	case s.K_RETURN:
		if event.repeat || r.selection.count > 1 {return true}
		if edit_busy(e) {
			q := step_intent(e, {op = .Pitch, row = e.grid.row})
			q.pitch = {
				r.cursor,
				r.pitch,
				default_velocity(e),
				min(length_ticks(e, r.cursor), p.length - r.cursor),
			}
			q.toggle = true
			queue_edit(e, q)
			return true
		}
		r.selection = {}
		sample := e.current.project.samples[e.grid.row].id
		for n, i in p.notes {
			if n.sample == sample &&
			   n.tick == r.cursor &&
			   n.key == r.pitch {mark_note(&r.selection, i); break}
		}
		follow := Roll_Follow {
			cursor = true,
			tick   = r.cursor,
			key    = r.pitch,
			toggle = true,
		}
		if r.selection.count > 0 {roll_mutation(e, {}, true, follow = follow)} else {
			n := [1]Phrase_Note {
				{
					0,
					r.pitch,
					default_velocity(e),
					min(length_ticks(e, r.cursor), p.length - r.cursor),
				},
			}
			follow.preview = true
			paste_phrase(e, n[:], r.cursor, follow)
		}
		return true
	case s.K_LEFT, s.K_RIGHT, s.K_UP, s.K_DOWN:
		dt, dk := 0, 0
		if key == s.K_LEFT {dt = -step}
		if key == s.K_RIGHT {dt = step}
		if dt != 0 && !fine {
			grid := roll_snap(e)
			if grid.bar % grid.step != 0 {
				// A resize moves the right edge, a nudge moves the onset.
				at := r.cursor
				if shift && r.selection.count > 0 {
					for n, i in p.notes {
						if !has_note(&r.selection, i) {continue}
						at = n.tick + (n.duration if n.duration > 0 else STEP)
						break
					}
				}
				slot := snap_slot(grid, at)
				next := slot + (1 if dt > 0 else -1)
				dt = snap_onset(grid, next) - snap_onset(grid, slot) if next >= 0 else -at
			}
		}
		if key == s.K_UP {dk = 1}
		if key == s.K_DOWN {dk = -1}
		if modifier {dk *= 12}
		if fine && dk != 0 && r.selection.count > 0 {
			roll_mutation(e, {}, velocity = dk)
			return true
		}
		if r.selection.count == 0 {
			show_cursor(e, r.cursor + dt, r.pitch + dk)
		} else {
			d := Roll_Drag {
				mode  = .Move,
				dt    = dt,
				dk    = dk,
				loose = fine,
			}
			if shift && dt != 0 {d.mode = .Resize; d.dd = dt; d.dt = 0}
			constrain(e, &d)
			roll_mutation(
				e,
				d,
				follow = {first = true, resize = d.mode == .Resize, preview = dk != 0},
			)
		}
		return true
	}
	return false
}
