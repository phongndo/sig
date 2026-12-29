// Interactive real-time visual editors for every built-in processor:
//  - Convolver: clean single-IR waveform + draggable envelope curve (Start, Fade In, Fade Out, End) + drag-drop audio IR
//  - Parametric EQ: exact log-frequency biquad curve (20 Hz..20 kHz, ±18 dB) + 5 color-coded draggable band nodes
//  - Compressor: live scrolling level history + draggable Threshold line + gain-reduction shading + transfer curve
//  - Limiter: live scrolling loudness envelope + draggable Ceiling line + gain-reduction curtain
//  - Custom DSP: mode selector pills + real-time waveshaper transfer curve
package main

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:math"
import "core:strings"
import s "vendor:sdl3"

FX_Drag_Kind :: enum {
	None,
	EQ_Node,
	IR_Handle,
	Comp_Thresh,
	Lim_Ceiling,
}

@(private)
fx_graph_drag_action :: proc(fx_idx, handle: int) -> Action {
	return {op = .MixDrag, delta = int(Mix_Op.FX_Graph), row = fx_idx, col = handle}
}

@(private)
fx_eq_freq_to_x :: proc(b: Box, freq: f64) -> int {
	lo := math.log10(20.0)
	hi := math.log10(20000.0)
	t := clamp((math.log10(clamp(freq, 20.0, 20000.0)) - lo) / (hi - lo), 0.0, 1.0)
	return b.x + int(math.round(t * f64(max(1, b.w - 1))))
}

@(private)
fx_eq_x_to_freq :: proc(b: Box, x: int) -> f64 {
	lo := math.log10(20.0)
	hi := math.log10(20000.0)
	t := clamp(f64(x - b.x) / f64(max(1, b.w - 1)), 0.0, 1.0)
	return math.pow(10.0, lo + t * (hi - lo))
}

@(private)
fx_eq_db_to_y :: proc(b: Box, db: f64) -> int {
	t := clamp((18.0 - db) / 36.0, 0.0, 1.0)
	return b.y + int(math.round(t * f64(max(1, b.h - 1))))
}

@(private)
fx_eq_y_to_db :: proc(b: Box, y: int) -> f64 {
	t := clamp(f64(y - b.y) / f64(max(1, b.h - 1)), 0.0, 1.0)
	return clamp(18.0 - t * 36.0, -18.0, 18.0)
}

@(private)
fx_eq_band_names :: proc(band: int) -> (freq_param, gain_param: string, fmin, fmax: f64) {
	switch band {
	case 0:
		return "high_pass_hz", "", 0.0, 500.0
	case 1:
		return "band1_freq", "band1_gain", 20.0, 500.0
	case 2:
		return "band2_freq", "band2_gain", 60.0, 2000.0
	case 3:
		return "band3_freq", "band3_gain", 300.0, 8000.0
	case 4:
		return "band4_freq", "band4_gain", 1500.0, 20000.0
	}
	return "", "", 20.0, 20000.0
}

// ============================================================================
// 1. Convolver: Clean 1-Default-IR Waveform + Draggable Envelope + Drag-Drop
// ============================================================================

@(private)
convolver_visual_view :: proc(c: ^Canvas, e: ^Editor, b: Box, fx_idx: int, a: ^Action) {
	fx := &e.current.project.effects[fx_idx]
	m := &e.mix

	wf := Box{b.x, b.y, b.w, max(64, b.h - 20)}
	m.fx_graph_box = wf
	frame_box(c, wf, c.theme.bg, c.theme.rule)

	// Read current shape + multipoint custom envelope breakpoints (or live-dragged preview).
	ir_start := model.effect_value(fx, "ir_start")
	ir_end := model.effect_value(fx, "ir_end")
	fade_in := model.effect_value(fx, "fade_in_ms")
	fade_out := model.effect_value(fx, "fade_out_ms")
	rev := model.effect_value(fx, "reverse") >= 0.5
	env_pts := [3][2]f64 {
		{model.effect_value(fx, "env1_x"), model.effect_value(fx, "env1_y")},
		{model.effect_value(fx, "env2_x"), model.effect_value(fx, "env2_y")},
		{model.effect_value(fx, "env3_x"), model.effect_value(fx, "env3_y")},
	}
	if m.fx_drag_kind == .IR_Handle && m.fx_drag_fx == fx_idx {
		switch m.fx_drag_sub {
		case 0:
			ir_start = m.fx_drag_x
		case 1:
			fade_in = m.fx_drag_x
		case 2:
			fade_out = m.fx_drag_x
		case 3:
			ir_end = m.fx_drag_x
		case 4, 5, 6:
			pi := m.fx_drag_sub - 4
			env_pts[pi] = {m.fx_drag_x, m.fx_drag_y}
		}
	}

	// Cache the UNSHAPED raw impulse waveform so the user sees the full IR and
	// drags the orange envelope curve over it (just like Fruity Convolver).
	raw_shape := audio.Convolver_Shape {
		ir_start = 0.0,
		ir_end   = 1.0,
		reverse  = rev,
	}
	cache := &m.ir_wave
	cur_id := mix_id(fx.asset)
	if !cache.valid || cache.asset != cur_id || cache.shape != raw_shape {
		peaks, raw_ms, perr := audio.convolver_waveform_info(
			e.root,
			fx.asset,
			RATE,
			raw_shape,
			len(cache.peaks),
			context.temp_allocator,
		)
		cache.asset = cur_id
		cache.shape = raw_shape
		cache.raw_ms = raw_ms
		cache.peaks = {}
		if perr == "" && len(peaks) == len(cache.peaks) {
			copy(cache.peaks[:], peaks)
			cache.valid = true
		} else {
			cache.valid = false
		}
	}

	raw_ms := max(100.0, cache.raw_ms)
	inner := Box{wf.x + 4, wf.y + 4, max(8, wf.w - 8), max(8, wf.h - 8)}
	mid_y := inner.y + inner.h / 2

	// Subtle time grid lines (4 divisions)
	for gi in 1 ..< 4 {
		gx := inner.x + inner.w * gi / 4
		fill(c, {gx, inner.y, 1, inner.h}, c.theme.line)
	}
	fill(c, {inner.x, mid_y, inner.w, 1}, c.theme.line)

	// Compute envelope X positions in pixels along [0..1] of raw IR duration.
	x_start := inner.x + int(math.round(ir_start * f64(inner.w)))
	x_end := inner.x + int(math.round(ir_end * f64(inner.w)))
	ir_span := max(0.01, ir_end - ir_start)
	span_ms := ir_span * raw_ms
	fi_frac := clamp(fade_in / raw_ms, 0.0, ir_span)
	fo_frac := clamp(fade_out / raw_ms, 0.0, ir_span)
	x_fi := inner.x + int(math.round((ir_start + fi_frac) * f64(inner.w)))
	x_fo := inner.x + int(math.round((ir_end - fo_frac) * f64(inner.w)))

	eval_env := proc(frac, ir_start, ir_end, fi_frac, fo_frac: f64, pts: [3][2]f64) -> f64 {
		if frac < ir_start || frac > ir_end {return 0.0}
		env := 1.0
		if fi_frac > 1e-5 && frac < ir_start + fi_frac {
			u := (frac - ir_start) / fi_frac
			env *= 0.5 - 0.5 * math.cos(math.PI * u)
		}
		if fo_frac > 1e-5 && frac > ir_end - fo_frac {
			u := (ir_end - frac) / fo_frac
			env *= 0.5 - 0.5 * math.cos(math.PI * u)
		}
		local_f := clamp((frac - ir_start) / max(0.01, ir_end - ir_start), 0.0, 1.0)
		env *= audio.convolver_multipoint_gain(pts, local_f)
		return env
	}

	// Draw waveform: dimmed ghost outside, shaped active waveform inside!
	if cache.valid && inner.w > 4 {
		max_h := max(2, (inner.h - 4) / 2)
		for px in 0 ..< inner.w {
			frac := f64(px) / f64(inner.w)
			bin := px * len(cache.peaks) / inner.w
			raw_amp := f64(cache.peaks[bin])
			env := eval_env(frac, ir_start, ir_end, fi_frac, fo_frac, env_pts)
			ghost_h := max(1, int(math.round(raw_amp * f64(max_h))))
			fill(
				c,
				{inner.x + px, mid_y - ghost_h, 1, ghost_h * 2},
				tint(c.theme.bg, c.theme.soft, 28),
			)
			if env > 0.01 {
				sh_h := max(1, int(math.round(raw_amp * env * f64(max_h))))
				fill(c, {inner.x + px, mid_y - sh_h, 1, sh_h * 2}, c.theme.fg)
			}
		}
	}

	// Draw smooth glowing orange amplitude envelope curve across the waveform!
	top_y := inner.y + 4
	bot_y := inner.y + inner.h - 4
	prev_x, prev_y := inner.x, bot_y
	steps :: 72
	for si in 0 ..= steps {
		frac := f64(si) / f64(steps)
		px := inner.x + int(math.round(frac * f64(inner.w)))
		env := eval_env(frac, ir_start, ir_end, fi_frac, fo_frac, env_pts)
		py := bot_y - int(math.round(env * f64(bot_y - top_y)))
		if si > 0 {line(c, prev_x, prev_y, px, py, c.theme.accent, 2.0)}
		prev_x, prev_y = px, py
	}

	// 4 Core Handles (0..3) + up to 3 Custom Multipoint Breakpoints (4..6)!
	hit_handle := -1
	core_handles := [4][2]int{{x_start, bot_y}, {x_fi, top_y}, {x_fo, top_y}, {x_end, bot_y}}
	for hi in 0 ..< 4 {
		hx, hy := core_handles[hi][0], core_handles[hi][1]
		hb := Box{hx - 7, hy - 7, 14, 14}
		hot :=
			over(c, hb) ||
			(m.fx_drag_kind == .IR_Handle && m.fx_drag_fx == fx_idx && m.fx_drag_sub == hi)
		if over(c, hb) {hit_handle = hi}
		r := 5 if hot else 4
		frame_box(
			c,
			{hx - r, hy - r, r * 2, r * 2},
			c.theme.accent if hot else c.theme.fg,
			c.theme.bg,
		)
	}
	free_slot := -1
	for pi in 0 ..< 3 {
		if env_pts[pi][0] <= 0.001 || env_pts[pi][0] >= 0.999 {
			if free_slot < 0 {free_slot = pi}
			continue
		}
		frac := ir_start + env_pts[pi][0] * ir_span
		hx := inner.x + int(math.round(frac * f64(inner.w)))
		hy := bot_y - int(math.round(clamp(env_pts[pi][1], 0.0, 1.0) * f64(bot_y - top_y)))
		hb := Box{hx - 8, hy - 8, 16, 16}
		hi := 4 + pi
		hot :=
			over(c, hb) ||
			(m.fx_drag_kind == .IR_Handle && m.fx_drag_fx == fx_idx && m.fx_drag_sub == hi)
		if over(c, hb) {hit_handle = hi}
		r := 6 if hot else 5
		frame_box(
			c,
			{hx - r, hy - r, r * 2, r * 2},
			c.theme.accent if hot else c.theme.tracks[pi % len(c.theme.tracks)],
			c.theme.fg if hot else c.theme.bg,
		)
	}
	if hit_handle >= 0 {
		a^ = fx_graph_drag_action(fx_idx, hit_handle)
	} else if over(c, wf) && free_slot >= 0 {
		// Clicking inside the waveform adds & drags a new custom envelope point!
		a^ = fx_graph_drag_action(fx_idx, 4 + free_slot)
	}

	// Clean bottom bar with real time in seconds + explicit Load IR button (no clipping!)
	foot := Box{b.x, wf.y + wf.h + 3, b.w, 16}
	dur_txt := fmt.tprintf(
		"%.2fs (in %.0fms · out %.0fms)%s",
		span_ms / 1000.0,
		fade_in,
		fade_out,
		" · REV" if rev else "",
	)
	load_b := Box{foot.x + foot.w - 64, foot.y, 64, 16}
	lhot := over(c, load_b)
	fitted_label(
		c,
		{foot.x + 2, foot.y, max(40, foot.w - 70), foot.h},
		dur_txt,
		c.theme.dim,
		.Small,
	)
	frame_box(
		c,
		load_b,
		c.theme.hover if lhot else c.theme.strip,
		c.theme.accent if lhot else c.theme.rule,
	)
	label(c, load_b, "Load IR", c.theme.accent if lhot else c.theme.fg, .Small, true)
	if lhot {a^ = mix_button(.Import_IR)}
}

// ============================================================================
// 2. Parametric EQ: Fruity Parametric EQ 2-Style Interactive Visual Curve
// ============================================================================

@(private)
eq_visual_view :: proc(c: ^Canvas, e: ^Editor, b: Box, fx_idx: int, a: ^Action) {
	fx := &e.current.project.effects[fx_idx]
	m := &e.mix

	graph := Box{b.x, b.y + 14, b.w, max(76, b.h - 28)}
	m.fx_graph_box = graph
	frame_box(c, graph, c.theme.bg, c.theme.rule)

	// Top frequency zone labels (SUB, BASS, LOW MID, MID, HI MID, AIR)
	zones := [6]struct {
		name: string,
		hz:   f64,
	}{{"SUB", 38}, {"BASS", 110}, {"LO-M", 320}, {"MID", 1000}, {"HI-M", 3200}, {"AIR", 11000}}
	for z in zones {
		zx := fx_eq_freq_to_x(graph, z.hz)
		label(c, {zx - 22, b.y, 44, 13}, z.name, c.theme.soft, .Small, true)
	}

	// Vertical log-frequency grid + bottom labels
	grid_hz := [7]struct {
		hz:  f64,
		lbl: string,
	} {
		{50, "50"},
		{100, "100"},
		{200, "200"},
		{500, "500"},
		{1000, "1k"},
		{5000, "5k"},
		{10000, "10k"},
	}
	for g in grid_hz {
		gx := fx_eq_freq_to_x(graph, g.hz)
		fill(c, {gx, graph.y + 1, 1, graph.h - 2}, c.theme.line)
		label(c, {gx - 16, graph.y + graph.h + 1, 32, 12}, g.lbl, c.theme.soft, .Small, true)
	}
	// Horizontal dB grid (+12, +6, 0, -6, -12)
	for db in ([5]f64{12, 6, 0, -6, -12}) {
		gy := fx_eq_db_to_y(graph, db)
		col := c.theme.rule if db == 0 else c.theme.line
		fill(c, {graph.x + 1, gy, graph.w - 2, 1}, col)
	}

	// Build effective EQ params (overlaying live dragged node for 120 FPS curve response!)
	eqp := audio.eq_params_from_effect(fx)
	if m.fx_drag_kind == .EQ_Node && m.fx_drag_fx == fx_idx {
		switch m.fx_drag_sub {
		case 0:
			eqp.high_pass_hz = m.fx_drag_x
		case 1:
			eqp.band1_freq, eqp.band1_gain = m.fx_drag_x, m.fx_drag_y
		case 2:
			eqp.band2_freq, eqp.band2_gain = m.fx_drag_x, m.fx_drag_y
		case 3:
			eqp.band3_freq, eqp.band3_gain = m.fx_drag_x, m.fx_drag_y
		case 4:
			eqp.band4_freq, eqp.band4_gain = m.fx_drag_x, m.fx_drag_y
		}
	}

	// Evaluate exact composite biquad curve across 96 log-spaced points!
	N_PTS :: 96
	freqs: [N_PTS]f64
	dbs: [N_PTS]f64
	for i in 0 ..< N_PTS {
		x := graph.x + i * max(1, graph.w - 1) / (N_PTS - 1)
		freqs[i] = fx_eq_x_to_freq(graph, x)
	}
	audio.eq_response_curve(eqp, RATE, freqs[:], dbs[:])

	zero_y := fx_eq_db_to_y(graph, 0.0)
	prev_x, prev_y := graph.x, zero_y
	for i in 0 ..< N_PTS {
		px := graph.x + i * max(1, graph.w - 1) / (N_PTS - 1)
		py := fx_eq_db_to_y(graph, dbs[i])
		// Subtle tinted fill between 0 dB line and curve
		if py < zero_y {
			fill(
				c,
				{px, py, max(2, graph.w / N_PTS + 1), zero_y - py},
				tint(c.theme.bg, c.theme.accent, 22),
			)
		} else if py > zero_y {
			fill(
				c,
				{px, zero_y, max(2, graph.w / N_PTS + 1), py - zero_y},
				tint(c.theme.bg, c.theme.accent, 18),
			)
		}
		if i > 0 {
			line(c, prev_x, prev_y, px, py, c.theme.fg, 2.0)
		}
		prev_x, prev_y = px, py
	}

	// 5 Color-Coded Draggable Band Nodes: HP, 1, 2, 3, 4
	node_freq := [5]f64 {
		max(20.0, eqp.high_pass_hz),
		eqp.band1_freq,
		eqp.band2_freq,
		eqp.band3_freq,
		eqp.band4_freq,
	}
	node_gain := [5]f64 {
		0.0 if eqp.high_pass_hz >= 20.0 else -15.0,
		eqp.band1_gain,
		eqp.band2_gain,
		eqp.band3_gain,
		eqp.band4_gain,
	}
	node_lbl := [5]string{"HP", "1", "2", "3", "4"}
	active_node := -1
	for bi in 0 ..< 5 {
		nx := fx_eq_freq_to_x(graph, node_freq[bi])
		ny := fx_eq_db_to_y(graph, node_gain[bi])
		nb := Box{nx - 10, ny - 10, 20, 20}
		col := c.theme.tracks[bi % len(c.theme.tracks)]
		dragging := m.fx_drag_kind == .EQ_Node && m.fx_drag_fx == fx_idx && m.fx_drag_sub == bi
		hot := over(c, nb) || dragging
		if over(c, nb) {
			active_node = bi
			a^ = fx_graph_drag_action(fx_idx, bi)
		}
		if dragging {active_node = bi}
		rad := 9 if hot else 7
		frame_box(
			c,
			{nx - rad, ny - rad, rad * 2, rad * 2},
			col if hot else tint(c.theme.bg, col, 65),
			c.theme.fg if hot else col,
		)
		label(
			c,
			{nx - rad, ny - rad, rad * 2, rad * 2},
			node_lbl[bi],
			c.theme.bg if hot else c.theme.fg,
			.Small,
			true,
		)
	}

	// Crisp live readout badge in top-right when hovering or dragging a band node
	if active_node >= 0 {
		txt: string
		if active_node == 0 {
			txt =
				fmt.tprintf("HPF %.0f Hz", eqp.high_pass_hz) if eqp.high_pass_hz >= 20 else "HPF Off (drag right)"
		} else {
			txt = fmt.tprintf(
				"B%d · %.0f Hz · %+.1f dB",
				active_node,
				node_freq[active_node],
				node_gain[active_node],
			)
		}
		badge := Box{graph.x + graph.w - 148, graph.y + 4, 144, 18}
		frame_box(c, badge, c.theme.strip, c.theme.accent)
		label(c, badge, txt, c.theme.fg, .Small, true)
	}
}

// ============================================================================
// 3 & 4. Compressor & Limiter: Live Scrolling Oscilloscope + Draggable Threshold/Ceiling
// ============================================================================

@(private)
fx_dyn_sample_meter :: proc(e: ^Editor, ch_row: int) {
	m := &e.mix
	now := s.GetTicks()
	if now - m.dyn_last_tick < 25 {return}
	m.dyn_last_tick = now
	lvl: f32
	if ch_row < 0 {
		lvl = max(e.meters[0], e.meters[1])
	} else if ch_row < len(e.channels) {
		lvl = max(e.channels[ch_row][0], e.channels[ch_row][1])
	}
	m.dyn_hist[m.dyn_pos] = lvl
	m.dyn_pos = (m.dyn_pos + 1) % len(m.dyn_hist)
}

@(private)
fx_lin_to_db :: proc(v: f32) -> f64 {
	if v <= 1e-4 {return -60.0}
	return clamp(20.0 * math.log10(f64(v)), -60.0, 0.0)
}

@(private)
compressor_visual_view :: proc(c: ^Canvas, e: ^Editor, b: Box, fx_idx, ch_row: int, a: ^Action) {
	fx := &e.current.project.effects[fx_idx]
	m := &e.mix
	fx_dyn_sample_meter(e, ch_row)

	// Left 65%: live scrolling level + draggable Threshold line + Gain-Reduction shading
	// Right 35%: static Transfer Curve (Input vs Output dB with Threshold & Ratio knee)
	curve_w := min(104, b.w / 3)
	scope := Box{b.x, b.y, b.w - curve_w - 6, b.h}
	curve := Box{scope.x + scope.w + 6, b.y, curve_w, b.h}
	m.fx_graph_box = scope

	frame_box(c, scope, c.theme.bg, c.theme.rule)
	frame_box(c, curve, c.theme.bg, c.theme.rule)

	thresh := model.effect_value(fx, "threshold_db")
	if m.fx_drag_kind == .Comp_Thresh && m.fx_drag_fx == fx_idx {thresh = m.fx_drag_y}
	ratio := max(1.0, model.effect_value(fx, "ratio"))
	knee := model.effect_value(fx, "knee_db")

	// dB to Y helper over [-60..0 dB]
	db_y := proc(box: Box, db: f64) -> int {
		t := clamp(-db / 60.0, 0.0, 1.0)
		return box.y + 3 + int(math.round(t * f64(max(1, box.h - 6))))
	}
	// Grid lines (-12, -24, -36, -48 dB)
	for g in ([4]f64{-12, -24, -36, -48}) {
		fill(c, {scope.x + 1, db_y(scope, g), scope.w - 2, 1}, c.theme.line)
	}

	// Scrolling level bars + orange gain-reduction curtain from top when signal > threshold!
	n := len(m.dyn_hist)
	inner_w := max(1, scope.w - 4)
	bot_y := scope.y + scope.h - 2
	for i in 0 ..< n {
		idx := (m.dyn_pos + i) % n
		db := fx_lin_to_db(m.dyn_hist[idx])
		x0 := scope.x + 2 + i * inner_w / n
		x1 := scope.x + 2 + (i + 1) * inner_w / n
		bw := max(1, x1 - x0)
		sy := db_y(scope, db)
		if sy < bot_y {
			fill(c, {x0, sy, bw, bot_y - sy}, tint(c.theme.bg, c.theme.fg, 35))
		}
		if db > thresh {
			gr := (db - thresh) * (1.0 - 1.0 / ratio)
			gr_h := int(math.round(clamp(gr / 30.0, 0.0, 1.0) * f64(scope.h / 2)))
			if gr_h > 0 {
				fill(c, {x0, scope.y + 2, bw, gr_h}, c.theme.warn)
			}
		}
	}

	// Draggable Threshold line
	ty := db_y(scope, thresh)
	hot := over(c, scope) || (m.fx_drag_kind == .Comp_Thresh && m.fx_drag_fx == fx_idx)
	fill(c, {scope.x + 1, ty, scope.w - 2, 2 if hot else 1}, c.theme.accent)
	label(
		c,
		{scope.x + 4, clamp(ty - 14, scope.y + 2, scope.y + scope.h - 16), 92, 14},
		fmt.tprintf("Thresh %.1f dB", thresh),
		c.theme.accent,
		.Small,
	)
	if over(c, scope) {a^ = fx_graph_drag_action(fx_idx, 0)}

	// Right pane: Compression Transfer Curve (-60..0 dB)
	line(
		c,
		curve.x + 3,
		curve.y + curve.h - 3,
		curve.x + curve.w - 3,
		curve.y + 3,
		c.theme.line,
		1.0,
	)
	prev_x, prev_y := curve.x + 3, curve.y + curve.h - 3
	for si in 0 ..= 24 {
		in_db := -60.0 + f64(si) * 60.0 / 24.0
		out_db := in_db
		if knee > 0.1 && abs(in_db - thresh) <= knee * 0.5 {
			d := in_db - thresh + knee * 0.5
			out_db = in_db + (1.0 / ratio - 1.0) * d * d / (2.0 * knee)
		} else if in_db > thresh {
			out_db = thresh + (in_db - thresh) / ratio
		}
		px := curve.x + 3 + si * max(1, curve.w - 6) / 24
		py := db_y(curve, out_db)
		if si > 0 {line(c, prev_x, prev_y, px, py, c.theme.accent, 2.0)}
		prev_x, prev_y = px, py
	}
	label(
		c,
		{curve.x + 3, curve.y + 2, curve.w - 6, 13},
		fmt.tprintf("%.1f:1", ratio),
		c.theme.dim,
		.Small,
	)
}

@(private)
limiter_visual_view :: proc(c: ^Canvas, e: ^Editor, b: Box, fx_idx, ch_row: int, a: ^Action) {
	fx := &e.current.project.effects[fx_idx]
	m := &e.mix
	fx_dyn_sample_meter(e, ch_row)
	m.fx_graph_box = b
	frame_box(c, b, c.theme.bg, c.theme.rule)

	ceil_db := model.effect_value(fx, "ceiling_db")
	if m.fx_drag_kind == .Lim_Ceiling && m.fx_drag_fx == fx_idx {ceil_db = m.fx_drag_y}
	drive_db := model.effect_value(fx, "drive_db")

	db_y := proc(box: Box, db: f64) -> int {
		t := clamp(-db / 36.0, 0.0, 1.0)
		return box.y + 4 + int(math.round(t * f64(max(1, box.h - 8))))
	}
	for g in ([4]f64{-6, -12, -18, -24}) {
		fill(c, {b.x + 1, db_y(b, g), b.w - 2, 1}, c.theme.line)
	}

	n := len(m.dyn_hist)
	inner_w := max(1, b.w - 4)
	bot_y := b.y + b.h - 2
	cy := db_y(b, ceil_db)
	for i in 0 ..< n {
		idx := (m.dyn_pos + i) % n
		in_db := fx_lin_to_db(m.dyn_hist[idx]) + drive_db
		x0 := b.x + 2 + i * inner_w / n
		x1 := b.x + 2 + (i + 1) * inner_w / n
		bw := max(1, x1 - x0)
		lim_db := min(in_db, ceil_db)
		ly := db_y(b, lim_db)
		if ly < bot_y {
			fill(c, {x0, ly, bw, bot_y - ly}, tint(c.theme.bg, c.theme.fg, 40))
		}
		if in_db > ceil_db {
			gr := in_db - ceil_db
			gr_h := int(math.round(clamp(gr / 18.0, 0.0, 1.0) * f64(b.h / 2)))
			if gr_h > 0 {
				fill(c, {x0, cy, bw, min(gr_h, bot_y - cy)}, c.theme.warn)
			}
		}
	}

	// Draggable Ceiling line (Fruity Limiter style!)
	hot := over(c, b) || (m.fx_drag_kind == .Lim_Ceiling && m.fx_drag_fx == fx_idx)
	fill(c, {b.x + 1, cy, b.w - 2, 2 if hot else 1}, c.theme.accent)
	label(
		c,
		{b.x + 6, clamp(cy - 14, b.y + 2, b.y + b.h - 16), 140, 14},
		fmt.tprintf("Ceiling %.1f dB · Drive %+.1f", ceil_db, drive_db),
		c.theme.accent,
		.Small,
	)
	if over(c, b) {a^ = fx_graph_drag_action(fx_idx, 0)}
}

// ============================================================================
// 5. Custom DSP: Mode Pills + Real-Time Waveshaper Transfer Curve
// ============================================================================

@(private)
custom_dsp_visual_view :: proc(c: ^Canvas, e: ^Editor, b: Box, fx_idx: int, a: ^Action) {
	fx := &e.current.project.effects[fx_idx]
	custom_dsp_mode_bar(c, {b.x, b.y, b.w, 24}, fx, a)
	g := Box{b.x, b.y + 28, b.w, max(44, b.h - 28)}
	frame_box(c, g, c.theme.bg, c.theme.rule)

	mid_x := g.x + g.w / 2
	mid_y := g.y + g.h / 2
	fill(c, {g.x + 1, mid_y, g.w - 2, 1}, c.theme.line)
	fill(c, {mid_x, g.y + 1, 1, g.h - 2}, c.theme.line)
	// Unity diagonal reference
	line(c, g.x + 4, g.y + g.h - 4, g.x + g.w - 4, g.y + 4, c.theme.line, 1.0)

	drive := model.effect_value(fx, "drive")
	bias := model.effect_value(fx, "bias")
	fold := model.effect_value(fx, "fold")
	mix_v := model.effect_value(fx, "mix")
	bits := model.effect_value(fx, "bits")
	levels := math.pow(2.0, clamp(bits, 2.0, 24.0) - 1.0)

	prev_x, prev_y := g.x + 4, g.y + g.h - 4
	steps :: 64
	for si in 0 ..= steps {
		x := -1.0 + 2.0 * f64(si) / f64(steps)
		w := x
		switch fx.asset {
		case "", ":soft_clip":
			norm := math.tanh(drive)
			inv := 1.0 / max(norm, 0.05)
			w = (math.tanh((x + bias * 0.25) * drive) - math.tanh(bias * 0.25 * drive)) * inv
		case ":tape":
			al := x * drive + bias * 0.35
			w = al / (1.0 + abs(al) + 0.2 * al * al)
		case ":wavefold":
			w = math.sin((x + bias * 0.2) * drive * (1.0 + fold))
		case ":bitcrush":
			w = math.round(x * levels) / levels
		case:
			w = math.tanh(x * drive)
		}
		y_val := clamp(x * (1.0 - mix_v) + w * mix_v, -1.0, 1.0)
		px := g.x + 4 + si * max(1, g.w - 8) / steps
		py := mid_y - int(math.round(y_val * f64(max(1, g.h / 2 - 4))))
		if si > 0 {line(c, prev_x, prev_y, px, py, c.theme.accent, 2.0)}
		prev_x, prev_y = px, py
	}
	if strings.has_prefix(fx.asset, "expr:") {
		fitted_label(c, {g.x + 6, g.y + 3, g.w - 12, 14}, fx.asset, c.theme.accent, .Small)
	}
}

// ============================================================================
// Interactive Graph Drag Lifecycle (begin / motion / finish)
// ============================================================================

@(private)
fx_graph_begin :: proc(c: ^Canvas, e: ^Editor, d: ^Drag, right: bool) -> bool {
	p := e.current.project
	idx := d.action.row
	if idx < 0 || idx >= len(p.effects) {return false}
	fx := &p.effects[idx]
	m := &e.mix

	switch fx.kind {
	case "eq":
		band := d.action.col
		if band < 0 || band > 4 {return false}
		if right {
			fp, gp, _, _ := fx_eq_band_names(band)
			if band == 0 {
				edit(e, encode(struct {
						op, effect, name: string,
						value:            f64,
					}{"parameter.set", fx.id, fp, 0.0}))
			} else {
				edit(e, encode(struct {
						op, effect, name: string,
						value:            f64,
					}{"parameter.set", fx.id, gp, 0.0}))
			}
			return false
		}
		m.fx_drag_kind = .EQ_Node
		m.fx_drag_fx = idx
		m.fx_drag_sub = band
		fx_graph_motion(c, e, d)
		return true

	case "convolver":
		h := d.action.col
		if h < 0 || h > 6 {return false}
		if right {
			if h < 4 {
				names := [4]string{"ir_start", "fade_in_ms", "fade_out_ms", "ir_end"}
				inits := [4]f64{0.0, 0.0, 0.0, 1.0}
				edit(e, encode(struct {
						op, effect, name: string,
						value:            f64,
					}{"parameter.set", fx.id, names[h], inits[h]}))
			} else {
				pi := h - 4
				xnames := [3]string{"env1_x", "env2_x", "env3_x"}
				ynames := [3]string{"env1_y", "env2_y", "env3_y"}
				c1 := encode(struct {
					op, effect, name: string,
					value:            f64,
				}{"parameter.set", fx.id, xnames[pi], 0.0})
				c2 := encode(struct {
					op, effect, name: string,
					value:            f64,
				}{"parameter.set", fx.id, ynames[pi], 1.0})
				edit(e, fmt.tprintf("%s,%s", c1, c2))
			}
			return false
		}
		m.fx_drag_kind = .IR_Handle
		m.fx_drag_fx = idx
		m.fx_drag_sub = h
		fx_graph_motion(c, e, d)
		if h >= 4 {d.moved = true}
		return true

	case "compressor":
		if right {
			edit(e, encode(struct {
					op, effect, name: string,
					value:            f64,
				}{"parameter.set", fx.id, "threshold_db", -18.0}))
			return false
		}
		m.fx_drag_kind = .Comp_Thresh
		m.fx_drag_fx = idx
		m.fx_drag_sub = 0
		fx_graph_motion(c, e, d)
		return true

	case "limiter":
		if right {
			edit(e, encode(struct {
					op, effect, name: string,
					value:            f64,
				}{"parameter.set", fx.id, "ceiling_db", -1.0}))
			return false
		}
		m.fx_drag_kind = .Lim_Ceiling
		m.fx_drag_fx = idx
		m.fx_drag_sub = 0
		fx_graph_motion(c, e, d)
		return true
	}
	return false
}

@(private)
fx_graph_motion :: proc(c: ^Canvas, e: ^Editor, d: ^Drag) {
	p := e.current.project
	m := &e.mix
	if m.fx_drag_fx < 0 || m.fx_drag_fx >= len(p.effects) {return}
	fx := &p.effects[m.fx_drag_fx]
	b := m.fx_graph_box
	if b.w <= 4 || b.h <= 4 {return}

	switch m.fx_drag_kind {
	case .None:
	case .EQ_Node:
		_, _, fmin, fmax := fx_eq_band_names(m.fx_drag_sub)
		hz := fx_eq_x_to_freq(b, c.mx)
		if m.fx_drag_sub == 0 {
			m.fx_drag_x = 0.0 if hz < 22.0 else clamp(hz, 20.0, 500.0)
			m.fx_drag_y = 0.0
		} else {
			m.fx_drag_x = math.round(clamp(hz, fmin, fmax))
			m.fx_drag_y = math.round(fx_eq_y_to_db(b, c.my) * 10.0) / 10.0
		}
	case .IR_Handle:
		inner_w := max(1, b.w - 8)
		frac := clamp(f64(c.mx - (b.x + 4)) / f64(inner_w), 0.0, 1.0)
		raw_ms := max(100.0, m.ir_wave.raw_ms)
		cur_start := model.effect_value(fx, "ir_start")
		cur_end := model.effect_value(fx, "ir_end")
		switch m.fx_drag_sub {
		case 0:
			m.fx_drag_x = math.round(clamp(frac, 0.0, min(0.95, cur_end - 0.02)) * 100.0) / 100.0
		case 1:
			ms := max(0.0, (frac - cur_start) * raw_ms)
			m.fx_drag_x = math.round(clamp(ms, 0.0, 2000.0))
		case 2:
			ms := max(0.0, (cur_end - frac) * raw_ms)
			m.fx_drag_x = math.round(clamp(ms, 0.0, 5000.0))
		case 3:
			m.fx_drag_x = math.round(clamp(frac, max(0.05, cur_start + 0.02), 1.0) * 100.0) / 100.0
		case 4, 5, 6:
			ir_span := max(0.01, cur_end - cur_start)
			local_x := clamp((frac - cur_start) / ir_span, 0.02, 0.98)
			inner_h := max(1, b.h - 16)
			local_y := clamp(1.0 - f64(c.my - (b.y + 8)) / f64(inner_h), 0.0, 1.0)
			m.fx_drag_x = math.round(local_x * 100.0) / 100.0
			m.fx_drag_y = math.round(local_y * 100.0) / 100.0
		}
	case .Comp_Thresh:
		t := clamp(f64(c.my - (b.y + 3)) / f64(max(1, b.h - 6)), 0.0, 1.0)
		m.fx_drag_y = math.round(clamp(-t * 60.0, -60.0, 0.0) * 10.0) / 10.0
	case .Lim_Ceiling:
		t := clamp(f64(c.my - (b.y + 4)) / f64(max(1, b.h - 8)), 0.0, 1.0)
		m.fx_drag_y = math.round(clamp(-t * 36.0, -24.0, 0.0) * 10.0) / 10.0
	}
	d.value += 1
}

@(private)
fx_graph_finish :: proc(e: ^Editor, d: Drag, cancel: bool) {
	m := &e.mix
	kind := m.fx_drag_kind
	idx := m.fx_drag_fx
	sub := m.fx_drag_sub
	vx, vy := m.fx_drag_x, m.fx_drag_y
	m.fx_drag_kind = .None
	if cancel || !d.moved || idx < 0 || idx >= len(e.current.project.effects) {return}
	fx := &e.current.project.effects[idx]

	switch kind {
	case .None:
	case .EQ_Node:
		fp, gp, _, _ := fx_eq_band_names(sub)
		if sub == 0 {
			edit(e, encode(struct {
					op, effect, name: string,
					value:            f64,
				}{"parameter.set", fx.id, fp, vx}))
		} else {
			c1 := encode(struct {
				op, effect, name: string,
				value:            f64,
			}{"parameter.set", fx.id, fp, vx})
			c2 := encode(struct {
				op, effect, name: string,
				value:            f64,
			}{"parameter.set", fx.id, gp, vy})
			edit(e, fmt.tprintf("%s,%s", c1, c2))
		}
	case .IR_Handle:
		if sub < 4 {
			names := [4]string{"ir_start", "fade_in_ms", "fade_out_ms", "ir_end"}
			edit(e, encode(struct {
					op, effect, name: string,
					value:            f64,
				}{"parameter.set", fx.id, names[sub], vx}))
		} else {
			pi := sub - 4
			xnames := [3]string{"env1_x", "env2_x", "env3_x"}
			ynames := [3]string{"env1_y", "env2_y", "env3_y"}
			c1 := encode(struct {
				op, effect, name: string,
				value:            f64,
			}{"parameter.set", fx.id, xnames[pi], vx})
			c2 := encode(struct {
				op, effect, name: string,
				value:            f64,
			}{"parameter.set", fx.id, ynames[pi], vy})
			edit(e, fmt.tprintf("%s,%s", c1, c2))
		}
	case .Comp_Thresh:
		edit(e, encode(struct {
				op, effect, name: string,
				value:            f64,
			}{"parameter.set", fx.id, "threshold_db", vy}))
	case .Lim_Ceiling:
		edit(e, encode(struct {
				op, effect, name: string,
				value:            f64,
			}{"parameter.set", fx.id, "ceiling_db", vy}))
	}
}
