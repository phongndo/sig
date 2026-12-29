package main

import "core:fmt"
import s "vendor:sdl3"

begin_note :: proc(c: ^Canvas, e: ^Editor, d: ^Drag, right: bool, mod: s.Keymod) {
	if !active_roll(e) {return}
	a := d.action
	g, r := &e.grid, &e.roll
	add := mod & (s.KMOD_GUI | s.KMOD_CTRL) != {}
	duplicate := mod & s.KMOD_SHIFT != {}
	loose := mod & s.KMOD_ALT != {}
	if a.delta >= len(g.pattern.notes) {return}
	if a.delta >= 0 {
		n := g.pattern.notes[a.delta]
		if n.sample != e.current.project.samples[g.row].id {return}
		if !right {remember_length(e, n.duration)}
		r.pitch = n.key
		r.cursor = n.tick
		r.focused = true
		if right {
			r.selection = {}
			mark_note(&r.selection, a.delta)
			roll_mutation(e, {}, true)
			return
		}
		if add {
			mark_note(&r.selection, a.delta, !has_note(&r.selection, a.delta))
			return
		}
		if !has_note(&r.selection, a.delta) {
			r.selection = {}
			mark_note(&r.selection, a.delta)
		}
		d.roll = {
			mode     = .Move,
			anchor   = n.tick,
			duration = n.duration,
			loose    = loose,
		}
		if a.op == .ResizeNote {d.roll.mode = .Resize}
		if duplicate {d.roll.mode = .Copy}
		if e.device && d.roll.mode != .Resize {preview(e, n.key)}
	} else {
		if right {return}
		if add || duplicate {
			d.roll = {
				mode = .Marquee,
				add  = duplicate,
				box  = {c.mx, c.my, 1, 1},
			}
		} else {
			grid := roll_snap(e)
			tick := snap_onset(grid, g.page * grid.count + a.col)
			if loose {tick = roll_tick(c, e, c.mx)}
			if tick >= g.pattern.length {return}
			r.selection = {}
			length := min(length_ticks(e, tick), g.pattern.length - tick)
			d.roll = {
				mode     = .Write,
				anchor   = tick,
				duration = length,
				loose    = loose,
			}
			r.cursor, r.pitch, r.focused = tick, a.row, true
			if e.device {preview(e, a.row)}
		}
	}
	e.drag = d^
}

drag_note :: proc(c: ^Canvas, e: ^Editor, l: Layout) {
	d := &e.drag
	g := &e.grid
	r := &d.roll
	grid := roll_snap(e)
	step := 1 if r.loose else grid.step
	dx, dy := c.mx - d.x, c.my - d.y
	raw := time_delta(roll_window(e), dx, c.w - LEFT - PAD, 1)
	rows := key_window(e, l.pad_top, l.height)
	pitch := 127 - row_at(rows, c.my)
	switch r.mode {
	case .None:
	case .Marquee:
		x := clamp(c.mx, LEFT, c.w - PAD)
		y := clamp(c.my, l.pad_top, max(l.pad_top, l.velocity - 1))
		r.box = {min(x, d.x), min(y, d.y), abs(x - d.x) + 1, abs(y - d.y) + 1}
	case .Write:
		if abs(dx) > 2 {
			// Dragging spans whole cells, with the anchor remaining fixed.
			end := roll_tick(c, e, c.mx)
			if !r.loose {end = nearest_onset(grid, end)}
			minimum := step
			if !r.loose {minimum = snap_onset(grid, snap_slot(grid, r.anchor) + 1) - r.anchor}
			r.duration = clamp(
				end - r.anchor,
				min(minimum, g.pattern.length - r.anchor),
				g.pattern.length - r.anchor,
			)
		}
		if abs(dy) > 2 {d.row = pitch}
	case .Move, .Copy:
		r.dk = pitch - d.action.row if abs(dy) > 2 else 0
		r.dt = nearest(raw, step)
		if !r.loose && grid.bar % step != 0 {
			r.dt = nearest_onset(grid, r.anchor + raw) - nearest_onset(grid, r.anchor)
		}
		constrain(e, r)
	case .Resize:
		base := r.duration if r.duration > 0 else min(STEP, g.pattern.length - r.anchor)
		// Never make a short or off-grid note shorter on a rightward drag.
		target := nearest(base + raw, step)
		if !r.loose && grid.bar % step != 0 {
			target = nearest_onset(grid, r.anchor + base + raw) - r.anchor
		}
		r.dd = max(0, target - base) if raw > 0 else min(0, target - base)
		if raw == 0 {r.dd = 0}
		constrain(e, r)
	}
}

finish_note :: proc(e: ^Editor, d: Drag) {
	if !active_roll(e) {return}
	g, r := &e.grid, &e.roll
	p := g.pattern
	drag := d.roll
	if (drag.mode == .Move || drag.mode == .Copy || drag.mode == .Resize) &&
	   (d.action.delta < 0 || d.action.delta >= len(p.notes)) {return}
	switch drag.mode {
	case .None:
	case .Marquee:
		if !drag.add {r.selection = {}}
		if d.moved {
			id := e.current.project.samples[g.row].id
			for n, i in p.notes {
				if n.sample == id &&
				   hit_box(e, n.tick, n.key, n.duration, drag.box) {mark_note(&r.selection, i)}
			}
		}
		r.focused = false
	case .Write:
		if edit_busy(e) {
			q := step_intent(e, {op = .Pitch, row = e.grid.row})
			q.pitch = {drag.anchor, d.row, default_velocity(e), drag.duration}
			queue_edit(e, q)
			return
		}
		items := [1]Phrase_Note{{0, d.row, default_velocity(e), drag.duration}}
		paste_phrase(
			e,
			items[:],
			drag.anchor,
			{
				cursor = true,
				tick = drag.anchor,
				key = d.row,
				fixed_pitch = true,
				length = drag.duration,
			},
		)
	case .Resize:
		n := p.notes[d.action.delta]
		if d.moved {
			roll_mutation(e, drag, follow = {length = transformed(n, drag, p.length).duration})
		} else {remember_length(e, n.duration)}
	case .Copy, .Move:
		n := p.notes[d.action.delta]
		if !d.moved {
			if r.selection.count > 1 &&
			   drag.mode == .Move {r.selection = {}; mark_note(&r.selection, d.action.delta)}
			return
		}
		if drag.dt == 0 && drag.dk == 0 {return}
		roll_mutation(
			e,
			drag,
			follow = {
				cursor = true,
				tick = n.tick + drag.dt,
				key = n.key + drag.dk,
				fixed_pitch = true,
			},
		)
	}
}

roll_feedback :: proc(e: ^Editor) -> string {
	d := &e.drag
	r := &d.roll
	n := e.roll.selection.count
	switch r.mode {
	case .None:
		return ""
	case .Write:
		return fmt.tprintf(
			"%s    ·    %s    ·    Tick %d",
			key_name(d.row),
			unit(r.duration, bar_ticks(e)),
			r.anchor,
		)
	case .Move, .Copy:
		return fmt.tprintf(
			"%s %d    ·    %+d ticks    ·    %+d semitones",
			"Copy" if r.mode == .Copy else "Move",
			n,
			r.dt,
			r.dk,
		)
	case .Resize:
		base := r.duration if r.duration > 0 else min(STEP, e.grid.pattern.length - r.anchor)
		return fmt.tprintf(
			"Length    %s    ·    %d ticks",
			unit(base + r.dd, bar_ticks(e)),
			base + r.dd,
		)
	case .Marquee:
		return "Select notes   ·   Shift to add   ·   Esc to cancel"
	}
	return ""
}

set_wave_loop :: proc(e: ^Editor, from, to: int) {
	if len(e.grid.rows) == 0 {return}
	sample := e.current.project.samples[e.grid.row]
	if sample.loop_start == from && sample.loop_end == to {return}
	edit_after(e, encode(struct {
			op, sample:           string,
			loop_start, loop_end: int,
		}{"sample.loop", sample.id, from, to}), to, loop_done)
}

@(private)
loop_done :: proc(e: ^Editor, to: int) {
	if to > 0 {
		e.hold = true
		notice(e, "Sustain loop saved   ·   Play with Keys or draw a held note")
	}
}
