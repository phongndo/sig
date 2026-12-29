package main

import "core:fmt"
import "core:math"
import "core:sync"
import "core:time"

// Align from the rightmost digit so the units, decimal point, least
// significant digit and beat separators stay at fixed window coordinates.
// Reuse the glyph cache for individual digits, even on fast transport clocks.
figures :: proc(c: ^Canvas, b: Box, value: string, col: u32, font: Font = .Small) {
	digit := 7
	#partial switch font {
	case .Title:
		digit = 9
	case .Digits:
		digit = 12
	case .Bold, .Body:
		digit = 8
	}
	right := b.x + b.w
	for i := len(value) - 1; i >= 0; i -= 1 {
		w := digit
		switch value[i] {
		case '.', ':':
			w = (digit + 1) / 2
		case ' ':
			w = 3
		}
		if right - w < b.x {break}
		// Give glyph ink (e.g. a colon's side bearings) room to overhang
		// its advance. Label layout is independent of adjacent characters.
		if value[i] !=
		   ' ' {label(c, {right - w - 2, b.y, w + 4, b.h}, value[i:i + 1], col, font, true)}
		right -= w
	}
}

level_readout :: proc(c: ^Canvas, b: Box, db: f64, ink: u32, font := Font.Small) {
	center := b.x + b.w / 2
	end := center + 9
	txt := "--.-"
	if db >= -120 {txt = fmt.tprintf("%.1f", db) if db <= 0 else fmt.tprintf("%+.1f", db)}
	figures(c, {max(b.x, end - 44), b.y, min(end - b.x, 44), b.h}, txt, ink, font)
	label(c, {end + 4, b.y, 18, b.h}, "dB", c.theme.dim, .Small)
}

Levels_UI :: struct {
	last, window:    time.Tick,
	started:         bool,
	channels_active: bool,
	crest, value:    f32,
}

// 36 dB/s release, independent of the display rate. Hold the strongest
// measurement for each 160 ms readout window. A clip is visible immediately.
update_levels :: proc(e: ^Editor, now: time.Tick) {
	h := &e.level_ui
	initial := !h.started
	if initial {h.started = true; h.last, h.window = now, now}
	dt := clamp(time.duration_seconds(time.tick_diff(h.last, now)), 0.0, 4.0)
	// A suspended renderer must not replay a crest from an earlier window.
	if dt >= 0.32 {h.crest = 0}
	h.channels_active = false
	h.last = now
	fall := f32(math.pow(10.0, -1.8 * dt))
	for &channel, j in e.channels[:len(e.current.project.tracks)] {
		for &v, i in channel {
			v = max(v * fall, f32(sync.atomic_exchange(&e.rt.track_peaks[j][i], 0)) / 65536)
			if v < 0.00001 {v = 0}
			if v > 0.001 {h.channels_active = true}
		}
	}
	for &v, i in e.meters {
		v = max(v * fall, f32(sync.atomic_exchange(&e.rt.peak[i], 0)) / 65536)
		if v < 0.0001 {v = 0}
	}
	peak := max(e.meters.x, e.meters.y)
	h.crest = max(h.crest, peak)
	if initial ||
	   h.value <= 0.0001 && peak > 0.001 ||
	   h.crest >= 1 && h.value < 1 ||
	   time.tick_diff(h.window, now) >= 160 * time.Millisecond {
		h.value, h.window, h.crest = h.crest, now, 0
	}
}

master_db :: proc(e: ^Editor) -> f64 {
	if e.level_ui.value < 0.0001 {return -200}
	return 20 * math.log10(f64(e.level_ui.value))
}
