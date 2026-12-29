package main

import "../../src/analysis"
import "core:fmt"
import "core:math"
import "core:sync"
import "core:time"
import s "vendor:sdl3"

@(private = "file")
SPECTRUM_FRESH :: u32(1) << 2
@(private = "file")
SPECTRUM_BANDS :: 128
@(private = "file")
SPECTRUM_FLOOR_DB :: f32(-72.0)
@(private = "file")
SPECTRUM_MIN_FFT_NS :: i64(5_500_000) // cap redraw bursts without skipping a 120 Hz refresh
SPECTRUM_HOP :: 256 // 5.33 ms at 48 kHz

// Preallocated lock-free SPSC triple buffer for real-time audio capture plus
// UI-only FFT workspace and smoothed display state. Zero value is valid:
//   audio owns slot 0 (write_slot = 0)
//   shared mailbox (0) encodes slot (0 + 1) % 3 = 1 with fresh = 0
//   UI initializes read_slot = 2 on first consume.
Spectrum_Tap :: struct {
	// Shared triple buffer: audio writes write_slot, UI reads read_slot,
	// atomic_exchange on shared swaps ownership without locks or allocation.
	buffers:                [3][analysis.SIZE][2]f32,
	shared:                 u32, // bits 0..1: (slot + 2) % 3, bit 2: FRESH, bits 3..31: seq

	// Audio-thread only after device_start.
	write_slot:             u32,
	write_pos:              int,
	write_seq:              u32,
	history:                [analysis.SIZE][2]f32,
	buffered, hop:          int,
	drain:                  int, // remaining frames needed to clear a non-silent window

	// UI-thread only.
	ui_inited:              bool,
	decaying, painted:      bool,
	crest_db, crest_hz:     f32,
	read_slot:              u32,
	has_fft_time:           bool,
	last_fft:               time.Tick,
	has_draw_time:          bool,
	last_draw:              time.Tick,
	scratch:                analysis.Scratch,
	spec:                   analysis.Spectrum,
	smooth:                 [SPECTRUM_BANDS]f32,
	hold:                   [SPECTRUM_BANDS]f32,
	hold_time:              [SPECTRUM_BANDS]f32,
	peak_hz:                f32,
	peak_db:                f32,
	reading_time:           time.Tick,
	reading_db, reading_hz: f32,
}

@(private = "file")
spectrum_publish :: proc "contextless" (tap: ^Spectrum_Tap) {
	// Copy a chronological window to the owned, never-visible write slot.
	// Publishing only once per callback bounds the cost even for large blocks.
	pos := tap.write_pos
	n := copy(tap.buffers[tap.write_slot][:], tap.history[pos:])
	copy(tap.buffers[tap.write_slot][n:], tap.history[:pos])
	tap.write_seq += 1
	desired := ((tap.write_slot + 2) % 3) | SPECTRUM_FRESH | (tap.write_seq << 3)
	prev := sync.atomic_exchange(&tap.shared, desired)
	tap.write_slot = ((prev & 3) + 1) % 3
}

// Single audio writer. Never waits for the display. The 2,048-sample window
// advances in 256-frame hops, retaining bass resolution at high display rates.
spectrum_push :: proc "contextless" (tap: ^Spectrum_Tap, out: [][2]f32) {
	if tap == nil || len(out) == 0 {return}
	if len(out) >= analysis.SIZE {
		copy(tap.history[:], out[len(out) - analysis.SIZE:])
		tap.write_pos, tap.buffered, tap.hop = 0, analysis.SIZE, 0
		spectrum_publish(tap)
		return
	}
	first := copy(tap.history[tap.write_pos:], out)
	copy(tap.history[:], out[first:])
	tap.write_pos = (tap.write_pos + len(out)) % analysis.SIZE
	tap.buffered = min(analysis.SIZE, tap.buffered + len(out))
	tap.hop += len(out)
	if tap.buffered == analysis.SIZE && tap.hop >= SPECTRUM_HOP {
		tap.hop %= SPECTRUM_HOP
		spectrum_publish(tap)
	}
}

// The master peak pass already knows whether any signal was produced.
// After a full window of digital silence, history is empty and another
// write, publish and UI transform would have identical output. A restart
// has the same zero prefix as continuously captured silence.
spectrum_capture :: proc "contextless" (tap: ^Spectrum_Tap, out: [][2]f32, signal: bool) {
	if tap == nil || len(out) == 0 {return}
	if signal {
		tap.drain = analysis.SIZE
		if tap.buffered == 0 {tap.buffered = analysis.SIZE}
	} else {
		if tap.drain == 0 {return}
		tap.drain = max(0, tap.drain - len(out))
	}
	before := tap.write_seq
	spectrum_push(tap, out)
	if tap.drain == 0 && before == tap.write_seq {spectrum_publish(tap)}
}

// Only visible plots can request another paint. A hidden tab may consume
// at most one outstanding request, even if its hold trace was still lit.
spectrum_animating :: proc(tap: ^Spectrum_Tap) -> bool {
	if tap == nil || !tap.painted {return false}
	tap.painted = false
	return tap.decaying
}

@(private)
spectrum_init_ui :: proc(tap: ^Spectrum_Tap) {
	if tap.ui_inited {return}
	tap.ui_inited = true
	tap.read_slot = 2
	for i in 0 ..< SPECTRUM_BANDS {
		tap.smooth[i] = SPECTRUM_FLOOR_DB
		tap.hold[i] = SPECTRUM_FLOOR_DB
	}
	tap.peak_db = SPECTRUM_FLOOR_DB
	tap.reading_db, tap.crest_db = SPECTRUM_FLOOR_DB, SPECTRUM_FLOOR_DB
}

@(private)
spectrum_consume :: proc(tap: ^Spectrum_Tap) -> bool {
	spectrum_init_ui(tap)
	if (sync.atomic_load(&tap.shared) & SPECTRUM_FRESH) == 0 {return false}
	desired := (tap.read_slot + 2) % 3
	prev := sync.atomic_exchange(&tap.shared, desired)
	tap.read_slot = ((prev & 3) + 1) % 3
	return true
}

@(private)
spectrum_step :: proc(tap: ^Spectrum_Tap, rate: int, now: time.Tick) -> bool {
	spectrum_init_ui(tap)
	ran_fft := false
	allow_fft := !tap.has_fft_time || i64(time.tick_diff(tap.last_fft, now)) >= SPECTRUM_MIN_FFT_NS
	raw: [SPECTRUM_BANDS]f32
	if allow_fft && spectrum_consume(tap) {
		eff_rate := rate if rate > 0 else RATE
		analysis.analyze(&tap.scratch, tap.buffers[tap.read_slot][:], eff_rate, &tap.spec)
		analysis.log_bins(&tap.spec, raw[:], analysis.MIN_FREQ, analysis.MAX_FREQ)
		tap.last_fft, tap.has_fft_time, ran_fft = now, true, true
	}
	// Decay once per elapsed second, independent of frame count. A repaint
	// between audio blocks must never create a false dip in a steady signal.
	stale := !tap.has_fft_time || time.tick_diff(tap.last_fft, now) > 32 * time.Millisecond
	if !ran_fft && (!stale || !tap.decaying) {return false}

	// Advance only when actually updating the envelope. Extra UI repaints
	// between transforms must not steal elapsed time from the next step.
	dt := f32(0)
	if tap.has_draw_time {
		dt = clamp(f32(time.duration_seconds(time.tick_diff(tap.last_draw, now))), 0, 5)
	}
	tap.last_draw, tap.has_draw_time = now, true
	fall := 36 * dt
	attack := 1 - f32(math.exp(-180 * f64(dt))) if dt > 0 else 1
	tap.decaying = false
	for i in 0 ..< SPECTRUM_BANDS {
		v := clamp(raw[i], SPECTRUM_FLOOR_DB, 0) if ran_fft else SPECTRUM_FLOOR_DB
		if v >= tap.smooth[i] {
			tap.smooth[i] += (v - tap.smooth[i]) * attack
		} else {tap.smooth[i] = max(v, tap.smooth[i] - fall)}
		if v >= tap.hold[i] {
			tap.hold[i], tap.hold_time[i] = v, 0.55
		} else {
			release := max(0, dt - tap.hold_time[i])
			tap.hold_time[i] = max(0, tap.hold_time[i] - dt)
			tap.hold[i] = max(v, tap.hold[i] - 24 * release)
		}
		tap.decaying = tap.decaying || max(tap.hold[i], tap.smooth[i]) > SPECTRUM_FLOOR_DB
	}
	if ran_fft && tap.spec.peak_bin > 0 && tap.spec.peak_db > SPECTRUM_FLOOR_DB {
		tap.peak_hz, tap.peak_db = tap.spec.peak_hz, tap.spec.peak_db
	} else {tap.peak_db = max(SPECTRUM_FLOOR_DB, tap.peak_db - fall)}

	// Keep the strongest frequency/level pair between readout updates so
	// short hits remain legible. Forget the old pair after a suspended view.
	if dt >= 0.32 {tap.crest_db = SPECTRUM_FLOOR_DB}
	if tap.peak_db >= tap.crest_db {tap.crest_hz, tap.crest_db = tap.peak_hz, tap.peak_db}
	if tap.reading_hz == 0 || time.tick_diff(tap.reading_time, now) >= 160 * time.Millisecond {
		tap.reading_hz, tap.reading_db, tap.reading_time = tap.crest_hz, tap.crest_db, now
		tap.crest_db = SPECTRUM_FLOOR_DB
	}
	tap.decaying = tap.decaying || max(tap.peak_db, tap.reading_db) > SPECTRUM_FLOOR_DB
	if !tap.decaying {tap.reading_hz, tap.peak_hz = 0, 0}
	return ran_fft
}

@(private = "file")
db_to_y :: proc(plot: Box, db: f32) -> int {
	t := clamp((db - SPECTRUM_FLOOR_DB) / (-SPECTRUM_FLOOR_DB), 0.0, 1.0)
	return plot.y + plot.h - 1 - int(math.round(t * f32(max(1, plot.h - 1))))
}

@(private = "file")
hz_to_x :: proc(plot: Box, hz: f32) -> int {
	t := analysis.log_norm(hz, analysis.MIN_FREQ, analysis.MAX_FREQ)
	return plot.x + int(math.round(t * f32(max(1, plot.w - 1))))
}

// Always reserve the full five digits, fixed units and decimal places.
spectrum_readout :: proc(c: ^Canvas, b: Box, hz, db: f32, title := true) {
	if title &&
	   b.w >= 190 {label(c, {b.x + 10, b.y, b.w - 138, b.h}, "Spectrum", c.theme.fg, .Bold)}
	right := b.x + b.w - 9
	active := hz >= analysis.MIN_FREQ && hz <= analysis.MAX_FREQ && db > SPECTRUM_FLOOR_DB + 1
	if b.w >= 134 {
		figures(
			c,
			{right - 123, b.y, 38, b.h},
			fmt.tprintf("%.0f", hz) if active else "--",
			c.theme.fg,
		)
		label(c, {right - 81, b.y, 18, b.h}, "Hz", c.theme.dim, .Small)
	}
	if b.w >=
	   70 {level_readout(c, {right - 58, b.y, 58, b.h}, f64(db) if active else -200, c.theme.fg)}
}

spectrum_draw :: proc(c: ^Canvas, tap: ^Spectrum_Tap, b: Box, rate: int, title := true) {
	if tap == nil || b.w < 32 || b.h < 32 {return}
	spectrum_step(tap, rate, time.tick_now())
	tap.painted = true
	if c == nil || c.renderer == nil {return}

	compact := b.w < 320 || b.h < 160
	header_h := 24 if compact else 28
	axis_h := 15 if compact else 18
	db_w := 24 if compact else 30
	pad := 6 if compact else 10
	if !title {header_h = 1}
	plot := Box {
		x = b.x + pad + db_w,
		y = b.y + header_h + 2,
		w = b.w - 2 * pad - db_w,
		h = b.h - header_h - axis_h - 4,
	}
	// Leave the plot interior to its opaque fill, especially in the
	// full-height analyzer used by the Mix workspace.
	has_plot := plot.w >= 16 && plot.h >= 16
	if has_plot {
		fill(c, {b.x, b.y, b.w, header_h + 2}, c.theme.strip)
		fill(c, {b.x, plot.y, pad + db_w, plot.h}, c.theme.strip)
		fill(c, {plot.x + plot.w, plot.y, pad, plot.h}, c.theme.strip)
		fill(c, {b.x, plot.y + plot.h, b.w, axis_h + 2}, c.theme.strip)
	} else {fill(c, b, c.theme.strip)}
	fill(c, {b.x, b.y, b.w, 1}, c.theme.focus)
	fill(c, {b.x, b.y + b.h - 1, b.w, 1}, c.theme.focus)
	fill(c, {b.x, b.y, 1, b.h}, c.theme.focus)
	fill(c, {b.x + b.w - 1, b.y, 1, b.h}, c.theme.focus)
	if title {spectrum_readout(c, {b.x, b.y + 1, b.w, header_h}, tap.reading_hz, tap.reading_db)}
	if !has_plot {return}

	fill(c, plot, c.theme.bg)
	fill(c, {plot.x, plot.y, plot.w, 1}, c.theme.focus)
	fill(c, {plot.x, plot.y + plot.h - 1, plot.w, 1}, c.theme.focus)
	fill(c, {plot.x, plot.y, 1, plot.h}, c.theme.focus)
	fill(c, {plot.x + plot.w - 1, plot.y, 1, plot.h}, c.theme.focus)

	// Horizontal dB gridlines and axis labels.
	db_marks_compact := [3]int{-12, -36, -60}
	db_marks_wide := [6]int{-6, -12, -24, -36, -48, -60}
	db_marks := db_marks_compact[:] if compact else db_marks_wide[:]
	for db in db_marks {
		y := db_to_y(plot, f32(db))
		fill(c, {plot.x + 1, y, plot.w - 2, 1}, c.theme.focus)
		label(c, {b.x + pad, y - 6, db_w - 3, 12}, fmt.tprintf("%d", db), c.theme.dim, .Small)
	}

	// Vertical log-frequency gridlines and labels (30 Hz..20 kHz).
	hz_marks_compact := [3]f32{100, 1000, 10000}
	hz_labels_compact := [3]string{"100", "1k", "10k"}
	hz_marks_wide := [7]f32{50, 100, 200, 500, 1000, 5000, 10000}
	hz_labels_wide := [7]string{"50", "100", "200", "500", "1k", "5k", "10k"}
	hz_marks := hz_marks_compact[:] if compact else hz_marks_wide[:]
	hz_labels := hz_labels_compact[:] if compact else hz_labels_wide[:]
	for hz, i in hz_marks {
		x := hz_to_x(plot, hz)
		fill(c, {x, plot.y + 1, 1, plot.h - 2}, c.theme.focus)
		lw := 26
		lx := clamp(x - lw / 2, plot.x, plot.x + plot.w - lw)
		label(
			c,
			{lx, plot.y + plot.h + 1, lw, axis_h - 1},
			hz_labels[i],
			c.theme.dim,
			.Small,
			true,
		)
	}

	if tap.decaying {trace_spectrum(c, tap, plot)}
}

// Draw all bands in one submission. Positions remain fractional to avoid
// snapping the live trace to whole logical rows on high-density displays.
@(private = "file")
trace_spectrum :: proc(c: ^Canvas, tap: ^Spectrum_Tap, b: Box) {
	STRIDE :: 6
	POINTS :: SPECTRUM_BANDS + 2
	vertices: [STRIDE * POINTS]s.Vertex
	indices: [(POINTS - 1) * 18]i32
	hold := tint(c.theme.soft, c.theme.accent, 30)
	area := tint(c.theme.bg, c.theme.accent, 17)
	bottom := f32(b.y + b.h - 1)
	dx := f32(b.w - 2) / f32(SPECTRUM_BANDS)
	dy := f32(b.h - 3) / (-SPECTRUM_FLOOR_DB)
	count := 0
	// Each log band spans an interval, so plot its midpoint. Extend only
	// the end bands to their outer edge to preserve the full area fill.
	for point_index in 0 ..< POINTS {
		i := clamp(point_index - 1, 0, SPECTRUM_BANDS - 1)
		base := STRIDE * point_index
		x := f32(b.x + 1) + dx * clamp(f32(point_index) - 0.5, 0, f32(SPECTRUM_BANDS))
		y := bottom - (tap.smooth[i] - SPECTRUM_FLOOR_DB) * dy
		vertices[base] = point(c, x, y, area)
		vertices[base + 1] = point(c, x, bottom, area)
		for curve in 0 ..< 2 {
			levels := tap.hold[:] if curve == 0 else tap.smooth[:]
			col: u32 = hold if curve == 0 else c.theme.accent
			prev, next := max(0, i - 1), min(SPECTRUM_BANDS - 1, i + 1)
			rise := (levels[prev] - levels[next]) * dy
			run := dx * f32(next - prev)
			scale := (f32(0.45) if curve == 0 else f32(0.8)) / math.sqrt(run * run + rise * rise)
			u, v := rise * scale, run * scale
			cy := bottom - (levels[i] - SPECTRUM_FLOOR_DB) * dy
			k := base + 2 + 2 * curve
			vertices[k] = point(c, x + u, cy - v, col)
			vertices[k + 1] = point(c, x - u, cy + v, col)
		}
		if point_index == 0 {continue}
		prior := max(0, point_index - 2)
		for layer in 0 ..< 3 {
			levels := tap.hold[:] if layer == 1 else tap.smooth[:]
			if max(levels[prior], levels[i]) <= SPECTRUM_FLOOR_DB + 0.25 {continue}
			j := i32(base + 2 * layer)
			k := j - STRIDE
			q := [6]i32{k, k + 1, j, j, k + 1, j + 1}
			count += copy(indices[count:], q[:])
		}
	}
	if count !=
	   0 {s.RenderGeometry(c.renderer, nil, raw_data(vertices[:]), i32(len(vertices)), raw_data(indices[:]), i32(count))}
}
