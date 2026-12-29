package main

import "../../src/model"
import "core:fmt"
import "core:math"
import "core:slice"

// A gesture owns only a grid division. Never keep a pointer to a signature
// from a previous snapshot. Positive steps retain the fixed-grid fast path.
GRID_BAR :: -1
GRID_BEAT :: -2

arrangement_meters :: proc(e: ^Editor) -> model.Meter_Map {
	if e.current == nil || e.current.project == nil {return {base = e.grid.meter}}
	return model.meter_map(e.current.project)
}

arrangement_bar :: proc(e: ^Editor, tick: int) -> model.Bar {
	return model.bar_at(arrangement_meters(e), clamp(tick, 0, model.MAX_TICK))
}

arrangement_position :: proc(e: ^Editor, tick: int) -> string {
	b := arrangement_bar(e, tick)
	offset := tick - b.start
	return fmt.tprintf("%d:%d:%03d", b.number, offset / b.beat_ticks + 1, offset % b.beat_ticks)
}

arrangement_step :: proc(e: ^Editor, bar: bool) -> int {
	m := arrangement_meters(e)
	if len(m.points) > 0 {return GRID_BAR if bar else GRID_BEAT}
	return model.bar_ticks(m.base) if bar else model.beat_ticks(m.base)
}

// All divisions, including sixteenths, restart on a meter change. Cut the
// final cell at the new downbeat, even when there is just one tick left.
grid_cell :: proc(m: model.Meter_Map, tick, step: int) -> (left, right: int) {
	if step == 1 || len(m.points) == 0 && step > 0 {
		left = tick / step * step
		return left, left + step
	}
	b := model.bar_at(m, tick)
	if step == GRID_BAR {return b.start, b.end}
	unit := b.beat_ticks if step == GRID_BEAT else step
	left = b.start + (tick - b.start) / unit * unit
	return left, min(b.end, left + unit)
}

// Compare against the fractional pointer coordinate before rounding. For
// relative drags a half cell rounds away from the grabbed edge.
nearest_grid :: proc(m: model.Meter_Map, raw: f64, step: int, leftward := false) -> int {
	if raw <= 0 {return 0}
	left, right := grid_cell(m, min(int(raw), model.MAX_TICK), step)
	twice, middle := 2 * raw, f64(left + right)
	return left if twice < middle || leftward && twice == middle else right
}

// Follow the nearest line's displacement, preserving deliberately early or
// late starts. Resizes use the grabbed end, not the clip's onset.
grid_drag :: proc(e: ^Editor, start, dx, width, step: int) -> int {
	view := timeline_window(e)
	m := arrangement_meters(e)
	if step == 1 || len(m.points) == 0 {return start + time_delta(view, dx, width, step)}
	anchor := nearest_grid(m, f64(start), step)
	raw := f64(anchor) + f64(dx) * view.span / f64(max(1, width))
	return start + nearest_grid(m, raw, step, dx < 0) - anchor
}

// The shortest snapped resize is the first positive length with the
// grabbed end's offset. A shortened beat can be only a few ticks long.
grid_min_length :: proc(e: ^Editor, tick, length, step: int) -> int {
	m := arrangement_meters(e)
	if step == 1 || len(m.points) == 0 {return min(length, step)}
	end := tick + length
	offset := end - nearest_grid(m, f64(end), step)
	if tick < offset {return min(length, offset - tick)}
	_, next := grid_cell(m, min(tick - offset, model.MAX_TICK), step)
	return min(length, next + offset - tick)
}

grid_nudge :: proc(e: ^Editor, tick, dir: int) -> int {
	m, step := arrangement_meters(e), clip_grid(e)
	anchor := nearest_grid(m, f64(tick), step)
	if dir < 0 {
		if anchor <= 0 {return 0}
		prev, _ := grid_cell(m, min(anchor - 1, model.MAX_TICK), step)
		return tick + prev - anchor
	}
	if anchor >= model.MAX_TICK {return model.MAX_TICK}
	_, next := grid_cell(m, anchor, step)
	return tick + next - anchor
}

// Drop guides and envelopes can land on the last bar line even though
// clip onsets stop just before the right edge.
grid_limits :: proc(v: Time_Window) -> (int, int) {
	return int(math.ceil(v.first)), min(model.MAX_TICK, int(math.floor(v.first + v.span)))
}

visible_grid :: proc(e: ^Editor, view: Time_Window, raw: f64, step: int) -> (int, bool) {
	m := arrangement_meters(e)
	first, last := grid_limits(view)
	lo, hi := grid_cell(m, first, step)
	if lo < first {first = hi}
	last, _ = grid_cell(m, last, step)
	if first > last {return 0, false}
	return clamp(nearest_grid(m, raw, step), first, last), true
}

// A tick drawn between pixels owns the pixel on its left.
bar_under_pointer :: proc(e: ^Editor, x, width: int) -> model.Bar {
	right := time_at(timeline_window(e), x + 1, width)
	return arrangement_bar(e, int(math.ceil(right)) - 1)
}

// A new signature changes the snap grid, not the audio clock. Drop pending
// grid gestures and preserve an already-scrolled viewport in absolute ticks.
arrangement_meter_change :: proc(e: ^Editor, next: ^model.Project) -> bool {
	m := arrangement_meters(e)
	if model.resolved_meter(m.base) == model.resolved_meter(next.meter) &&
	   slice.equal(m.points, next.meter_points) {return false}
	#partial switch e.drag.action.op {
	case .Move, .Ruler, .Automation, .TempoMap, .Signature:
		cancel_drag(e)
	}
	e.nav.pending.changed -= {.Arrangement}
	if e.start > 0 && e.nav.timeline.span == 0 {e.nav.timeline = timeline_window(e)}
	return true
}

// The envelope and the arrangement share one set of downbeats. Within
// each meter run, align the density to its first bar. Jump to the next
// eligible bar or signature rather than walking millions of short bars.
Timeline_Ruler :: struct {
	m:                              model.Meter_Map,
	view:                           Time_Window,
	width, tick, limit, next_label: int,
}

timeline_ruler :: proc(e: ^Editor, view: Time_Window, width: int) -> Timeline_Ruler {
	_, limit := visible_ticks(view)
	return {arrangement_meters(e), view, max(1, width), int(view.first), limit, 0}
}

ruler_next :: proc(r: ^Timeline_Ruler) -> (bar: model.Bar, x: int, major: bool) {
	for r.tick < r.limit {
		b := model.bar_at(r.m, r.tick)
		if b.number == 0 {break}
		length := b.beat_ticks * b.meter.numerator
		minor_stride, label_stride := ruler_density(r.view, r.width, length)
		i := model.meter_index(r.m, r.tick)
		local := b.number - (r.m.points[i].bar if i >= 0 else 1)
		r.tick = b.start + (minor_stride - local % minor_stride) * length
		if i + 1 < len(r.m.points) {r.tick = min(r.tick, r.m.points[i + 1].tick)}
		if local % minor_stride != 0 {continue}
		x = time_x(r.view, b.start, r.width)
		// Dense runs of very short partial bars may share a pixel. A
		// longer bar spanning the skipped pixels still needs its beats.
		if len(r.m.points) > 0 && x >= 0 {
			r.tick = max(r.tick, int(time_at(r.view, x + 8, r.width)))
		}
		major = local % label_stride == 0 && x >= r.next_label
		if major {r.next_label = x + (60 if b.number >= 10000 else 36)}
		return b, x, major
	}
	return {}, 0, false
}
