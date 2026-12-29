package main

import "../../src/model"
import "core:fmt"
import "core:math"

Audio_Edge :: enum {
	None,
	TrimStart,
	TrimEnd,
	FadeIn,
	FadeOut,
}

audio_edge_help :: proc(edge: Audio_Edge) -> string {
	switch edge {
	case .TrimStart, .TrimEnd:
		return "Trim recording   ·   Cmd / Ctrl drag for one frame per point"
	case .FadeIn, .FadeOut:
		return "Drag to fade   ·   Drag to the edge to clear   ·   Cmd / Ctrl for fine timing"
	case .None:
	}
	return ""
}

@(private)
clip_audio :: proc(e: ^Editor, clip: model.Clip, pattern: int) -> model.Audio_Clip {
	p := e.current.project
	if a, ok := model.audio_clip(p, clip.id); ok {return a}
	if pattern < 0 || pattern >= len(p.patterns) {return {}}
	if wave := e.clip_waves[pattern]; wave != nil {
		a, ok := model.initial_audio_clip(
			clip,
			p.patterns[pattern],
			model.clock(p),
			wave.rate,
			wave.frames,
		)
		if ok {return a}
	}
	return {}
}

@(private)
selected_audio :: proc(e: ^Editor) -> model.Audio_Clip {
	if e.current == nil || e.grid.clip == nil || e.grid.pattern == nil {return {}}
	clip := e.grid.clip^
	return clip_audio(e, clip, model.index(e.current.project.patterns, clip.pattern))
}

// Convert the visible playhead directly. Passing through e.tick would lose
// the sub-tick offset when a recording was split, panned or resampled.
@(private)
split_position :: proc(e: ^Editor, a: model.Audio_Clip) -> int {
	return int(math.round(wave_head(e, a)))
}

can_split_audio :: proc(e: ^Editor) -> bool {
	a := selected_audio(e)
	if a.rate == 0 ||
	   pair_at(e, e.grid.clip_index) != nil ||
	   len(e.current.project.clips) >= model.MAX_CLIPS {return false}
	frame := split_position(e, a)
	return frame > a.start_frame && frame < a.end_frame
}

split_audio :: proc(e: ^Editor) {
	a := selected_audio(e)
	if a.rate == 0 {notice(e, "Select a recording to split", true); return}
	if pair_at(e, e.grid.clip_index) != nil {notice(e, LOCKED_TAKE_HINT, true); return}
	p, revision := e.current.project, e.current.revision
	if len(p.clips) >= model.MAX_CLIPS {notice(e, "Clip limit reached", true); return}
	frame := split_position(e, a)
	if frame <= a.start_frame || frame >= a.end_frame {
		notice(e, "Place the playhead inside the selected recording", true)
		return
	}
	right := fresh_id(p.clips, "clip", revision)
	edit_after(e, encode(struct {
			op, id, right_id: string,
			frame:            int,
		}{"clip.split", a.id, right, frame}), Split_Result{mix_id(right), frame}, split_done)
}

@(private)
Split_Result :: struct {
	right: Mixer_Id,
	frame: int,
}

@(private)
split_done :: proc(e: ^Editor, result: Split_Result) {
	frame, right := result.frame, result.right
	if index := model.index(e.current.project.clips, listen_id(&right)); index >= 0 {
		select_clip(e, index)
	}
	notice(e, fmt.tprintf("Split recording   ·   Source frame %d", frame))
}

// The gesture owns only scalar coordinates. A new snapshot can retire
// the old ID strings and PCM immediately, even before mouse-up.
Audio_Drag :: struct {
	edge:                         Audio_Edge,
	initial, value, lo, hi, rate: int,
	frames_per_point:             f64,
	anchor_tick, ticks_per_point: f64,
}

@(private)
audio_drag :: proc(
	c: ^Canvas,
	e: ^Editor,
	a: model.Audio_Clip,
	edge: Audio_Edge,
	fine: bool,
) -> Audio_Drag {
	tempo := model.clock(e.current.project)
	d := Audio_Drag {
		edge             = edge,
		rate             = a.rate,
		frames_per_point = 1,
	}
	length := a.end_frame - a.start_frame
	switch edge {
	case .TrimStart:
		d.initial, d.lo, d.hi =
			a.start_frame, max(0, model.source_at_tick(a, tempo, 0)), a.end_frame - 1
	case .TrimEnd:
		d.initial, d.lo, d.hi =
			a.end_frame,
			a.start_frame +
			1,
			min(a.frames, model.source_at_tick(a, tempo, model.MAX_TICK))
	case .FadeIn:
		d.initial = clamp(a.fade_start + a.fade_in - a.start_frame, 0, length)
		d.hi = clamp(a.fade_end - a.fade_out - a.start_frame, 0, length)
	case .FadeOut:
		d.initial = clamp(a.end_frame - (a.fade_end - a.fade_out), 0, length)
		d.hi = clamp(a.end_frame - (a.fade_start + a.fade_in), 0, length)
	case .None:
	}
	d.value = d.initial
	if !fine {
		axis := clip_source_axis(timeline_window(e), tempo, c.w - LEFT - PAD, a)
		if len(tempo.points) == 0 {
			d.frames_per_point = axis.step
		} else {
			// The handle can be inset or clamped. Anchor displacement to
			// the actual source edge instead of the pointer's down pixel.
			frame := d.initial
			if edge == .FadeIn {frame = a.start_frame + d.initial}
			if edge == .FadeOut {frame = a.end_frame - d.initial}
			d.anchor_tick = frame_time(tempo, axis.origin + (f64(frame) - axis.phase) / axis.ratio)
			d.ticks_per_point = axis.step
		}
	}
	return d
}

@(private)
audio_drag_delta :: proc(e: ^Editor, d: ^Audio_Drag, dx: int) -> int {
	change := f64(dx) * d.frames_per_point
	if d.ticks_per_point != 0 {
		if e.current == nil || e.drag.clip.revision != e.current.revision {return 0}
		tempo := model.clock(e.current.project)
		target := d.anchor_tick + f64(dx) * d.ticks_per_point
		change =
			(time_frame(tempo, target) - time_frame(tempo, d.anchor_tick)) *
			clip_source_step(d.rate)
	}
	frames := int(math.round(change))
	return -frames if d.edge == .FadeOut else frames
}

@(private)
audio_preview :: proc(src: model.Audio_Clip, d: Audio_Drag) -> model.Audio_Clip {
	if d.value == d.initial {return src}
	a := src
	// A split may leave only part of a ramp. The first explicit edge
	// edit reanchors the visible part, keeping the opposite corner fixed.
	length := a.end_frame - a.start_frame
	a.fade_in = clamp(a.fade_start + a.fade_in - a.start_frame, 0, length)
	a.fade_out = clamp(a.end_frame - (a.fade_end - a.fade_out), 0, length)
	switch d.edge {
	case .None:
		return src
	case .FadeIn:
		a.fade_in = d.value
	case .FadeOut:
		a.fade_out = d.value
	case .TrimStart:
		a.start_frame = d.value
		a.fade_out = min(a.fade_out, a.end_frame - a.start_frame)
		a.fade_in = min(a.fade_in, a.end_frame - a.start_frame - a.fade_out)
	case .TrimEnd:
		a.end_frame = d.value
		a.fade_in = min(a.fade_in, a.end_frame - a.start_frame)
		a.fade_out = min(a.fade_out, a.end_frame - a.start_frame - a.fade_in)
	}
	a.fade_start, a.fade_end = a.start_frame, a.end_frame
	return a
}

@(private)
audio_feedback :: proc(d: Audio_Drag) -> string {
	title := [Audio_Edge]string {
		.None      = "",
		.TrimStart = "Trim start",
		.TrimEnd   = "Trim end",
		.FadeIn    = "Fade in",
		.FadeOut   = "Fade out",
	}
	return fmt.tprintf(
		"%s   ·   %d frames   ·   %.2f ms   ·   Esc to cancel",
		title[d.edge],
		d.value,
		f64(d.value) * 1000 / f64(d.rate),
	)
}

@(private)
apply_audio_drag :: proc(e: ^Editor, d: Audio_Drag) {
	if d.value == d.initial {return}
	if trim_locked(e, d.edge) {notice(e, LOCKED_TAKE_HINT, true); return}
	src := selected_audio(e)
	if src.rate == 0 {return}
	a := audio_preview(src, d)
	commands := ""
	// A trim can shorten a fade. Update the lengths before the cut so
	// both operations validate and undo together in one transaction.
	if d.edge == .FadeIn ||
	   d.edge == .FadeOut ||
	   src.fade_in != a.fade_in ||
	   src.fade_out != a.fade_out {
		commands = encode(struct {
				op, id:            string,
				fade_in, fade_out: int,
			}{"clip.fade", a.id, a.fade_in, a.fade_out})
	}
	if src.start_frame != a.start_frame || src.end_frame != a.end_frame {
		trim := encode(struct {
				op, id:                 string,
				start_frame, end_frame: int,
			}{"clip.trim", a.id, a.start_frame, a.end_frame})
		commands = trim if commands == "" else fmt.tprint(commands, trim, sep = ",")
	}
	edit(e, commands)
}

@(private)
audio_bounds :: proc(c: ^Canvas, e: ^Editor, a: model.Audio_Clip) -> (int, int) {
	width := c.w - LEFT - PAD
	axis := clip_source_axis(timeline_window(e), model.clock(e.current.project), width, a)
	return LEFT + int(math.round(clip_x(axis, f64(a.start_frame)))),
		LEFT + int(math.round(clip_x(axis, f64(a.end_frame))))
}

@(private)
audio_edge_at :: proc(c: ^Canvas, e: ^Editor, b: Box, a: model.Audio_Clip) -> Audio_Edge {
	if b.w < 14 || b.h < 6 {return .None}
	for box, i in clip_fade_handles(c, e, b, a) {
		if box.w > 0 && over(c, box) {return .FadeIn if i == 0 else .FadeOut}
	}
	if c.my < b.y || c.my >= b.y + b.h {return .None}
	start, end := audio_bounds(c, e, a)
	if start >= LEFT && c.mx < b.x + 7 {return .TrimStart}
	if end <= c.w - PAD && c.mx >= b.x + b.w - 7 {return .TrimEnd}
	return .None
}

@(private)
draw_trim_handles :: proc(c: ^Canvas, b: Box, start, end: int, hot: Audio_Edge) {
	if b.w < 14 || b.h < 6 {return}
	h := min(20, max(3, b.h - 15))
	y := b.y + max((b.h - h) / 2, min(11, b.h - h))
	for edge, i in ([2]Audio_Edge{.TrimStart, .TrimEnd}) {
		if i == 0 && start < LEFT || i == 1 && end > c.w - PAD {continue}
		x := b.x + 2 if i == 0 else b.x + b.w - 4
		fill(c, {x - 1, y - 1, 4, h + 2}, c.theme.bg)
		fill(c, {x, y, 2, h}, c.theme.accent if edge == hot else c.theme.fg)
	}
}
