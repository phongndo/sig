package main

import "../../src/model"
import "core:fmt"
import "core:math"
import s "vendor:sdl3"

wave_switch :: proc(c: ^Canvas, b: Box, op: Wave_Op, hit: ^Action) {
	if over(c, b) {
		fill(c, b, c.theme.focus)
		hit^ = {
			op    = .WaveEditor,
			delta = int(op),
		}
	}
	ink := c.theme.fg if over(c, b) else c.theme.dim
	icon(c, {b.x, b.y, 26, b.h}, .Grid if op == .Steps else .Sample, ink)
	label(
		c,
		{b.x + 29, b.y, b.w - 29, b.h},
		"Steps" if op == .Steps else "Waveform",
		ink,
		.Caption,
	)
}

@(private)
wave_x :: proc(b: Box, v: Time_Window, frame: f64) -> int {
	return b.x + int(math.round((frame - v.first) * f64(b.w) / v.span))
}

@(private)
wave_ruler :: proc(c: ^Canvas, b: Box, v: Time_Window, rate: int) {
	buf: [40]byte
	minimum := v.span * 88 / f64(b.w)
	frames := minimum < f64(rate) / 1000
	unit := 1.0 if frames else f64(rate) / 1000
	step := 1
	for f64(step) * unit < minimum {
		if f64(2 * step) * unit >= minimum {step *= 2; break}
		if f64(5 * step) * unit >= minimum {step *= 5; break}
		step *= 10
	}
	label(c, {SIDE, TABS, WAVE_LEFT, 26}, "fr" if frames else "sec", c.theme.soft, .Small, true)
	for n := int(v.first / unit) / step * step; n <= int((v.first + v.span) / unit); n += step {
		x := wave_x(b, v, f64(n) * unit)
		if x < b.x || x >= b.x + b.w {continue}
		fill(c, {x, b.y - 7, 1, 7}, c.theme.dim)
		fill(c, {x, b.y, 1, b.h}, tint(c.theme.rule, c.theme.fg, 24))
		title: string
		if frames {title = fmt.bprintf(buf[:], "%d", n)} else if step >= 1000 {
			title = fmt.bprintf(buf[:], "%02d:%02d", n / 60000, n / 1000 % 60)
		} else {
			title = fmt.bprintf(buf[:], "%02d:%02d.%03d", n / 60000, n / 1000 % 60, n % 1000)
		}
		if x + 72 <= b.x + b.w {label(c, {x + 5, TABS, 70, 26}, title, c.theme.dim, .Small)}
	}
}

// At detail scales use the retained plan only for this draw. At overview
// scales visit a bounded number of cached stereo bins per device pixel.
@(private)
wave_plot :: proc(c: ^Canvas, b: Box, v: Time_Window, w: ^Clip_Wave, pcm: [][2]f32, col: u32) {
	x, width := px_span(b.x - c.ox, b.w, c.scale)
	y, height := px_span(b.y - c.oy, b.h, c.scale)
	if width <= 0 || height < 8 {return}
	step := v.span / f64(width)
	cols := source_columns(w, v.first, step, 0, w.frames, {}, pcm)
	half := height * 0.5
	amp := max(1.0, half * 0.5 - 6 * c.scale)
	rects: [512]s.FRect
	n := 0
	s.SetRenderDrawColor(c.renderer, u8(col >> 16), u8(col >> 8), u8(col), 255)
	last: [2]f32
	for i in 0 ..< int(width) {
		f := v.first + f64(i) * step
		p: Clip_Peak
		if len(pcm) == 0 || step >= CLIP_BIN * 2 {
			p, _ = clip_column(cols, i, i + 1)
		} else if step >= 1 {
			first := min(int(math.ceil(f)), w.frames - 1)
			end := clamp(int(math.ceil(f + step)), first + 1, w.frames)
			p = clip_edge_peak(w, pcm, first, end)
		} else {
			first := min(int(f), w.frames - 1)
			sample :=
				pcm[first] + (pcm[min(first + 1, w.frames - 1)] - pcm[first]) * f32(f - f64(first))
			p = {sample, sample}
		}
		for j in 0 ..< 2 {
			base := y + half * (0.5 + f32(j))
			top := math.round(base - amp * clamp(p.high[j], -1, 1))
			bottom := math.round(base - amp * clamp(p.low[j], -1, 1))
			point := top
			if i > 0 && step < 1 && len(pcm) > 0 {
				top, bottom = min(top, last[j]), max(bottom, last[j])
			}
			last[j] = point
			rects[n] = {x + f32(i), top, 1, bottom - top + 1}
			n += 1
		}
		if n == len(rects) {s.RenderFillRects(c.renderer, &rects[0], i32(n)); n = 0}
	}
	if n > 0 {s.RenderFillRects(c.renderer, &rects[0], i32(n))}
	if step * f64(c.scale) <= 0.16 && len(pcm) > 0 {
		for frame in int(math.ceil(v.first)) ..< min(w.frames, int(math.ceil(v.first + v.span))) {
			for val, j in pcm[frame] {
				cx := wave_x(b, v, f64(frame))
				cy :=
					b.y +
					int(math.round((half * (0.5 + f32(j)) - amp * clamp(val, -1, 1)) / c.scale))
				fill(c, {cx - 2, cy - 2, 5, 5}, c.theme.bg)
				fill(c, {cx - 1, cy - 1, 3, 3}, col)
			}
		}
	}
}

@(private)
wave_edges :: proc(
	c: ^Canvas,
	e: ^Editor,
	b: Box,
	v: Time_Window,
	a: model.Audio_Clip,
	hit: ^Action,
) {
	left := wave_x(b, v, f64(a.start_frame))
	right := wave_x(b, v, f64(a.end_frame))
	shade(c, {b.x - c.ox, b.y - c.oy, clamp(left - b.x, 0, b.w), b.h}, c.theme.bg, 184)
	shade(
		c,
		{max(b.x, right) - c.ox, b.y - c.oy, clamp(b.x + b.w - right, 0, b.w), b.h},
		c.theme.bg,
		184,
	)
	rise := clamp(a.fade_start + a.fade_in, a.start_frame, a.end_frame)
	fall := clamp(a.fade_end - a.fade_out, a.start_frame, a.end_frame)
	for bounds in ([2][2]int{{a.start_frame, rise}, {fall, a.end_frame}}) {
		lo, hi := max(f64(bounds[0]), v.first), min(f64(bounds[1]), v.first + v.span)
		if lo >= hi {continue}
		px, py := 0, 0
		for i in 0 ..= 32 {
			frame := lo + f64(i) * (hi - lo) / 32
			g := clip_fade_gain(
				frame,
				f64(a.fade_start),
				f64(a.fade_start + a.fade_in),
				f64(a.fade_end - a.fade_out),
				f64(a.fade_end),
			)
			x := wave_x(b, v, frame)
			y := b.y + 6 + int(math.round((1 - g) * f64(b.h - 12)))
			if i > 0 {line(c, px, py, x, y, c.theme.fg, 1.5)}
			px, py = x, y
		}
	}
	edges := [4]Audio_Edge{.TrimStart, .TrimEnd, .FadeIn, .FadeOut}
	positions := [4]int{left, right, wave_x(b, v, f64(rise)), wave_x(b, v, f64(fall))}
	// Separate both grips even if the two fades meet at one frame.
	for k in ([2]int{0, 2}) {
		x, y := positions[k], positions[k + 1]
		if x >= b.x && y <= b.x + b.w && y - x < 13 {
			positions[k] = clamp((x + y - 13) / 2, b.x, b.x + b.w - 13)
			positions[k + 1] = positions[k] + 13
		}
	}
	for px, i in positions {
		if px < b.x || px > b.x + b.w {continue}
		fade := i >= 2
		edge := edges[i]
		box := Box{px - 6, b.y + 14, 13, b.h - 14}
		if fade {box = {px - 6, b.y, 13, 14}}
		hot := over(c, box)
		on := e.drag.action.op == .WaveEditor && e.drag.action.audio_edge == edge
		locked := trim_locked(e, edge)
		ink := c.theme.disabled if locked else c.theme.accent if hot || on else c.theme.fg
		if hot {hit^ = {
				op         = .WaveEditor,
				delta      = int(Wave_Op.Locked if locked else Wave_Op.Edge),
				audio_edge = edge,
				col        = e.grid.clip_index,
			}}
		if fade {
			fill(c, inset(box, 1), c.theme.bg)
			fill(c, inset(box, 3), ink)
		} else {
			fill(c, {px, b.y, 1, b.h}, ink)
			fill(c, {px - 3, b.y + b.h / 2 - 13, 7, 26}, c.theme.bg)
			fill(c, {px - 1, b.y + b.h / 2 - 11, 3, 22}, ink)
		}
	}
}

@(private)
wave_bar :: proc(
	c: ^Canvas,
	e: ^Editor,
	hit: ^Action,
	a: model.Audio_Clip,
	v: Time_Window,
	ink: u32,
	detail: bool,
) {
	x := SIDE + c.tab_end + 15
	w := c.w - x - 60
	buf: [80]byte
	if w >= 86 {
		fill(c, {x, 12, 8, 8}, ink)
		right := c.w - 64
		if w >= 299 {
			right -= 178
			mode := "Muted" if e.grid.clip.muted else "Peaks only" if !detail else ""
			if !detail && v.span < f64(c.w - SIDE) * CLIP_BIN {mode = "32-frame peaks"}
			if mode != "" && w >= 386 {
				right -= 96
				label(c, {right - 4, 0, 100, TABS}, mode, c.theme.soft, .Caption, true)
			}
			ms := recording_ms(a.end_frame - a.start_frame, a.rate)
			name := fmt.bprintf(
				buf[:],
				"%.1f kHz    ·    %d.%03d s",
				f64(a.rate) / 1000,
				ms / 1000,
				ms % 1000,
			)
			label(c, {c.w - 240, 0, 174, TABS}, name, c.theme.dim, .Caption, true)
		}
		fitted_label(c, {x + 14, 0, right - x - 18, TABS}, e.grid.pattern.name, c.theme.fg, .Bold)
	}
	y := c.h - 32
	fill(c, {SIDE, y, c.w - SIDE, 32}, c.theme.bg)
	wave_switch(c, {c.w - 82, y + 2, 76, 28}, .Steps, hit)
	icons := [3]Icon{.Minus, .Plus, .FitTime}
	for op, i in ([3]Wave_Op{.Out, .In, .Fit}) {
		icon := icons[i]
		enabled :=
			op == .Fit || (op == .Out && v.span < f64(a.frames)) || (op == .In && v.span > 16)
		if tool(c, {c.w - 182 + 30 * i, y + 2, 28, 28}, icon, false, enabled) {hit^ = {
				op    = .WaveEditor,
				delta = int(op),
			}}
	}
	fill(c, {c.w - 88, y + 7, 1, 18}, c.theme.rule)
	frames := [4]int{a.start_frame, a.end_frame, a.fade_in, a.fade_out}
	start := SIDE + 14
	if c.w - SIDE >=
	   736 {label(c, {start, y, 54, 32}, "FRAMES", c.theme.soft, .Small); start += 62}
	for title, i in ([4]string{"In", "Out", "Fade in", "Fade out"}) {
		advance := 102 if i < 2 else 128
		if start + advance > c.w - 182 {break}
		if i > 0 {fill(c, {start - 11, y + 9, 1, 14}, c.theme.rule)}
		label(c, {start, y, 54, 32}, title, c.theme.dim, .Small)
		xn := start + 24 if i < 2 else start + 50
		n := fmt.bprintf(buf[:], "%d", frames[i])
		figures(c, {xn, y, len(n) * 7, 32}, n, c.theme.fg)
		start += advance
	}
}

wave_editor :: proc(c: ^Canvas, e: ^Editor, hit: ^Action) {
	a := selected_audio(e)
	b := wave_bounds(c)
	if b.w < 64 || b.h < 38 {return}
	v := wave_window(e, a)
	if e.drag.clip.audio.edge != .None && e.drag.action.col == e.grid.clip_index {
		a = audio_preview(a, e.drag.clip.audio)
	}
	idx := model.index(e.current.project.patterns, e.grid.pattern.id)
	color := track_color(c, model.index(e.current.project.tracks, e.grid.clip.track))
	pcm := wave_pcm(e, a)
	wave_bar(c, e, hit, a, v, color, len(pcm) > 0)
	if over(c, {b.x, TABS, b.w, b.h + 26}) {hit^ = {
			op   = .Seek,
			seek = .Waveform,
		}}
	fill(c, b, tint(c.theme.panel, color, 15))
	wave_ruler(c, b, v, a.rate)
	for side, j in ([2]string{"L", "R"}) {
		y := b.y + b.h * (2 * j + 1) / 4
		label(c, {SIDE, y - 10, WAVE_LEFT, 20}, side, c.theme.dim, .Bold, true)
		fill(c, {b.x, y, b.w, 1}, tint(c.theme.rule, color, 52))
	}
	fill(c, {b.x, b.y + b.h / 2, b.w, 1}, c.theme.bg)
	if w := e.clip_waves[max(0, idx)];
	   idx >= 0 && w != nil && w.rate == a.rate && w.frames == a.frames {
		wave_plot(c, b, v, w, pcm, color)
	} else {
		label(
			c,
			b,
			"Unmute the recording or restore its source to see the waveform",
			c.theme.dim,
			.Caption,
			true,
		)
	}
	head := wave_x(b, v, wave_head(e, a))
	if head >= b.x && head < b.x + b.w {
		fill(c, {head, b.y, 1, b.h}, c.theme.playhead)
		tri(c, head - 5, b.y - 6, head + 5, b.y - 6, head, b.y, c.theme.playhead)
	}
	wave_edges(c, e, b, v, a, hit)
}
