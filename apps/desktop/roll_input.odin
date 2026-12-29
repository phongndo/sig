package main

import "../../src/model"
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
			tick := g.page * model.BAR + a.col * snap_ticks(e)
			if loose {tick = roll_tick(c, e, c.mx)}
			if tick >= g.pattern.length {return}
			r.selection = {}
			length := min(length_ticks(e), g.pattern.length - tick)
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
	step := 1 if r.loose else snap_ticks(e)
	dx, dy := c.mx - d.x, c.my - d.y
	raw := time_delta(roll_window(e), dx, c.w - LEFT - PAD, 1)
	pitch :=
		clamp(e.base, 0, 128 - l.keys) +
		l.keys -
		1 -
		clamp((c.my - l.pad_top) / l.height, 0, l.keys - 1)
	switch r.mode {
	case .None:
	case .Marquee:
		x := clamp(c.mx, LEFT, c.w - PAD)
		y := clamp(c.my, l.pad_top, l.pad_top + l.keys * l.height)
		r.box = {min(x, d.x), min(y, d.y), abs(x - d.x) + 1, abs(y - d.y) + 1}
	case .Write:
		if abs(dx) > 2 {
			// Dragging spans whole cells, with the anchor remaining fixed.
			end := roll_tick(c, e, c.mx)
			end = nearest(end, step)
			r.duration = clamp(
				end - r.anchor,
				min(step, g.pattern.length - r.anchor),
				g.pattern.length - r.anchor,
			)
		}
		if abs(dy) > 2 {d.row = pitch}
	case .Move, .Copy:
		r.dk = pitch - d.action.row if abs(dy) > 2 else 0
		r.dt = nearest(raw, step)
		constrain(e, r)
	case .Resize:
		base := r.duration if r.duration > 0 else min(STEP, g.pattern.length - r.anchor)
		// Never make a short or off-grid note shorter on a rightward drag.
		target := nearest(base + raw, step)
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
		items := [1]Phrase_Note{{0, d.row, default_velocity(e), drag.duration}}
		if paste_phrase(e, items[:], drag.anchor) {
			show_cursor(e, drag.anchor, d.row)
			remember_length(e, drag.duration)
		}
	case .Resize:
		n := p.notes[d.action.delta]
		if d.moved {
			revision := e.current.revision
			roll_mutation(e, drag)
			if e.current.revision == revision {return}
			n = e.grid.pattern.notes[d.action.delta]
		}
		remember_length(e, n.duration)
	case .Copy, .Move:
		n := p.notes[d.action.delta]
		if !d.moved {
			if r.selection.count > 1 &&
			   drag.mode == .Move {r.selection = {}; mark_note(&r.selection, d.action.delta)}
			return
		}
		if drag.dt == 0 && drag.dk == 0 {return}
		revision := e.current.revision
		roll_mutation(e, drag)
		if e.current.revision != revision {show_cursor(e, n.tick + drag.dt, n.key + drag.dk)}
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
			unit(r.duration),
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
		return fmt.tprintf("Length    %s    ·    %d ticks", unit(base + r.dd), base + r.dd)
	case .Marquee:
		return "Select notes   ·   Shift to add   ·   Esc to cancel"
	}
	return ""
}

set_wave_loop :: proc(e: ^Editor, from, to: int) {
	if len(e.grid.rows) == 0 {return}
	sample := e.current.project.samples[e.grid.row]
	if sample.loop_start == from && sample.loop_end == to {return}
	rev := e.current.revision
	edit(e, encode(struct {
			op, sample:           string,
			loop_start, loop_end: int,
		}{"sample.loop", sample.id, from, to}))
	if e.current.revision != rev && to > 0 {
		e.hold = true
		notice(e, "Sustain loop saved   ·   Play with Keys or draw a held note")
	}
}
