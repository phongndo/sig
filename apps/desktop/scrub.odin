package main

import "../../src/model"
import "core:sync"

// The pointer owns the visible transport for a scrub. The callback consumes
// only the latest target at a block boundary, even on a high-rate mouse.
Seek_Source :: enum {
	Timeline,
	Line,
	Steps,
	Piano,
	Loudness,
	Waveform,
}
Scrub :: struct {
	original, frame, offset: int,
	loop:                    u64,
}

frame_to_tick :: proc(frame: int, tempo: $T) -> int {
	return max(0, model.tick_at_frame(frame, tempo, RATE))
}

// Project the frame directly. Rounding through a whole tick first can
// visibly step back one pixel while a user holds the line still.
playhead_x :: proc(frame, tempo, first, span, width: int) -> int {
	if span <= 0 || width <= 0 {return -1}
	scale :: RATE * 60000
	n := i128(frame) * i128(tempo) * model.PPQ - i128(first) * scale
	d := i128(span) * scale
	if n < 0 && frame < model.frame(first, tempo, RATE) {return -1}
	if n >= d && frame >= model.frame(first + span, tempo, RATE) {return width}
	return clamp(int((n * i128(width) + d / 2) / d), 0, width - 1)
}

display_frame :: proc(e: ^Editor) -> int {
	if e.drag.action.op == .Seek {return e.drag.scrub.frame}
	return transport_position(&e.rt)
}

// An empty score still has a ruler. Let a musician place the first take
// in silence. Once clips exist the transport stays inside the audible plan.
last_seek_frame :: proc(e: ^Editor) -> int {
	s := e.current
	if s.plan == nil {return -1}
	if len(s.project.clips) == 0 {
		return model.frame(int(timeline_limit(e)), model.clock(s.project), RATE)
	}
	return s.plan.length - 1
}

begin_scrub :: proc(c: ^Canvas, e: ^Editor, a: Action) {
	if last_seek_frame(e) < 0 {return}
	original := display_frame(e)
	e.drag = {
		action = a,
		x = c.mx,
		y = c.my,
		scrub = {original = original, frame = -1, loop = sync.atomic_load(&e.rt.loop_ticks)},
	}
	e.drag.action.op = .Seek
	if a.seek == .Line {e.drag.scrub.offset = c.mx - a.col}
	scrub_to(c, e)
}

scrub_to :: proc(c: ^Canvas, e: ^Editor) {
	d := &e.drag
	if d.action.seek == .Waveform {wave_seek(c, e); return}
	clock := model.clock(e.current.project)
	tempo := clock.base_milli
	if d.action.seek == .Loudness {
		j := e.measurement
		if j == nil || j.worker != nil || j.status.error || j.stats.frames <= 0 {return}
		local := measure_frame(c.mx, d.action.col, d.action.row, j.stats.frames)
		scrub_frame(e, j.start + local)
		return
	}
	width := max(1, c.w - LEFT - PAD)
	local := clamp(c.mx - d.scrub.offset - LEFT, 0, width)
	view := timeline_window(e)
	if d.action.seek == .Piano || d.action.seek == .Steps {
		if e.grid.clip == nil {return}
		if d.action.seek == .Steps {
			step := step_at(&e.grid, local, width)
			view = {
				first = f64(page_tick(&e.grid) + step * STEP),
			}
		} else {
			view = roll_window(e)
		}
		view.first += f64(e.grid.clip.tick)
	}
	// Convert directly to frames, retaining the sub-tick gesture position.
	target: int
	if len(clock.points) != 0 {
		target = sample_at_tick(clock, time_at(view, local, width))
	} else if view.first == f64(int(view.first)) && view.span == f64(int(view.span)) {
		denom := i128(width) * i128(tempo) * model.PPQ
		n := i128(int(view.first)) * i128(width) + i128(int(view.span)) * i128(local)
		target = int((n * 60000 * RATE + denom / 2) / denom)
	} else {
		target = int(
			time_at(view, local, width) * f64(RATE * 60000) / f64(tempo * model.PPQ) + 0.5,
		)
	}
	if d.action.seek == .Line && c.mx == d.x {target = d.scrub.original}
	scrub_frame(e, target)
}

@(private)
scrub_frame :: proc(e: ^Editor, target_frame: int) {
	d := &e.drag
	target := clamp(target_frame, 0, last_seek_frame(e))
	if d.scrub.frame == target {return}
	d.scrub.frame = target
	d.value = frame_to_tick(target, model.clock(e.current.project))
	set_scrub_loop(e, d.scrub.loop, target)
	transport_seek(&e.rt, target)
}

set_scrub_loop :: proc(e: ^Editor, original: u64, frame: int) {
	loop := original
	if loop != 0 {
		tempo := model.clock(e.current.project)
		if frame < model.frame(int(loop >> 32), tempo, RATE) ||
		   frame >= model.frame(int(loop & 0xffff_ffff), tempo, RATE) {loop = 0}
	}
	sync.atomic_store(&e.rt.loop_ticks, loop)
}

finish_scrub :: proc(e: ^Editor, cancel: bool) {
	s := e.drag.scrub
	from_graph := e.drag.action.seek == .Loudness
	e.drag = {}
	if cancel {
		sync.atomic_store(&e.rt.loop_ticks, s.loop)
		transport_seek(&e.rt, s.original)
	} else if s.frame >= 0 {
		if transport_running(&e.rt) {transport_seek(&e.rt, s.frame)}
		if from_graph {reveal_measure_position(e, s.frame)}
	}
}
