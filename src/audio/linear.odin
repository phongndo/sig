package audio

import "../model"

// Frame boundaries use the same rounded 32.32 step as one_shot. Splits
// partition the original output grid rather than restarting interpolation.
@(private)
Clip_Window :: struct {
	phase:                                             u64,
	fade_start, fade_in_end, fade_out_start, fade_end: int,
}

@(private)
source_boundary :: proc(a: model.Audio_Clip, step: u64, source: int) -> int {
	extent := (source - a.origin_frame) << 32
	if extent <= 0 {return extent / int(step)}
	return (extent + int(step) - 1) / int(step)
}

@(private)
clip_event :: proc(ev: ^Event, a: model.Audio_Clip, tempo, rate: int) {
	origin := model.frame(a.origin_tick, tempo, rate)
	first := max(-origin, source_boundary(a, ev.step, a.start_frame))
	ev.start = origin + first
	ev.end = max(ev.start, origin + source_boundary(a, ev.step, a.end_frame))
	w := new(Clip_Window)
	w.phase = u64((a.origin_frame << 32) + first * int(ev.step))
	w.fade_start = source_boundary(a, ev.step, a.fade_start) - first
	w.fade_in_end = source_boundary(a, ev.step, a.fade_start + a.fade_in) - first
	w.fade_out_start = source_boundary(a, ev.step, a.fade_end - a.fade_out) - first
	w.fade_end = source_boundary(a, ev.step, a.fade_end) - first
	ev.window = w
}

@(private)
clip_gain :: #force_inline proc "contextless" (w: ^Clip_Window, offset: int) -> f32 {
	t: f32
	if offset < w.fade_in_end {
		t = f32(offset - w.fade_start) / f32(w.fade_in_end - w.fade_start)
	} else if offset >= w.fade_out_start {
		t = f32(w.fade_end - 1 - offset) / f32(w.fade_end - w.fade_out_start)
	} else {
		return 1
	}
	return t * t * (3 - 2 * t)
}
