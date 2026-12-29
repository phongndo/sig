// Stereo-linked lookahead brickwall limiter with amortized O(1) deque peak
// hold, C1 double-boxcar lookahead attack smoothing, exponential release, and
// optional 4x polyphase intersample peak detection. All state is preallocated
// inline; every entry point is contextless and allocation-free.
package dsp

import "core:math"

LIM_MIN_RATE :: 8000
LIM_MAX_RATE :: 192000
LIM_MAX_RING :: 1024
LIM_RING_MASK :: LIM_MAX_RING - 1
LIM_TP_TAPS :: 48
LIM_TP_HIST :: 64
LIM_TP_HIST_MASK :: LIM_TP_HIST - 1
LIM_TP_DELAY :: LIM_TP_TAPS / 2
LIM_MAX_DELAY :: LIM_MAX_RING + LIM_TP_DELAY
#assert(LIM_MAX_RATE * 5 / 1000 + LIM_TP_DELAY + 2 < LIM_MAX_RING)
#assert(LIM_TP_HIST >= LIM_TP_TAPS)

@(private = "file")
Lim_Phases :: #simd[4]f32
@(private = "file")
LIM_GUARD :: f32(1.0 - 1e-6) // protect against rounding overshoot
@(private = "file")
LIM_TP_GUARD :: f32(0.985) // 0.13 dB reserve for interpolation and gain modulation

@(private = "file")
LIM_BOX_SCALE :: f64(1 << 31)
@(private = "file")
LIM_BOX_UNIT :: u32(1 << 31)

Limiter_Config :: struct {
	ceiling_db:   f32, // target output ceiling in dBFS, clamped to [-24, 0]
	drive_db:     f32, // input gain in dB, clamped to [-24, +36]
	release_ms:   f32, // exponential release time constant in ms, clamped to [5, 2000] (<=0 -> 80)
	lookahead_ms: f32, // lookahead window in ms, clamped to [1, 5] (<=0 -> 4.0)
	true_peak:    bool, // false: sample-peak (default); true: 4x polyphase intersample detector
}

Limiter_Meter :: struct {
	gain_reduction_db: f32, // peak attenuation in processed block (<= 0 dB)
	min_gain:          f32, // minimum linear gain applied in processed block in (0, 1]
	input_peak:        f32, // peak post-drive detected level in processed block (linear)
	output_peak:       f32, // peak output sample magnitude in processed block (linear)
}

@(private = "file")
Lim_Deque_Item :: struct {
	pos: u64,
	val: f32,
}

Limiter :: struct {
	rate:         int,
	latency:      int, // fixed total latency in frames (lookahead + optional 4x FIR delay)
	hold_len:     int, // sliding peak window, including true-peak padding
	s1_len:       int, // first boxcar smoother length
	s2_len:       int, // second boxcar smoother length
	true_peak:    bool,
	ready:        bool,

	// Parameters and smoothers (linear domain).
	drive_target: f32,
	drive_cur:    f32,
	ceil_target:  f32,
	ceil_cur:     f32,
	param_coeff:  f32,
	rel_coeff:    f64,

	// Audio delay line (length = latency).
	delay:        [LIM_MAX_DELAY][2]f32,
	delay_pos:    int,

	// Optional 4x polyphase intersample detector (48 taps x 3 fractional phases).
	tp_coeffs:    [LIM_TP_TAPS]Lim_Phases,
	tp_hist:      [LIM_TP_HIST][2]f32,
	tp_pos:       int,

	// Monotonic deque of detected peaks, independent of ceiling automation.
	deque:        [LIM_MAX_RING]Lim_Deque_Item,
	dq_head:      int,
	dq_tail:      int,
	sample_pos:   u64,
	cap_frames:   int,
	cap_gain:     f32,

	// Exponential release + zero-drift fixed-point double boxcar smoother.
	rel_gain:     f64, // f32 stalls at 0.98846 on a 2 s release at 192 kHz
	box1:         [LIM_MAX_RING]u32,
	box2:         [LIM_MAX_RING]u32,
	box1_pos:     int,
	box2_pos:     int,
	sum1:         u64,
	sum2:         u64,
	inv_s1_scale: f64,
	inv_s2_scale: f64,

	// Instantaneous gain and last block meter.
	current_gain: f32,
	last_meter:   Limiter_Meter,
}

limiter_default_config :: proc "contextless" () -> Limiter_Config {
	return Limiter_Config {
		ceiling_db = -0.1,
		drive_db = 0.0,
		release_ms = 80.0,
		lookahead_ms = 4.0,
		true_peak = false,
	}
}

@(private = "file")
lim_is_finite :: proc "contextless" (x: f32) -> bool {
	return (transmute(u32)x & 0x7f80_0000) != 0x7f80_0000
}

@(private = "file")
lim_sanitize :: proc "contextless" (x: f32) -> f32 {
	if !lim_is_finite(x) || abs(x) < 1e-24 {return 0}
	return x
}

@(private = "file")
lim_db_to_linear :: proc "contextless" (db: f32) -> f32 {
	return f32(math.pow(10.0, f64(db) / 20.0))
}

@(private = "file")
lim_build_tp_coeffs :: proc "contextless" (coeffs: ^[LIM_TP_TAPS]Lim_Phases) {
	// Unit-DC Blackman-windowed sinc, fractional phases evaluated together.
	for p in 0 ..< 3 {
		delta := 0.25 * f64(p + 1)
		sum: f64 = 0
		tmp: [LIM_TP_TAPS]f64
		for k in 0 ..< LIM_TP_TAPS {
			x := f64(k) - f64(LIM_TP_DELAY) + delta
			sinc := math.sin(math.PI * x) / (math.PI * x)
			u := (x + f64(LIM_TP_DELAY)) / f64(LIM_TP_TAPS)
			w := 0.42 - 0.5 * math.cos(2.0 * math.PI * u) + 0.08 * math.cos(4.0 * math.PI * u)
			tmp[k] = sinc * w
			sum += tmp[k]
		}
		inv := 1.0 / sum
		for k in 0 ..< LIM_TP_TAPS {
			v := transmute([4]f32)coeffs[k]
			v[p] = f32(tmp[k] * inv)
			coeffs[k] = transmute(Lim_Phases)v
		}
	}
}

@(private = "file")
lim_apply_params :: proc "contextless" (lim: ^Limiter, cfg: Limiter_Config, snap: bool) {
	ceil_db := cfg.ceiling_db
	if !lim_is_finite(ceil_db) {ceil_db = -0.1}
	ceil_db = clamp(ceil_db, -24.0, 0.0)

	drive_db := cfg.drive_db
	if !lim_is_finite(drive_db) {drive_db = 0.0}
	drive_db = clamp(drive_db, -24.0, 36.0)

	rel_ms := cfg.release_ms
	if !lim_is_finite(rel_ms) || rel_ms <= 0 {rel_ms = 80.0}
	rel_ms = clamp(rel_ms, 5.0, 2000.0)

	lim.ceil_target = lim_db_to_linear(ceil_db)
	lim.drive_target = lim_db_to_linear(drive_db)
	lim.rel_coeff = math.exp(-1.0 / (f64(lim.rate) * f64(rel_ms) / 1000.0))
	if snap {
		lim.ceil_cur = lim.ceil_target
		lim.drive_cur = lim.drive_target
	}
}

limiter_init :: proc "contextless" (lim: ^Limiter, rate: int, cfg: Limiter_Config) -> bool {
	if lim == nil || rate < LIM_MIN_RATE || rate > LIM_MAX_RATE {return false}
	lim^ = {}
	lim.rate = rate
	lim.true_peak = cfg.true_peak

	la_ms := cfg.lookahead_ms
	if !lim_is_finite(la_ms) || la_ms <= 0 {la_ms = 4.0}
	la_ms = clamp(la_ms, 1.0, 5.0)

	la_frames := clamp(int(math.round(f64(rate) * f64(la_ms) / 1000.0)), 4, LIM_MAX_RING - 2)
	// In TP mode keep gain down across the neighbouring samples that
	// contribute to a reconstructed peak, including rapid release settings.
	pad := min(la_frames / 2, LIM_TP_DELAY) if cfg.true_peak else 0
	lim.hold_len = la_frames + 1 + pad
	attack := la_frames - pad
	lim.s1_len = attack / 2 + 1
	lim.s2_len = attack - lim.s1_len + 2
	lim.latency = la_frames + (LIM_TP_DELAY if cfg.true_peak else 0)
	lim.inv_s1_scale = 1.0 / (f64(lim.s1_len) * LIM_BOX_SCALE)
	lim.inv_s2_scale = 1.0 / (f64(lim.s2_len) * LIM_BOX_SCALE)
	// Smooth parameter changes over ~2 ms.
	lim.param_coeff = f32(math.exp(-1.0 / (f64(rate) * 0.002)))

	if cfg.true_peak {
		lim_build_tp_coeffs(&lim.tp_coeffs)
	}
	lim_apply_params(lim, cfg, true)
	lim.ready = true
	limiter_reset(lim)
	return true
}

limiter_latency :: proc "contextless" (lim: ^Limiter) -> int {
	if lim == nil || !lim.ready {return 0}
	return lim.latency
}

// Safely update ceiling, drive, and release without changing latency or
// resetting delay/envelope state.
limiter_update :: proc "contextless" (lim: ^Limiter, cfg: Limiter_Config) {
	if lim == nil || !lim.ready {return}
	old := lim.ceil_target
	lim_apply_params(lim, cfg, false)
	if lim.ceil_target >= old || lim.dq_head == lim.dq_tail {return}

	// Older delayed samples were detected under the previous ceiling.
	// Bound both channels with one gain until the attack filter has filled
	// with new targets. The release then continues from the capped value.
	queued := lim.deque[lim.dq_head].val
	ceiling := lim.ceil_target * (LIM_TP_GUARD if lim.true_peak else LIM_GUARD)
	if queued > ceiling {
		cap := ceiling / queued
		lim.cap_gain = min(lim.cap_gain, cap) if lim.cap_frames > 0 else cap
		lim.cap_frames = lim.hold_len
	}
}

limiter_reset :: proc "contextless" (lim: ^Limiter) {
	if lim == nil || !lim.ready {return}
	for i in 0 ..< lim.latency {
		lim.delay[i] = {}
	}
	lim.delay_pos = 0
	lim.tp_hist = {}
	lim.tp_pos = 0
	lim.dq_head = 0
	lim.dq_tail = 0
	lim.sample_pos = 0
	lim.cap_frames = 0
	lim.cap_gain = 1
	lim.rel_gain = 1.0
	for i in 0 ..< lim.s1_len {
		lim.box1[i] = LIM_BOX_UNIT
	}
	for i in 0 ..< lim.s2_len {
		lim.box2[i] = LIM_BOX_UNIT
	}
	lim.box1_pos = 0
	lim.box2_pos = 0
	lim.sum1 = u64(lim.s1_len) * u64(LIM_BOX_UNIT)
	lim.sum2 = u64(lim.s2_len) * u64(LIM_BOX_UNIT)
	lim.drive_cur = lim.drive_target
	lim.ceil_cur = lim.ceil_target
	lim.current_gain = 1.0
	lim.last_meter = Limiter_Meter {
		min_gain = 1.0,
	}
}

@(private = "file")
lim_detect_tp :: proc "contextless" (lim: ^Limiter, sample: [2]f32) -> f32 {
	lim.tp_hist[lim.tp_pos] = sample
	// Phase zero is the delayed sample, so detection never misses a
	// sample peak. Interleave the two independent accumulators.
	d0 := lim.tp_hist[(lim.tp_pos - LIM_TP_DELAY) & LIM_TP_HIST_MASK]
	peak := max(abs(d0.x), abs(d0.y))
	l, r: Lim_Phases
	for k in 0 ..< LIM_TP_TAPS {
		h := lim.tp_hist[(lim.tp_pos - k) & LIM_TP_HIST_MASK]
		w := lim.tp_coeffs[k]
		l += w * h.x
		r += w * h.y
	}
	left, right := transmute([4]f32)l, transmute([4]f32)r
	for p in 0 ..< 3 {peak = max(peak, abs(left[p]), abs(right[p]))}
	lim.tp_pos = (lim.tp_pos + 1) & LIM_TP_HIST_MASK
	return peak
}

limiter_process :: proc "contextless" (lim: ^Limiter, buf: [][2]f32) -> Limiter_Meter {
	meter := Limiter_Meter {
		min_gain = 1.0,
	}
	if lim == nil || !lim.ready || len(buf) == 0 {
		return meter
	}

	hold_u64 := u64(lim.hold_len)
	s1_len := lim.s1_len
	s2_len := lim.s2_len
	lat := lim.latency
	p_coeff := lim.param_coeff
	rel_coeff := lim.rel_coeff
	drive_tgt := lim.drive_target
	ceil_tgt := lim.ceil_target
	tp := lim.true_peak

	guard := LIM_TP_GUARD if tp else LIM_GUARD

	for &frame in buf {
		// Smooth drive and ceiling changes without clicks.
		if lim.drive_cur != drive_tgt {
			lim.drive_cur = drive_tgt + p_coeff * (lim.drive_cur - drive_tgt)
			if abs(drive_tgt - lim.drive_cur) < 1e-7 {lim.drive_cur = drive_tgt}
		}
		if lim.ceil_cur != ceil_tgt {
			lim.ceil_cur = ceil_tgt + p_coeff * (lim.ceil_cur - ceil_tgt)
			if abs(ceil_tgt - lim.ceil_cur) < 1e-7 {lim.ceil_cur = ceil_tgt}
		}

		// Sanitize NaN/Inf/denormals and apply smoothed input drive.
		in_s := [2]f32 {
			lim_sanitize(frame.x) * lim.drive_cur,
			lim_sanitize(frame.y) * lim.drive_cur,
		}
		in_s.x = lim_sanitize(in_s.x)
		in_s.y = lim_sanitize(in_s.y)

		// Read delayed audio and push current driven sample into delay ring.
		delayed := lim.delay[lim.delay_pos]
		lim.delay[lim.delay_pos] = in_s
		lim.delay_pos += 1
		if lim.delay_pos >= lat {lim.delay_pos = 0}

		// Stereo-linked peak detection (sample peak or 4x polyphase intersample).
		peak := lim_detect_tp(lim, in_s) if tp else max(abs(in_s.x), abs(in_s.y))
		meter.input_peak = max(meter.input_peak, peak)

		// Stage 1: sliding maximum. Each entry is inserted and removed
		// at most once, with a hard bound of hold_len comparisons.
		pos := lim.sample_pos
		lim.sample_pos = pos + 1
		for lim.dq_head != lim.dq_tail {
			back := (lim.dq_tail - 1) & LIM_RING_MASK
			if lim.deque[back].val <= peak {
				lim.dq_tail = back
			} else {
				break
			}
		}
		lim.deque[lim.dq_tail] = {
			pos = pos,
			val = peak,
		}
		lim.dq_tail = (lim.dq_tail + 1) & LIM_RING_MASK
		for lim.dq_head != lim.dq_tail {
			if pos - lim.deque[lim.dq_head].pos >= hold_u64 {
				lim.dq_head = (lim.dq_head + 1) & LIM_RING_MASK
			} else {
				break
			}
		}
		held_peak := lim.deque[lim.dq_head].val
		ceiling := min(lim.ceil_cur, ceil_tgt) * guard
		g_min := f64(ceiling / held_peak) if held_peak > ceiling else f64(1)
		if lim.cap_frames > 0 {g_min = min(g_min, f64(lim.cap_gain))}

		// Stage 2: Instant attack capture + exponential release (rel_gain <= g_min always).
		if g_min < lim.rel_gain {
			lim.rel_gain = g_min
		} else {
			lim.rel_gain = g_min + rel_coeff * (lim.rel_gain - g_min)
			if g_min - lim.rel_gain < 1e-7 {lim.rel_gain = g_min}
		}

		// Stage 3: Zero-drift double-boxcar C1 lookahead smoother (exact O(1)).
		q1 := u32(clamp(lim.rel_gain * LIM_BOX_SCALE, 0.0, LIM_BOX_SCALE))
		lim.sum1 = lim.sum1 + u64(q1) - u64(lim.box1[lim.box1_pos])
		lim.box1[lim.box1_pos] = q1
		lim.box1_pos += 1
		if lim.box1_pos >= s1_len {lim.box1_pos = 0}
		avg1 := f64(lim.sum1) * lim.inv_s1_scale

		q2 := u32(clamp(avg1 * LIM_BOX_SCALE, 0.0, LIM_BOX_SCALE))
		lim.sum2 = lim.sum2 + u64(q2) - u64(lim.box2[lim.box2_pos])
		lim.box2[lim.box2_pos] = q2
		lim.box2_pos += 1
		if lim.box2_pos >= s2_len {lim.box2_pos = 0}
		gain := f32(f64(lim.sum2) * lim.inv_s2_scale)
		if lim.cap_frames > 0 {
			gain = min(gain, lim.cap_gain)
			lim.cap_frames -= 1
		}

		// Apply identical scalar gain to both channels (preserves stereo image).
		out_l := lim_sanitize(delayed.x * gain)
		out_r := lim_sanitize(delayed.y * gain)
		frame = {out_l, out_r}

		meter.min_gain = min(meter.min_gain, gain)
		meter.output_peak = max(meter.output_peak, abs(out_l), abs(out_r))
		lim.current_gain = gain
	}

	if meter.min_gain < 1.0 {
		meter.gain_reduction_db = f32(20.0 * math.log10(max(f64(meter.min_gain), 1e-12)))
	}
	lim.last_meter = meter
	return meter
}
