package main

import "../../src/model"
import "core:fmt"
import "core:math"
import s "vendor:sdl3"

// Stable IDs and musical positions only. A plan or project can retire while
// the pointer still belongs to a drag. No captured slice belongs to a slot.
Automation :: struct {
	track:                            Mixer_Id,
	open, pan, step, focus, selected: bool,
	tick:                             int,
}

Automation_Op :: enum {
	Toggle,
	Gain,
	Pan,
	Previous,
	Next,
	Shape,
	Bypass,
	Point,
}

Automation_Drag :: struct {
	track:                 Mixer_Id,
	pan:                   bool,
	revision, index, step: int,
	insert, fine, stepped: bool,
	start_tick, tick:      int,
	start_value, value:    f64,
}

automation_action :: proc(op: Automation_Op, row := -1, index := -1) -> Action {
	return {op = .Automation, delta = int(op), row = row, col = index}
}

automation_parameter :: proc(pan: bool) -> string {
	return "pan" if pan else "gain_db"
}

automation_row :: proc(e: ^Editor) -> int {
	return model.index(e.current.project.tracks, listen_id(&e.automation.track))
}

automation_track :: proc(e: ^Editor, i: int) {
	p := e.current.project
	if i < 0 || i >= len(p.tracks) {return}
	u := &e.automation
	if listen_id(&u.track) != p.tracks[i].id {u.selected = false}
	u.track = mix_id(p.tracks[i].id)
}

automation_current :: proc(e: ^Editor) -> model.Automation_Lane {
	u := &e.automation
	id, parameter := listen_id(&u.track), automation_parameter(u.pan)
	lane, found := model.automation_lane(e.current.project, id, parameter)
	if !found {return {track = id, parameter = parameter}}
	return lane
}

automation_refresh :: proc(e: ^Editor) {
	u := &e.automation
	u.selected = false
	if u.open && automation_row(e) < 0 {u^ = {}}
}

// All channel readouts share a quantized display value and one drag state.
// Persistent base values stay intact when a live override is released.
strip_reading :: proc(e: ^Editor, row: int, pan: bool) -> (v: int, automated, dragging: bool) {
	p := e.current.project
	t := p.tracks[row]
	axis := automation_parameter(pan)
	lane, ok := model.automation_lane(p, t.id, axis)
	automated = ok && !lane.bypassed
	op := Operation.Pan if pan else Operation.Fader
	dragging = e.drag.action.op == op && e.drag.action.row == row
	if dragging {return e.drag.value, automated, true}
	value := t.pan if pan else t.gain_db
	if automated {value = automation_value(lane.points, e.tick, value)}
	v = int(math.round(value * (100 if pan else 10)))
	return
}

automation_value :: proc(points: []model.Automation_Point, tick: int, base: f64) -> f64 {
	i := model.point_lower_bound(points, tick)
	if i < len(points) && points[i].tick == tick {return points[i].value}
	if i == 0 {return base}
	p := points[i - 1]
	if p.shape == "step" || i == len(points) {return p.value}
	next := points[i]
	return p.value + (next.value - p.value) * f64(tick - p.tick) / f64(next.tick - p.tick)
}

automation_selection :: proc(u: ^Automation, points: []model.Automation_Point) -> int {
	if !u.selected {return -1}
	i := model.point_lower_bound(points, u.tick)
	return i if i < len(points) && points[i].tick == u.tick else -1
}

// A temporary copy exists only while previewing a drag.
// The model enforces the joint point and path gain budgets on commit.
automation_change :: proc(
	points: []model.Automation_Point,
	d: Automation_Drag,
) -> []model.Automation_Point {
	i := d.index
	after := i if d.insert else i + 1
	out := make([]model.Automation_Point, len(points) + int(d.insert), context.temp_allocator)
	copy(out[:i], points[:i])
	out[i] = {d.tick, d.value, "step" if d.stepped else "linear"}
	copy(out[i + 1:], points[after:])
	return out
}

Automation_Selection :: struct {
	track: Mixer_Id,
	pan:   bool,
	tick:  int,
}

automation_committed :: proc(e: ^Editor, selection: Automation_Selection) {
	u := &e.automation
	if !u.open || u.track != selection.track || u.pan != selection.pan {return}
	u.tick, u.selected = selection.tick, selection.tick >= 0
	if !u.selected {return}
	v := timeline_window(e)
	if f64(u.tick) < v.first || f64(u.tick) > v.first + v.span {
		v.first = f64(u.tick) - v.span * 0.5
		set_timeline(e, v)
	}
}

automation_edit :: proc(e: ^Editor, commands: string, tick: int) {
	selection := Automation_Selection{e.automation.track, e.automation.pan, tick}
	edit_after(e, commands, selection, automation_committed)
}

// A point move cannot cross its neighbours. Only its old and new positions
// lie inside this half-open replacement, even at the last timeline tick.
automation_write_range :: proc(
	e: ^Editor,
	lane: model.Automation_Lane,
	start, end: int,
	points: []model.Automation_Point,
	selected: int,
) {
	automation_edit(e, encode(struct {
			op, track, parameter: string,
			start_tick, end_tick: int,
			points:               []model.Automation_Point,
		}{"automation.splice", lane.track, lane.parameter, start, end, points}), selected)
}

automation_commit :: proc(e: ^Editor, lane: model.Automation_Lane, d: Automation_Drag) {
	old := d.tick if d.insert else lane.points[d.index].tick
	point := [1]model.Automation_Point{{d.tick, d.value, "step" if d.stepped else "linear"}}
	automation_write_range(e, lane, min(old, d.tick), max(old, d.tick) + 1, point[:], d.tick)
}

automation_delete :: proc(e: ^Editor, lane: model.Automation_Lane, i: int) {
	if i < 0 || i >= len(lane.points) {return}
	tick := lane.points[i].tick
	automation_write_range(e, lane, tick, tick + 1, lane.points[i:i], -1)
}

automation_dispatch :: proc(e: ^Editor, a: Action) {
	u, p := &e.automation, e.current.project
	if len(p.tracks) == 0 {return}
	op := Automation_Op(a.delta)
	row := automation_row(e)
	if op == .Toggle {
		if u.open && (!e.space.ready || e.space.geometry.visible[.Arrangement]) {
			u.open, u.focus, u.selected = false, false, false
			return
		}
		if e.space.focus == .Mixer {row = mix_channel(e).row} else if e.grid.track != nil {
			row = model.index(p.tracks, e.grid.track.id)
		}
		row = max(0, row)
	} else if op == .Gain || op == .Pan {
		row = a.row
		pan := op == .Pan
		if u.pan != pan {u.selected = false}
		u.pan = pan
	} else if !u.open || row < 0 {return}
	u.focus = true
	switch op {
	case .Toggle, .Gain, .Pan, .Previous, .Next:
		if op == .Previous {row -= 1}
		if op == .Next {row += 1}
		if row < 0 || row >= len(p.tracks) {return}
		u.open = true
		automation_track(e, row)
		reveal_panel(e, .Arrangement)
		reveal_track(e, row)
		notice(e, "")
	case .Shape:
		lane := automation_current(e)
		i := automation_selection(u, lane.points)
		if i < 0 {u.step = !u.step; return}
		pt := lane.points[i]
		d := Automation_Drag {
			index   = i,
			tick    = pt.tick,
			value   = pt.value,
			stepped = pt.shape != "step",
		}
		automation_commit(e, lane, d)
	case .Bypass:
		lane := automation_current(e)
		if len(lane.points) == 0 {return}
		tick := u.tick if u.selected else -1
		automation_edit(e, encode(struct {
				op, track, parameter: string,
				value:                bool,
			}{"automation.bypass", lane.track, lane.parameter, !lane.bypassed}), tick)
	case .Point:
	}
}

automation_clamp :: proc(v: f64, pan: bool) -> f64 {
	if pan {return clamp(math.round(v * 100) / 100, -1, 1)}
	return clamp(math.round(v * 10) / 10, -120, 12)
}

automation_move :: proc(points: []model.Automation_Point, d: ^Automation_Drag, tick: int) {
	i := d.index
	minimum := points[i - 1].tick + 1 if i > 0 else 0
	next := i if d.insert else i + 1
	maximum := points[next].tick - 1 if next < len(points) else model.MAX_TICK
	d.tick = clamp(tick, minimum, maximum)
}

// Unlike clip onsets, an envelope can end exactly on the last bar line.
// Keep both boundaries reachable when zoom hides the adjacent bars.
automation_ticks :: proc(v: Time_Window) -> (int, int) {
	return int(math.ceil(v.first)), min(model.MAX_TICK, int(math.floor(v.first + v.span)))
}

automation_tick :: proc(c: ^Canvas, e: ^Editor, step: int) -> int {
	lo, hi := automation_ticks(timeline_window(e))
	return clamp(ruler_tick(c, e, c.mx, step), lo, hi)
}

automation_press :: proc(c: ^Canvas, e: ^Editor, d: ^Drag, right: bool, mod: s.Keymod) {
	u := &e.automation
	if !u.open || d.row != automation_row(e) {return}
	u.focus = true
	lane := automation_current(e)
	points := lane.points
	i := d.col
	if right {automation_delete(e, lane, i); return}
	if i >= len(points) {return}
	g := &d.automation
	g.track, g.pan = u.track, u.pan
	g.revision, g.step = e.current.revision, clip_step(e, mod)
	g.fine = mod & s.KMOD_SHIFT != {}
	if i < 0 {
		g.tick = automation_tick(c, e, g.step)
		i = model.point_lower_bound(points, g.tick)
		g.insert = i == len(points) || points[i].tick != g.tick
		if g.insert &&
		   len(points) >=
			   model.MAX_LANE_POINTS {notice(e, "This lane already has 2048 points", true); return}
		g.value = automation_at_y(automation_plot(c, layout(c, e)), c.my, u.pan)
		g.stepped = u.step if g.insert else points[i].shape == "step"
	} else {
		g.tick, g.value = points[i].tick, points[i].value
		g.stepped = points[i].shape == "step"
	}
	g.index, g.start_tick, g.start_value = i, g.tick, g.value
	e.drag = d^
}

automation_valid :: proc(e: ^Editor, d: Drag) -> bool {
	return(
		e.automation.open &&
		e.current != nil &&
		d.automation.revision == e.current.revision &&
		d.automation.track == e.automation.track &&
		d.automation.pan == e.automation.pan &&
		d.row == automation_row(e) \
	)
}

automation_motion :: proc(c: ^Canvas, e: ^Editor) {
	d := &e.drag
	if !automation_valid(e, d^) {cancel_drag(e); return}
	g := &d.automation
	b := automation_plot(c, layout(c, e))
	dx, dy := clamp(c.mx, b.x, b.x + b.w) - d.x, c.my - d.y
	points := automation_current(e).points
	view := timeline_window(e)
	lo, hi := automation_ticks(view)
	automation_move(points, g, clamp(g.start_tick + time_delta(view, dx, b.w, g.step), lo, hi))
	pan := e.automation.pan
	if dy == 0 {g.value = g.start_value} else if g.fine {
		step: f64 = 0.01 if pan else 0.1
		g.value = automation_clamp(g.start_value - f64(dy) * step, pan)
	} else {g.value = automation_at(
			automation_fraction(g.start_value, pan) + f64(dy) / f64(b.h),
			pan,
		)}
}

automation_finish :: proc(e: ^Editor, d: Drag) {
	if !automation_valid(e, d) {return}
	g := d.automation
	lane := automation_current(e)
	if !g.insert && lane.points[g.index].tick == g.tick && lane.points[g.index].value == g.value {
		e.automation.tick, e.automation.selected = g.tick, true
		return
	}
	automation_commit(e, lane, g)
}

automation_key :: proc(e: ^Editor, event: s.KeyboardEvent) -> bool {
	u := &e.automation
	if !u.open ||
	   !u.focus ||
	   e.menu ||
	   e.roll.menu != .Closed ||
	   e.space.ready &&
		   (e.space.focus != .Arrangement || !e.space.geometry.visible[.Arrangement]) ||
	   event.mod & (s.KMOD_CTRL | s.KMOD_GUI) != {} {return false}
	lane := automation_current(e)
	i := automation_selection(u, lane.points)
	if event.mod & s.KMOD_ALT != {} {
		if event.key != s.K_LEFT && event.key != s.K_RIGHT {return false}
		if len(lane.points) > 0 {
			next := i + (1 if event.key == s.K_RIGHT else -1)
			if i < 0 {
				next = model.point_lower_bound(lane.points, e.tick)
				if event.key == s.K_LEFT {next -= 1}
			}
			pt := lane.points[clamp(next, 0, len(lane.points) - 1)]
			automation_committed(e, {u.track, u.pan, pt.tick})
		}
		return true
	}
	if event.key == s.K_ESCAPE {
		if i >= 0 {u.selected = false} else {u.open, u.focus = false, false}
		return true
	}
	if event.key == s.K_DELETE || event.key == s.K_BACKSPACE {
		if !event.repeat {automation_delete(e, lane, i)}
		return true
	}
	if event.key == s.K_HOME || event.key == s.K_END {
		if len(lane.points) > 0 {
			k := 0 if event.key == s.K_HOME else len(lane.points) - 1
			automation_committed(e, {u.track, u.pan, lane.points[k].tick})
		}
		return true
	}
	if event.key != s.K_LEFT &&
	   event.key != s.K_RIGHT &&
	   event.key != s.K_UP &&
	   event.key != s.K_DOWN {return false}
	if i < 0 {
		if len(lane.points) > 0 {
			next := min(len(lane.points) - 1, model.point_lower_bound(lane.points, e.tick))
			automation_committed(e, {u.track, u.pan, lane.points[next].tick})
		}
		return true
	}
	pt := lane.points[i]
	d := Automation_Drag {
		index   = i,
		tick    = pt.tick,
		value   = pt.value,
		stepped = pt.shape == "step",
	}
	coarse := event.mod & s.KMOD_SHIFT != {}
	dir := -1 if event.key == s.K_LEFT || event.key == s.K_DOWN else 1
	if event.key == s.K_LEFT || event.key == s.K_RIGHT {
		automation_move(lane.points, &d, pt.tick + dir * (clip_grid(e) if coarse else 1))
	} else {
		unit := 0.01 if u.pan else 0.1
		d.value = automation_clamp(d.value + f64(dir) * unit * (10 if coarse else 1), u.pan)
	}
	if d.value != pt.value || d.tick != pt.tick {
		automation_commit(e, lane, d)
	}
	return true
}

automation_position :: proc(e: ^Editor, tick: int) -> string {
	bar, beat := bar_ticks(e), beat_ticks(e)
	return fmt.tprintf("%d:%d:%03d", tick / bar + 1, tick % bar / beat + 1, tick % beat)
}
