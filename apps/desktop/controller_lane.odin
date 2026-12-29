// MIDI CC, pitch bend and channel pressure are stepped, pattern-wide events.
// Keep the stored serial order independent of their order on screen.
package main

import "../../src/model"
import "core:math"
import "core:slice"
import s "vendor:sdl3"

Data_Lane :: enum {
	Velocity,
	Bend,
	Mod,
	Expression,
	Volume,
	Pressure,
	Pedal,
}
Lane_Info :: struct {
	title, kind, unit: string,
}

lane_info :: proc(k: Data_Lane) -> Lane_Info {
	lanes := [Data_Lane]Lane_Info {
		.Velocity   = {"Velocity", "", ""},
		.Bend       = {"Pitch bend", "bend", "Bend"},
		.Mod        = {"Modulation", "mod", "CC 1"},
		.Expression = {"Expression", "cc:11", "CC 11"},
		.Volume     = {"Volume", "cc:7", "CC 7"},
		.Pressure   = {"Pressure", "pressure", "Pressure"},
		.Pedal      = {"Sustain", "sustain", "CC 64"},
	}
	return lanes[k]
}

Controller_Point :: struct {
	tick:  int,
	index: int,
	value: int,
	phase: int,
}

Controller_View :: struct {
	lane, cached: Data_Lane,
	epoch:        u64,
	counts:       [Data_Lane]int,
	points:       [dynamic]Controller_Point,
}

Controller_Drag :: struct {
	pattern, id:     Mixer_Id,
	revision, phase: int,
	epoch:           u64,
	lane:            Data_Lane,
	fine, loose:     bool,
}

@(private)
point_before :: proc(a, b: Controller_Point) -> bool {
	if a.tick != b.tick {return a.tick < b.tick}
	if a.phase != b.phase {return a.phase < b.phase}
	return a.index < b.index
}

// Only the displayed lane needs a time index. Indices are valid for one
// grid epoch, never retained against replacement project data.
@(private)
index_lane :: proc(e: ^Editor) {
	g, d := &e.grid, &e.roll.data
	if g.pattern == nil || d.epoch == g.epoch && d.lane == d.cached {return}
	d.epoch, d.cached = g.epoch, d.lane
	d.counts = {}
	clear(&d.points)
	for event, i in g.pattern.expression {
		for k in Data_Lane {
			if event.kind != lane_info(k).kind {continue}
			d.counts[k] += 1
			if k == d.lane {
				append(
					&d.points,
					Controller_Point {
						event.tick,
						i,
						event.value,
						model.expression_order(event.phase),
					},
				)
			}
			break
		}
	}
	slice.sort_by(d.points[:], point_before)
}

@(private)
max_controller :: proc(k: Data_Lane) -> int {return 16383 if k == .Bend else 127}

@(private)
controller_y :: proc(l: Layout, k: Data_Lane, value: int) -> int {
	limit := max_controller(k)
	h := max(1, l.bottom - l.velocity - 20)
	return l.bottom - 10 - (value * h + limit / 2) / limit
}

@(private)
controller_value :: proc(l: Layout, k: Data_Lane, y: int) -> int {
	h := max(1, l.bottom - l.velocity - 20)
	v := (clamp(l.bottom - 10 - y, 0, h) * max_controller(k) + h / 2) / h
	if k == .Pedal {return 127 if v >= 64 else 0}
	if k == .Bend && abs(y - controller_y(l, k, 8192)) <= 1 {return 8192}
	return v
}

@(private)
controller_tick :: proc(c: ^Canvas, e: ^Editor, loose: bool) -> int {
	view := roll_window(e)
	first, _ := visible_ticks(view)
	last := min(e.grid.pattern.length, int(math.floor(view.first + view.span)))
	at := int(math.round(time_at(view, c.mx - LEFT, c.w - LEFT - PAD)))
	if !loose {at = nearest_onset(roll_snap(e), at)}
	return clamp(at, min(first, last), last)
}

@(private)
controller_current :: proc(e: ^Editor, d: ^Drag) -> bool {
	g, target := &e.grid, &d.control
	if d.action.op != .ControlPoint ||
	   !active_roll(e) ||
	   g.epoch != target.epoch ||
	   e.current.revision != target.revision ||
	   e.roll.data.lane != target.lane ||
	   g.pattern.id != listen_id(&target.pattern) {return false}
	return(
		d.row < 0 ||
		d.row < len(g.pattern.expression) &&
			g.pattern.expression[d.row].id == listen_id(&target.id) \
	)
}

controller_press :: proc(
	c: ^Canvas,
	e: ^Editor,
	d: ^Drag,
	mod: s.Keymod,
	right, double: bool,
) -> bool {
	if !active_roll(e) || e.roll.data.lane == .Velocity {return false}
	if edit_busy(e) {notice(e, "Saving…"); return false}
	g, lane := &e.grid, e.roll.data.lane
	d.control = {
		lane     = lane,
		pattern  = mix_id(g.pattern.id),
		revision = e.current.revision,
		epoch    = g.epoch,
		phase    = 2,
		loose    = mod & s.KMOD_ALT != {},
		fine     = mod & s.KMOD_SHIFT != {},
	}
	if d.row >= 0 {
		if d.row >= len(g.pattern.expression) {return false}
		v := g.pattern.expression[d.row]
		if v.kind != lane_info(lane).kind {return false}
		d.control.id, d.control.phase = mix_id(v.id), model.expression_order(v.phase)
		d.col, d.value = v.tick, v.value
		if right {controller_apply(e, d, true); return false}
		if double {
			d.value = model.expression_neutral(v.kind)
			controller_apply(e, d, false)
			return false
		}
	} else {
		if right {return false}
		d.col = controller_tick(c, e, d.control.loose)
		d.value = controller_value(layout(c, e), lane, c.my)
		// Redraw at an occupied grid time replaces the effective point.
		// Imported ties remain individually addressable via their handles.
		index_lane(e)
		for pt in e.roll.data.points {
			if pt.tick > d.col {break}
			if pt.tick == d.col {
				d.row, d.control.phase = pt.index, pt.phase
				d.control.id = mix_id(g.pattern.expression[d.row].id)
			}
		}
	}
	d.initial = d.value
	d.action.col = d.col
	if mod & (s.KMOD_CTRL | s.KMOD_GUI) != {} {point_editor_open(e, d); return false}
	return true
}

controller_move :: proc(c: ^Canvas, e: ^Editor, d: ^Drag, l: Layout) {
	if !controller_current(e, d) {cancel_drag(e); return}
	d.col, d.value = d.action.col, d.initial
	if abs(c.mx - d.x) >= 3 {d.col = controller_tick(c, e, d.control.loose)}
	if d.control.fine {
		d.value = clamp(d.initial + d.y - c.my, 0, max_controller(d.control.lane))
	} else if abs(c.my - d.y) >= 2 {
		d.value = controller_value(l, d.control.lane, c.my)
	}
}

// One undo step per completed gesture. All intermediate motion is local.
controller_apply :: proc(e: ^Editor, d: ^Drag, remove: bool) {
	if edit_busy(e) || !controller_current(e, d) {
		notice(e, "Pattern changed   ·   Edit the point again", true)
		return
	}
	p := e.grid.pattern
	phases := [3]string{"before", "attack", "after"}
	op, id, phase := "expression.insert", "", phases[d.control.phase / 2]
	if d.row >= 0 {
		old := p.expression[d.row]
		if remove {
			edit(e, encode(struct {
					op, pattern, id: string,
				}{"expression.remove", p.id, old.id}))
			return
		}
		if old.tick == d.col && old.value == d.value && old.phase == phase {return}
		op, id = "expression.update", old.id
	} else {
		if remove {return}
		id = fresh_id(p.expression, "cc", e.current.revision)
	}
	edit(e, encode(struct {
			op, pattern, id, kind, phase: string,
			tick, value:                  int,
		}{op, p.id, id, lane_info(d.control.lane).kind, phase, d.col, d.value}))
}
