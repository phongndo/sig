package main

import "../../src/model"
import "core:fmt"
import "core:math"
import s "vendor:sdl3"

// Keep selection and document ownership with the current snapshot until
// button-up. A gesture contains only integers from the displayed revision.
Clip_Mode :: enum {
	None,
	Move,
	Copy,
	Link,
	Resize,
	Draw,
	Bar,
	Open,
}
Clip_Drag :: struct {
	mode:                            Clip_Mode,
	toggle_take:                     bool,
	revision, step, length, minimum: int,
	audio:                           Audio_Drag,
}

@(private)
clip_step :: proc(e: ^Editor, mod: s.Keymod) -> int {
	if mod & (s.KMOD_GUI | s.KMOD_CTRL) != {} {return 1}
	return clip_grid(e)
}

// Plain clicks in an empty lane still scrub. A double-click takes the bar
// containing the pointer, even when its left edge fell between pixels.
begin_blank :: proc(c: ^Canvas, e: ^Editor, d: ^Drag, mod: s.Keymod, double: bool) -> bool {
	if d.action.seek != .Timeline && d.action.seek != .Line {return false}
	if !double && mod & s.KMOD_SHIFT == {} {return false}
	l := layout(c, e)
	if c.my < LANES || c.my >= l.split || l.lane <= 0 || e.bars <= 0 {return false}
	rows := row_window(track_rows(e, l), LANES, len(e.current.project.tracks))
	if rows.end == 0 || c.my >= row_y(rows, rows.end) {return false}
	track := row_at(rows, c.my)
	step := clip_step(e, mod)
	tick := ruler_tick(c, e, c.mx, step)
	d.clip = {
		mode     = .Draw,
		revision = e.current.revision,
		step     = step,
	}
	if double {
		width := max(1, c.w - LEFT - PAD)
		tick = cell_tick(timeline_window(e), c.mx - LEFT, width, bar_ticks(e))
		d.clip.mode = .Bar
		d.clip.length = bar_ticks(e)
	}
	d.action = {
		op    = .Move,
		row   = track,
		col   = -1,
		delta = tick,
	}
	d.row, d.value = track, tick
	e.drag = d^
	return true
}

begin_clip :: proc(c: ^Canvas, e: ^Editor, d: ^Drag, right: bool, mod: s.Keymod, double: bool) {
	p := e.current.project
	i := d.action.col
	if i < 0 || i >= len(p.clips) {return}
	if right {
		if e.grid.clip_index != i {select_clip(e, i)}
		dispatch(e, {op = .ClipMute})
		return
	}
	if mod & (s.KMOD_SHIFT | s.KMOD_ALT | s.KMOD_CTRL | s.KMOD_GUI) != {} {d.action.blend = false}
	if d.action.seek == .Line &&
	   !d.action.blend &&
	   !double &&
	   mod & (s.KMOD_SHIFT | s.KMOD_ALT | s.KMOD_CTRL | s.KMOD_GUI) == {} {
		begin_scrub(c, e, {op = .Seek, seek = .Line, col = timeline_head(c, e)})
		return
	}
	src := p.clips[i]
	pi := model.index(p.patterns, src.pattern)
	pat := &p.patterns[pi]
	d.action.row = model.index(p.tracks, src.track)
	d.action.delta = src.tick
	d.row, d.value = d.action.row, src.tick
	d.clip = {
		mode        = .Move,
		toggle_take = d.action.take_header && mod & s.KMOD_SHIFT != {} && mod & (s.KMOD_ALT | s.KMOD_CTRL | s.KMOD_GUI) == {},
		revision    = e.current.revision,
		step        = clip_step(e, mod),
		length      = model.clip_length(p, src, pat.length),
	}
	if d.action.audio_edge != .None {
		if trim_locked(e, d.action.audio_edge) {notice(e, LOCKED_TAKE_HINT, true); return}
		a := clip_audio(e, src, pi)
		if a.rate == 0 || e.grid.clip_index != i {return}
		d.clip.mode = .Resize
		fine := mod & (s.KMOD_CTRL | s.KMOD_GUI) != {}
		d.clip.audio = audio_drag(c, e, a, d.action.audio_edge, fine)
	} else if mod & s.KMOD_ALT != {} {
		d.clip.mode = .Link if mod & s.KMOD_SHIFT != {} else .Copy
	} else if double && !d.clip.toggle_take && !d.action.blend {
		d.clip.mode = .Open
	} else if d.action.grip {
		d.clip.mode = .Resize
		d.initial = pat.length
		for note in pat.notes {d.clip.minimum = max(d.clip.minimum, note.tick + max(1, note.duration))}
	}
	e.drag = d^
}

drag_clip :: proc(c: ^Canvas, e: ^Editor, l: Layout) {
	d := &e.drag
	g := &d.clip
	if g.mode == .None {return}
	if a := &g.audio; a.edge != .None {
		dx := clamp(c.mx, LEFT, c.w - PAD) - d.x
		if a.edge == .FadeOut {dx = -dx}
		delta := int(math.round(f64(dx) * a.frames_per_point))
		a.value = clamp(a.initial + delta, a.lo, a.hi)
		return
	}
	w := max(1, c.w - LEFT - PAD)
	// Snap the displacement, preserving intentional off-grid timing.
	// Round only once, on the same scale as the pointer displacement.
	delta := time_delta(timeline_window(e), clamp(c.mx, LEFT, c.w - PAD) - d.x, w, g.step)
	switch g.mode {
	case .None, .Open, .Bar:
	case .Draw:
		end := ruler_tick(c, e, c.mx, g.step)
		d.value = min(d.action.delta, end)
		g.length = abs(end - d.action.delta)
	case .Resize:
		g.length = clamp(d.initial + delta, min(d.initial, g.step), model.MAX_TICK - d.value)
	case .Move, .Copy, .Link:
		d.value = clamp(d.action.delta + delta, 0, model.MAX_TICK - g.length)
		rows := row_window(track_rows(e, l), LANES, len(e.current.project.tracks))
		if rows.end > 0 {d.row = row_at(rows, c.my)}
	}
}

finish_clip :: proc(e: ^Editor, d: Drag) {
	g := d.clip
	if g.mode == .None || e.current == nil || g.revision != e.current.revision {return}
	p := e.current.project
	i := d.action.col
	if d.row < 0 || d.row >= len(p.tracks) || i >= len(p.clips) {return}
	if g.audio.edge != .None {
		if d.moved && i == e.grid.clip_index {
			apply_audio_drag(e, g.audio)
			if e.space.geometry.visible[.Arrangement] {choose_view(e, .Arrangement)}
		}
		return
	}
	still := d.value == d.action.delta && d.row == d.action.row
	if g.mode == .Resize {still = g.length == d.initial}
	if i >= 0 && (!d.moved || still && g.mode != .Open) {
		if !d.moved && g.toggle_take {
			toggle_take(e, i)
		} else if !d.moved && d.action.blend {
			recall_pair(e, i)
		} else if e.grid.clip_index != i {
			if e.takes.count > 0 {notice(e, "")}
			select_clip(e, i)
		} else {
			reset_selection(e)
		}
		if e.space.geometry.visible[.Arrangement] {choose_view(e, .Arrangement)}
		if g.mode == .Open {dispatch(e, {op = .View, delta = int(View.Roll)})}
		return
	}
	if g.length == 0 || g.mode == .Open || g.mode == .Bar && d.moved {return}
	if g.length <
	   g.minimum {notice(e, "Resize would cut a note. Move or shorten it first.", true); return}
	if d.value >
	   model.MAX_TICK - g.length {notice(e, "Clip would exceed the timeline", true); return}
	commands, index := arrangement_commands(p, d, g.revision)
	edit_after(e, commands, index, clip_done)
}

@(private)
clip_done :: proc(e: ^Editor, index: int) {
	if e.grid.clip_index != index {select_clip(e, index)}
	if e.space.geometry.visible[.Arrangement] {choose_view(e, .Arrangement)}
}

clip_feedback :: proc(d: ^Drag, meter: model.Meter) -> string {
	g := d.clip
	if g.audio.edge != .None {return audio_feedback(g.audio)}
	if g.length <
	   g.minimum {return fmt.tprintf("Would cut notes   ·   Minimum %d ticks   ·   Esc to cancel", g.minimum)}
	bar, beat := model.bar_ticks(meter), model.beat_ticks(meter)
	return fmt.tprintf(
		"%s   ·   Track %d   ·   %d:%d:%03d   ·   %d ticks   ·   Esc to cancel",
		clip_verb(g.mode),
		d.row + 1,
		d.value / bar + 1,
		d.value % bar / beat + 1,
		d.value % beat,
		g.length,
	)
}

clip_verb :: proc(mode: Clip_Mode) -> string {
	verbs := [Clip_Mode]string {
		.None   = "",
		.Move   = "Move",
		.Copy   = "Copy",
		.Link   = "Linked copy",
		.Resize = "Resize",
		.Draw   = "New clip",
		.Bar    = "New bar",
		.Open   = "Piano roll",
	}
	return verbs[mode]
}
