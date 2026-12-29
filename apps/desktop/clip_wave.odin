package main

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:math"
import s "vendor:sdl3"

// Keep source peaks separate by channel and at a constant level across zooms.
// A base bin spans 0.67 ms at 48 kHz. Each level halves the previous one.
CLIP_BIN :: 32
Clip_Peak :: struct {
	low, high: [2]f32,
}
Clip_Wave :: struct {
	levels:       [24][]Clip_Peak,
	storage:      []Clip_Peak,
	frames, rate: int,
}

@(private)
merge_peak :: #force_inline proc(a, b: Clip_Peak) -> Clip_Peak {
	return {
		{min(a.low[0], b.low[0]), min(a.low[1], b.low[1])},
		{max(a.high[0], b.high[0]), max(a.high[1], b.high[1])},
	}
}

make_clip_wave :: proc(frames: [][2]f32, rate: int) -> Clip_Wave {
	w := Clip_Wave {
		frames = len(frames),
		rate   = rate,
	}
	n := (len(frames) + CLIP_BIN - 1) / CLIP_BIN
	count := 0
	for k := n; k > 1; k = (k + 1) / 2 {count += k}
	w.storage = make([]Clip_Peak, count + 1)
	w.levels[0] = w.storage[:n]
	for &peak, i in w.levels[0] {
		start := i * CLIP_BIN
		peak = {frames[start], frames[start]}
		for f in frames[start + 1:min(len(frames), start + CLIP_BIN)] {
			peak = merge_peak(peak, {f, f})
		}
	}
	at := n
	for level := 1; n > 1; level += 1 {
		prev := w.levels[level - 1]
		n = (n + 1) / 2
		w.levels[level] = w.storage[at:at + n]
		for &peak, i in w.levels[level] {
			peak = merge_peak(prev[2 * i], prev[min(2 * i + 1, len(prev) - 1)])
		}
		at += n
	}
	return w
}

// The UI owns only peak values, never a borrow from a retired audio plan.
// As with browser envelopes, reload and project switches invalidate assets.
// Reserve room for every currently decoded source before retaining peaks for
// muted lanes. Cycling solo must not accumulate a plan's worth per track.
sync_clip_waves :: proc(e: ^Editor) {
	e.clip_waves = {}
	if e.current.plan == nil {clear_waves(e); return}
	if e.root == "" {return}
	p := e.current.project
	needed: [model.MAX_ITEMS]bool
	pattern_sample: [model.MAX_ITEMS]int
	for pat, i in p.patterns {
		if len(pat.notes) != 1 {continue}
		n := pat.notes[0]
		if n.duration != 0 || n.key != 60 || n.tick != 0 {continue}
		if j := model.index(p.samples, n.sample);
		   j >= 0 && p.samples[j].kind == "" {needed[j] = true; pattern_sample[i] = j + 1}
	}
	sources: [model.MAX_ITEMS]audio.Sample
	remaining := audio.MAX_PROJECT_WAVE / size_of([2]f32)
	for sample, i in p.samples {
		if !needed[i] {continue}
		src, ok := audio.plan_sample(e.current.plan, sample.id)
		if !ok {continue}
		// Short one-shots normally show note marks. Retain stereo peaks for
		// explicit slices and a single recording matching its source length.
		show := len(src.frames) - 1 >= src.rate
		if !show {
			for a in p.audio_clips {if a.sample == sample.id {show = true; break}}
			if !show && len(p.clips) == 1 && len(p.tracks) == 1 {
				clip := p.clips[0]
				if j := model.index(p.patterns, clip.pattern);
				   j >= 0 && pattern_sample[j] == i + 1 {
					_, show = model.initial_audio_clip(
						clip,
						p.patterns[j],
						model.clock(p),
						src.rate,
						len(src.frames) - 1,
					)
				}
			}
		}
		if show {
			sources[i] = src
			remaining -= len(src.frames) - 1
		} else {needed[i] = false}
	}
	for w, i in e.waves {
		if w == nil {continue}
		src := sources[i]
		if src.frames != nil &&
		   (w.data.frames != len(src.frames) - 1 ||
				   w.data.rate != src.rate ||
				   audio.sample_generation(e.current.plan, p.samples[i].id) != w.generation) {
			delete(w.id)
			w.id = ""
		}
		if w.clip.frames == 0 {continue}
		keep := needed[i] && p.samples[i].id == w.id
		if src.frames != nil {
			keep = keep && w.clip.frames == len(src.frames) - 1 && w.clip.rate == src.rate
		} else if keep {
			keep = w.clip.frames <= remaining
			if keep {remaining -= w.clip.frames}
		}
		if !keep {delete(w.clip.storage); w.clip = {}}
	}
	for src, i in sources {
		if src.frames == nil {continue}
		w := e.waves[i]
		if w != nil && w.clip.frames > 0 {continue}
		envelope(e, i)
		e.waves[i].clip = make_clip_wave(src.frames[:len(src.frames) - 1], src.rate)
	}
	for slot, i in pattern_sample {
		j := slot - 1
		if j >= 0 && e.waves[j] != nil && e.waves[j].clip.frames > 0 {
			e.clip_waves[i] = &e.waves[j].clip
		}
	}
}

// Select 2..4 bins per column when possible. Rounding shared boundaries
// assigns a transient to one column, even during fractional pan.
Clip_Columns :: struct {
	bins:                                              []Clip_Peak,
	axis:                                              Clip_Axis,
	lower, limit:                                      f64,
	edge:                                              [2]Clip_Peak,
	fade_start, fade_in_end, fade_out_start, fade_end: f64,
}

clip_columns :: proc(
	w: ^Clip_Wave,
	view: Time_Window,
	tick: int,
	tempo: model.Clock,
	width: int,
	a := model.Audio_Clip{},
	samples: [][2]f32 = nil,
) -> Clip_Columns {
	if width < 1 || view.span <= 0 {return {}}
	lo, hi := 0, w.frames
	src := a
	if a.rate > 0 {
		if w.rate != a.rate || w.frames != a.frames {return {}}
		lo, hi = a.start_frame, a.end_frame
	} else if len(tempo.points) == 0 {
		per_tick := f64(w.rate) * 60000 / (f64(tempo.base_milli) * model.PPQ)
		start := f64(model.frame(tick, tempo, RATE)) * f64(w.rate) / RATE
		first, step := view.first * per_tick - start, view.span * per_tick / f64(width)
		return source_columns(w, first, step, lo, hi, a, samples)
	} else {
		src = {
			rate        = w.rate,
			origin_tick = tick,
		}
	}
	axis := clip_source_axis(view, tempo, width, src)
	step := axis.step
	if len(tempo.points) > 0 {
		// One level for the entire view keeps shared bin boundaries exact
		// across changes. Even a 400 BPM section gets full resolution.
		// At 20 BPM a pixel then spans at most 80 bins.
		step *= axis.ratio * (RATE * 60000) / (400000 * model.PPQ)
	}
	return source_columns(w, axis.first, step, lo, hi, a, samples, axis)
}

source_columns :: proc(
	w: ^Clip_Wave,
	first, step: f64,
	lo, hi: int,
	a: model.Audio_Clip,
	samples: [][2]f32,
	projection := Clip_Axis{},
) -> Clip_Columns {
	if lo < 0 || hi <= lo || hi > w.frames {return {}}
	level := 0
	stride := CLIP_BIN
	for step >= f64(4 * stride) && len(w.levels[level]) > 1 {
		stride *= 2
		level += 1
	}
	base, last := lo / stride, (hi - 1) / stride
	bins := w.levels[level][base:last + 1]
	edge := [2]Clip_Peak{bins[0], bins[len(bins) - 1]}
	// A coarse endpoint bin may contain transients outside the cut.
	if lo % stride != 0 || base == last && hi != w.frames {
		edge[0] = clip_edge_peak(w, samples, lo, min(hi, (base + 1) * stride))
	}
	if last != base && hi != w.frames && hi % stride != 0 {
		edge[1] = clip_edge_peak(w, samples, last * stride, hi)
	}
	size, offset := f64(stride), f64(base * stride)
	axis := projection
	if len(axis.tempo.points) == 0 {
		axis.first, axis.step = (first - offset) / size, step / size
	} else {
		axis.phase = (axis.phase - offset) / size
		axis.ratio /= size
	}
	return {
		bins = bins,
		edge = edge,
		axis = axis,
		lower = (f64(lo) - offset) / size,
		limit = (f64(hi) - offset) / size,
		fade_start = (f64(a.fade_start) - offset) / size,
		fade_in_end = (f64(a.fade_start + a.fade_in) - offset) / size,
		fade_out_start = (f64(a.fade_end - a.fade_out) - offset) / size,
		fade_end = (f64(a.fade_end) - offset) / size,
	}
}

clip_column :: proc(cols: Clip_Columns, x, right: int) -> (Clip_Peak, bool) {
	return clip_bin_peak(cols, clip_at_x(cols.axis, f64(x)), clip_at_x(cols.axis, f64(right)))
}

@(private)
clip_bin_peak :: proc(cols: Clip_Columns, left, right: f64) -> (Clip_Peak, bool) {
	from := max(cols.lower, left)
	to := min(cols.limit, right)
	if to <= from {return {}, false}
	center := (from + to) * 0.5
	i := min(int(center), len(cols.bins) - 1)
	end := i + 1
	if to - from >= 1 {
		i = min(int(from + 0.5), len(cols.bins) - 1)
		end = clamp(int(to + 0.5), i + 1, len(cols.bins))
	}
	// Include the cut's partial bin even if its midpoint was removed.
	if from == cols.lower {i = 0}
	if to == cols.limit {end = len(cols.bins)}
	peak := cols.edge[0] if i == 0 else cols.edge[1] if i == len(cols.bins) - 1 else cols.bins[i]
	for k in i + 1 ..< end {
		peak = merge_peak(peak, cols.edge[1] if k == len(cols.bins) - 1 else cols.bins[k])
	}
	if center < cols.fade_in_end ||
	   center > cols.fade_out_start && cols.fade_end > cols.fade_out_start {
		gain := f32(
			clip_fade_gain(
				center,
				cols.fade_start,
				cols.fade_in_end,
				cols.fade_out_start,
				cols.fade_end,
			),
		)
		peak.low *= gain
		peak.high *= gain
	}
	return peak, true
}

// Draw at device resolution. Keep the projection anchored to the full
// timeline, including when either edge of the clip is offscreen.
draw_clip_wave :: proc(
	c: ^Canvas,
	e: ^Editor,
	w: ^Clip_Wave,
	b: Box,
	tick: int,
	col: u32,
	border := 0,
	a := model.Audio_Clip{},
	handles := false,
	defer_fades := false,
) {
	if b.w < 1 || b.h < 6 {return}
	x0, width := px_span(LEFT - c.ox, c.w - LEFT - PAD, c.scale)
	x, span := px_span(b.x - c.ox, b.w, c.scale)
	y, height := px_span(b.y - c.oy, b.h, c.scale)
	if width <= 0 || span <= 0 {return}
	samples: [][2]f32
	if a.rate > 0 &&
	   (a.start_frame % CLIP_BIN != 0 || a.end_frame != w.frames && a.end_frame % CLIP_BIN != 0) {
		if src, ok := audio.plan_sample(e.current.plan, a.sample);
		   ok && src.rate == w.rate && len(src.frames) == w.frames + 1 {
			samples = src.frames[:w.frames]
		}
	}
	cols := clip_columns(
		w,
		timeline_window(e),
		tick,
		model.clock(e.current.project),
		int(width),
		a,
		samples,
	)
	if len(cols.bins) == 0 {return}
	// Fold peaks under the selection outline into the first and last
	// drawable columns, so the attack and final transient remain visible.
	left, total := px_span(b.x - border - c.ox, b.w + 2 * border, c.scale)
	rects: [512]s.FRect
	n := 0
	half := math.floor((height - 1) / 2)
	amp := (half - 1) * 0.5
	s.SetRenderDrawColor(c.renderer, u8(col >> 16), u8(col >> 8), u8(col), 255)
	// Project the shared boundary once, even with several changes per pixel.
	from := clip_at_x(cols.axis, f64(max(0, int(left - x0))))
	for i in 0 ..< int(span) {
		end := int(x - x0) + i + 1
		if i == int(span) - 1 {end = min(int(width), int(left + total - x0))}
		to := clip_at_x(cols.axis, f64(end))
		peak, ok := clip_bin_peak(cols, from, to)
		from = to
		if !ok {continue}
		for j in 0 ..< 2 {
			base := y + f32(j) * (height - half)
			top := math.round(amp * (1 - peak.high[j]))
			bottom := math.round(amp * (1 - peak.low[j]))
			rects[n] = {x + f32(i), base + top, 1, bottom - top + 1}
			n += 1
		}
		if n == len(rects) {s.RenderFillRects(c.renderer, &rects[0], i32(n)); n = 0}
	}
	if n > 0 {s.RenderFillRects(c.renderer, &rects[0], i32(n))}
	if a.rate > 0 && !defer_fades {draw_clip_fades(c, e, b, a, col, handles)}
}

// Pick a human clock interval that leaves a fixed label budget. Times
// are indexed from project zero, never accumulated from the left edge.
clock_marks :: proc(
	view: Time_Window,
	tempo: model.Clock,
	width: int,
) -> (
	first, last, step: int,
) {
	start := time_frame(tempo, view.first) / (RATE / 1000)
	end := time_frame(tempo, view.first + view.span) / (RATE / 1000)
	step = clock_spacing(end - start, width)
	// Start with the first mark inside the view. window_head returns a
	// single sentinel (-1) for *all* earlier frames, not their pixel offset.
	period := step * (RATE / 1000)
	first = (sample_at_tick(tempo, view.first) + period - 1) / period * step
	return first, int(end), step
}

@(private)
clock_spacing :: proc(ms: f64, width: int) -> int {
	minimum := 72 * ms / f64(max(1, width))
	for step in ([?]int{10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10_000, 15_000, 20_000, 30_000, 60_000, 120_000, 300_000, 600_000}) {
		if f64(step) >= minimum {return step}
	}
	return max(600_000, int(math.ceil(minimum / 600_000)) * 600_000)
}

recording_ms :: proc(frames, rate: int) -> int {return (frames * 1000 + rate / 2) / rate}

recording_scale :: proc(
	c: ^Canvas,
	e: ^Editor,
	b: Box,
	wave: ^Clip_Wave,
	col: u32,
	a := model.Audio_Clip{},
	sidebar := true,
) {
	if b.w < 2 {return}
	y := b.y + b.h + 2
	ink := tint(c.theme.panel, col, 36)
	for ch in 0 ..< 2 {
		at := b.y + (1 + ch * 2) * b.h / 4
		fill(c, {b.x, at, b.w, 1}, ink)
		if sidebar && b.h >= 145 {
			label(
				c,
				{LEFT - 27, at - 9, 23, 18},
				"L" if ch == 0 else "R",
				c.theme.dim,
				.Small,
				true,
			)
		}
	}
	fill(c, {b.x, y, b.w, 22}, tint(c.theme.panel, col, 7))
	buf: [32]byte
	if sidebar {
		duration := recording_ms(wave.frames, wave.rate)
		if a.rate > 0 {duration = recording_ms(a.end_frame - a.start_frame, a.rate)}
		label(c, {SIDE + 15, y, 60, 22}, "Duration", c.theme.dim, .Small)
		figures(
			c,
			{LEFT - 94, y, 78, 22},
			fmt.bprintf(
				buf[:],
				"%02d:%02d.%03d",
				duration / 60000,
				duration / 1000 % 60,
				duration % 1000,
			),
			c.theme.fg,
		)
	}
	view := timeline_window(e)
	width := c.w - LEFT - PAD
	tempo := model.clock(e.current.project)
	first, last, step := clock_marks(view, tempo, width)
	// Bound the number of marks by elapsed time across the whole view.
	// In slower passages skip labels that would overlap a previous one.
	next_label := b.x
	for ms := first; ms <= last; ms += step {
		x := LEFT + window_head(view, ms * (RATE / 1000), tempo, width)
		if x < b.x - 2 || x >= b.x + b.w {continue}
		x = max(x, b.x)
		fill(c, {x, y, 1, 6}, ink)
		if x < next_label || x + (39 if step >= 1000 else 62) > b.x + b.w {continue}
		next_label = x + 72
		text :=
			fmt.bprintf(buf[:], "%02d:%02d", ms / 60_000, ms / 1000 % 60) if step >= 1000 else fmt.bprintf(buf[:], "%02d:%02d.%02d", ms / 60_000, ms / 1000 % 60, ms / 10 % 100)
		label(c, {x + 5, y, min(61, b.x + b.w - x - 5), 22}, text, c.theme.dim, .Small)
	}
}
