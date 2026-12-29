package main

import "../../src/model"
import "core:fmt"
import "core:math"

// Match the player's rounded 32.32 resampling step, including long pre-roll.
clip_source_step :: proc(rate: int) -> f64 {
	return math.round(4294967296.0 * f64(rate) / RATE) / 4294967296.0
}

// A draw-local projection. The affine path works directly in source
// frames. With tempo changes, pixels advance in ticks and the immutable
// clock maps each boundary to the player's 32.32 source phase.
@(private)
Clip_Axis :: struct {
	first, step:          f64,
	tempo:                model.Clock,
	origin, phase, ratio: f64,
}

@(private)
clip_source_axis :: proc(
	view: Time_Window,
	tempo: model.Clock,
	width: int,
	a: model.Audio_Clip,
) -> Clip_Axis {
	ratio := clip_source_step(a.rate)
	origin := f64(model.frame(a.origin_tick, tempo, RATE))
	if len(tempo.points) == 0 {
		per_tick := f64(RATE) * 60000 / (f64(tempo.base_milli) * model.PPQ)
		return {
			first = f64(a.origin_frame) + (view.first * per_tick - origin) * ratio,
			step = view.span * per_tick * ratio / f64(max(1, width)),
		}
	}
	return {
		first = view.first,
		step = view.span / f64(max(1, width)),
		tempo = tempo,
		origin = origin,
		phase = f64(a.origin_frame),
		ratio = ratio,
	}
}

@(private)
clip_at_x :: #force_inline proc(axis: Clip_Axis, x: f64) -> f64 {
	at := axis.first + x * axis.step
	if len(axis.tempo.points) == 0 {return at}
	return axis.phase + (time_frame(axis.tempo, at) - axis.origin) * axis.ratio
}

@(private)
clip_x :: proc(axis: Clip_Axis, frame: f64) -> f64 {
	at := frame
	if len(axis.tempo.points) != 0 {
		at = frame_time(axis.tempo, axis.origin + (frame - axis.phase) / axis.ratio)
	}
	return (at - axis.first) / axis.step
}

// Cover a clipped endpoint with aligned children from the peak pyramid.
// Use at most 31 PCM frames per cut when the plan contains this sample.
// A muted, evicted source still has its 32-frame preview resolution.
@(private)
clip_edge_peak :: proc(w: ^Clip_Wave, samples: [][2]f32, lo, hi: int) -> Clip_Peak {
	peak: Clip_Peak
	at := lo
	for at < hi {
		first := at == lo
		part: Clip_Peak
		if len(samples) >= hi && (at % CLIP_BIN != 0 || hi - at < CLIP_BIN) {
			part = {samples[at], samples[at]}
			at += 1
		} else {
			level, stride := 0, CLIP_BIN
			for at % (2 * stride) == 0 && hi - at >= 2 * stride {
				level += 1
				stride *= 2
			}
			part = w.levels[level][at / stride]
			at = (at / stride + 1) * stride
		}
		if first {
			peak = part
		} else {
			peak = merge_peak(peak, part)
		}
	}
	return peak
}

@(private)
clip_fade_gain :: proc(frame, start, rise, fall, end: f64) -> f64 {
	t := 1.0
	if frame < rise && rise > start {
		t = (frame - start) / (rise - start)
	} else if frame > fall && end > fall {
		t = (end - frame) / (end - fall)
	}
	t = clamp(t, 0, 1)
	return t * t * (3 - 2 * t)
}

clip_fade_handles :: proc(c: ^Canvas, e: ^Editor, b: Box, a: model.Audio_Clip) -> (boxes: [2]Box) {
	if a.rate <= 0 || b.w < 24 || b.h < 11 {return}
	width := c.w - LEFT - PAD
	axis := clip_source_axis(timeline_window(e), model.clock(e.current.project), width, a)
	points := [2]int {
		a.fade_start + a.fade_in if a.fade_in > 0 else a.start_frame,
		a.fade_end - a.fade_out if a.fade_out > 0 else a.end_frame,
	}
	for frame, i in points {
		visible := clamp(frame, a.start_frame, a.end_frame)
		x := LEFT + int(math.round(clip_x(axis, f64(visible))))
		if x < LEFT || x > LEFT + width {continue}
		boxes[i] = {clamp(x - 5, b.x, b.x + b.w - 11), b.y, 11, 11}
	}
	if boxes[0].w > 0 && boxes[1].w > 0 && boxes[0].x + 11 > boxes[1].x {
		boxes[0].x = clamp((boxes[0].x + boxes[1].x - 11) / 2, b.x, b.x + b.w - 22)
		boxes[1].x = boxes[0].x + 11
	}
	return
}

@(private)
draw_clip_fades :: proc(
	c: ^Canvas,
	e: ^Editor,
	b: Box,
	a: model.Audio_Clip,
	col: u32,
	handles: bool,
) {
	if b.w < 2 || b.h < 6 {return}
	if a.fade_in > 0 || a.fade_out > 0 {
		axis := clip_source_axis(
			timeline_window(e),
			model.clock(e.current.project),
			c.w - LEFT - PAD,
			a,
		)
		ink := tint(col, c.theme.fg, 56)
		rise, fall := a.fade_start + a.fade_in, a.fade_end - a.fade_out
		for bounds in ([2][2]int{{a.fade_start, rise}, {fall, a.fade_end}}) {
			lo := max(clip_x(axis, f64(max(bounds[0], a.start_frame))), f64(b.x - LEFT))
			hi := min(clip_x(axis, f64(min(bounds[1], a.end_frame))), f64(b.x + b.w - 1 - LEFT))
			if hi <= lo {continue}
			n := clamp(int(hi - lo), 1, 16)
			px, py := 0, 0
			for i in 0 ..= n {
				pos := lo + (hi - lo) * f64(i) / f64(n)
				frame := clip_at_x(axis, pos)
				gain := clip_fade_gain(
					frame,
					f64(a.fade_start),
					f64(rise),
					f64(fall),
					f64(a.fade_end),
				)
				x := LEFT + int(math.round(pos))
				y := b.y + 1 + int(math.round((1 - gain) * f64(b.h - 3)))
				if i > 0 {line(c, px, py, x, y, ink, 1)}
				px, py = x, y
			}
		}
	}
	if handles {
		for target in clip_fade_handles(c, e, b, a) {
			if target.w == 0 {continue}
			fill(c, inset(target, 1), c.theme.bg)
			fill(c, inset(target, 2), c.theme.accent if over(c, target) else c.theme.fg)
		}
	}
}

clip_wave_caption :: proc(c: ^Canvas, b: Box, name: string, a: model.Audio_Clip, col: u32) {
	title := b
	if a.rate > 0 && a.start_frame > 0 && b.w >= 124 {
		title.w -= 85
		ms := recording_ms(a.start_frame, a.rate)
		buf: [24]byte
		value := fmt.bprintf(buf[:], "+%02d:%02d.%03d", ms / 60000, ms / 1000 % 60, ms % 1000)
		figures(c, {b.x + b.w - 78, b.y, 78, b.h}, value, col)
	}
	label(c, title, name, col, .Caption)
}
