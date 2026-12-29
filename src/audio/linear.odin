package audio

import "../model"
import "core:mem"

// Frame boundaries use the same rounded 32.32 step as one_shot. Splits
// partition the original output grid rather than restarting interpolation.
@(private)
Clip_Window :: struct {
	phase:                                             u64,
	fade_start, fade_in_end, fade_out_start, fade_end: int,
	blend:                                             ^Blend_Window,
}

@(private)
source_boundary :: proc(a: model.Audio_Clip, step: u64, source: int) -> int {
	extent := (source - a.origin_frame) << 32
	if extent <= 0 {return extent / int(step)}
	return (extent + int(step) - 1) / int(step)
}

@(private)
source_span :: proc(a: model.Audio_Clip, origin: int, step: u64) -> (start, end: int) {
	start = max(0, origin + source_boundary(a, step, a.start_frame))
	end = max(start, origin + source_boundary(a, step, a.end_frame))
	return
}

@(private)
Blend_Window :: struct {
	left, right, ramp: int, // shared output interval relative to this event's first frame
	incoming:          bool,
}

// Schedule both sides before applying mutes or solos. A cut at the same
// tick need not land on the same resampled frame in the two recordings.
@(private)
compile_blends :: proc(
	p: ^model.Project,
	rate: int,
	temp: mem.Allocator,
) -> (
	by_id: map[string]^Blend_Window,
	why: string,
) {
	if len(p.blends) == 0 {return nil, ""}
	if issue := model.validate_blends(p); issue != "" {return nil, issue}
	windows := make([]Blend_Window, 2 * len(p.blends))
	by_id = make(map[string]^Blend_Window, len(windows), temp)
	for b, i in p.blends {
		left := model.frame(b.start_tick, model.clock(p), rate)
		right := model.frame(b.end_tick, model.clock(p), rate)
		ramp := (rate * b.milliseconds + 500) / 1000
		ids := [2]string{b.from, b.to}
		starts: [2]int
		for id, side in ids {
			a, _ := model.audio_clip(p, id)
			step := u64(4294967296.0 * f64(a.rate) / f64(rate) + 0.5)
			origin := model.frame(a.origin_tick, model.clock(p), rate)
			start, end := source_span(a, origin, step)
			starts[side] = start
			left, right = max(left, start), min(right, end)
		}
		if ramp < 2 || right - left < 2 * ramp {
			return nil, "clip blend too short for two fades at this sample rate"
		}
		for id, side in ids {
			w := &windows[2 * i + side]
			w^ = {left - starts[side], right - starts[side], ramp, side == 1}
			by_id[id] = w
		}
	}
	return by_id, ""
}

@(private)
clip_event :: proc(ev: ^Event, a: model.Audio_Clip, tempo: model.Clock, rate: int) {
	origin := model.frame(a.origin_tick, tempo, rate)
	ev.start, ev.end = source_span(a, origin, ev.step)
	first := ev.start - origin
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
