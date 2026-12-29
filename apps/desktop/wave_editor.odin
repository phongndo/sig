package main

import "../../src/audio"
import "../../src/model"
import "core:math"
import s "vendor:sdl3"

// The Sequencer dock follows an actual recording. A normal step pattern
// never becomes a recording just because one of its sounds has a waveform.
Wave_View :: struct {
	clip, sample: Mixer_Id,
	rate, frames: int,
	window:       Time_Window, // source frames including the trimmed-away margins
}

Wave_Op :: enum {
	Steps,
	Wave,
	Fit,
	In,
	Out,
	Edge,
	Locked,
}

WAVE_HINT :: "Drag to seek   ·   Scroll to pan   ·   Pinch or Cmd / Ctrl wheel to zoom"
wave_visible :: proc(e: ^Editor) -> bool {
	return e.view == .Steps && e.space.geometry.visible[.Sequencer] && wave_active(e)
}

wave_active :: proc(e: ^Editor) -> bool {
	return !e.wave_steps && wave_eligible(e)
}

// An exact-length kick or loop in a normal song remains a step. Older
// one-recording projects can omit audio_clips until the first edge edit.
wave_eligible :: proc(e: ^Editor) -> bool {
	if e.current == nil || e.grid.clip == nil || e.grid.pattern == nil {return false}
	if _, ok := model.audio_clip(e.current.project, e.grid.clip.id); ok {return true}
	return recording_lane(e) && selected_audio(e).rate > 0
}

@(private)
wave_fit :: proc(a: model.Audio_Clip) -> Time_Window {
	margin := f64(a.end_frame - a.start_frame) / 16
	span := min(f64(a.frames), max(16.0, 18 * margin))
	return {clamp(f64(a.start_frame) - margin, 0, f64(a.frames) - span), span}
}

// Identify the selection by value. Keep the source grid still during trims,
// undo and mixer revisions. A different recording opens fitted to its cut.
@(private)
wave_window :: proc(e: ^Editor, a: model.Audio_Clip) -> Time_Window {
	v := &e.nav.wave
	if listen_id(&v.clip) != a.id ||
	   listen_id(&v.sample) != a.sample ||
	   v.rate != a.rate ||
	   v.frames != a.frames {
		v^ = {mix_id(a.id), mix_id(a.sample), a.rate, a.frames, wave_fit(a)}
		e.nav.pending.changed -= {.Sequencer}
	}
	return v.window
}

@(private)
wave_pcm :: proc(e: ^Editor, a: model.Audio_Clip) -> [][2]f32 {
	if src, ok := audio.plan_sample(e.current.plan, a.sample);
	   ok && src.rate == a.rate && len(src.frames) == a.frames + 1 {return src.frames[:a.frames]}
	return nil
}

@(private)
wave_navigate :: proc(e: ^Editor, anchor, scale, pan: f64) {
	a := selected_audio(e)
	if a.rate == 0 || e.wave_steps {return}
	v := wave_window(e, a)
	limit := f64(a.frames)
	e.nav.wave.window = zoomed(v, anchor, scale, pan, min(16.0, limit), limit, limit)
}

wave_action :: proc(e: ^Editor, op: Wave_Op) {
	a := selected_audio(e)
	if a.rate == 0 {return}
	switch op {
	case .Steps, .Wave:
		e.wave_steps = op == .Steps
		e.nav.step_motion.dragging = false
	case .Fit:
		wave_window(e, a)
		e.nav.wave.window = wave_fit(a)
	case .In, .Out:
		v := wave_window(e, a)
		x := (wave_head(e, a) - v.first) / v.span
		wave_navigate(e, x if x >= 0 && x <= 1 else 0.5, 2 if op == .In else 0.5, 0)
	case .Locked:
		notice(e, LOCKED_TAKE_HINT)
	case .Edge:
	}
}

wave_help :: proc(a: Action) -> string {
	switch Wave_Op(a.delta) {
	case .Steps:
		return "Edit steps in the sequencer   ·   Keep showing steps for recordings"
	case .Wave:
		return "Show the stereo waveform for recordings"
	case .Fit:
		return "Fit the selected recording and show its cut edges"
	case .In, .Out:
		return "Zoom around the playhead   ·   Pinch or Cmd / Ctrl wheel at the pointer"
	case .Locked:
		return LOCKED_TAKE_HINT
	case .Edge:
		return audio_edge_help(a.audio_edge)
	}
	return ""
}

WAVE_LEFT :: 36
WAVE_RIGHT :: 14

@(private)
wave_bounds :: proc(c: ^Canvas) -> Box {
	return {SIDE + WAVE_LEFT, TABS + 26, c.w - SIDE - WAVE_LEFT - WAVE_RIGHT, c.h - TABS - 60}
}

@(private)
wave_head :: proc(e: ^Editor, a: model.Audio_Clip) -> f64 {
	origin := model.frame(a.origin_tick, model.clock(e.current.project), RATE)
	return f64(a.origin_frame) + f64(e.frame - origin) * clip_source_step(a.rate)
}

@(private)
wave_seek :: proc(c: ^Canvas, e: ^Editor) {
	a := selected_audio(e)
	if a.rate == 0 {return}
	b := wave_bounds(c)
	v := wave_window(e, a)
	frame := time_at(v, clamp(c.mx - b.x, 0, b.w), max(1, b.w))
	origin := model.frame(a.origin_tick, model.clock(e.current.project), RATE)
	// Invert the same rounded 32.32 clock used by the clip renderer.
	step := clip_source_step(a.rate)
	scrub_frame(e, origin + int(math.round((frame - f64(a.origin_frame)) / step)))
}

wave_press :: proc(c: ^Canvas, e: ^Editor, d: ^Drag, mod: s.Keymod) {
	if Wave_Op(d.action.delta) != .Edge {wave_action(e, Wave_Op(d.action.delta)); return}
	x := selected_audio(e)
	if x.rate <= 0 || trim_locked(e, d.action.audio_edge) {return}
	fine := mod & (s.KMOD_CTRL | s.KMOD_GUI) != {}
	// The source ruler is always linear, even when the arrangement is not.
	edge := audio_drag(c, e, x, d.action.audio_edge, true)
	if !fine {edge.frames_per_point = wave_window(e, x).span / f64(max(1, wave_bounds(c).w))}
	d.clip = {
		mode     = .Resize,
		revision = e.current.revision,
		audio    = edge,
	}
	e.drag = d^
}

wave_motion :: proc(c: ^Canvas, e: ^Editor) {
	d := &e.drag
	x := &d.clip.audio
	dx := c.mx - d.x
	if x.edge == .FadeOut {dx = -dx}
	x.value = clamp(x.initial + int(math.round(f64(dx) * x.frames_per_point)), x.lo, x.hi)
	d.moved = x.value != x.initial
}

wave_finish :: proc(e: ^Editor, d: Drag) {
	if !d.moved ||
	   e.current == nil ||
	   d.clip.revision != e.current.revision ||
	   e.grid.clip_index != d.action.col ||
	   e.grid.clip == nil ||
	   e.grid.clip.id != listen_id(&e.nav.wave.clip) {return}
	apply_audio_drag(e, d.clip.audio)
}
