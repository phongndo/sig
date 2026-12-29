// Stereo-linked feedforward dynamics compressor.
// All processing procedures are contextless and real-time safe: no heap
// allocation, locks, logging or I/O. Every state update runs per sample so
// output is strictly invariant to audio block size.
package dsp

import "core:math"

COMPRESSOR_MIN_RATE :: 8000
COMPRESSOR_MAX_RATE :: 192000

COMPRESSOR_MIN_THRESHOLD_DB :: -60.0
COMPRESSOR_MAX_THRESHOLD_DB :: 0.0
COMPRESSOR_MIN_RATIO :: 1.0
COMPRESSOR_MAX_RATIO :: 100.0
COMPRESSOR_MIN_KNEE_DB :: 0.0
COMPRESSOR_MAX_KNEE_DB :: 24.0
COMPRESSOR_MIN_ATTACK_MS :: 0.05
COMPRESSOR_MAX_ATTACK_MS :: 250.0
COMPRESSOR_MIN_RELEASE_MS :: 5.0
COMPRESSOR_MAX_RELEASE_MS :: 2500.0
COMPRESSOR_MIN_MAKEUP_DB :: -24.0
COMPRESSOR_MAX_MAKEUP_DB :: 24.0
COMPRESSOR_MIN_MIX :: 0.0
COMPRESSOR_MAX_MIX :: 1.0
COMPRESSOR_MIN_HP_HZ :: 20.0
COMPRESSOR_MAX_HP_HZ :: 500.0

@(private = "file")
COMPRESSOR_DB_TO_LN :: math.LN10 / 20.0
@(private = "file")
COMPRESSOR_LN_TO_DB :: 20.0 / math.LN10
@(private = "file")
COMPRESSOR_FLOOR_LIN :: 1e-9 // -180 dBFS
@(private = "file")
COMPRESSOR_GR_EPS :: 1e-7 // dB snap-to-zero threshold
@(private = "file")
COMPRESSOR_SMOOTH_EPS :: 1e-6
@(private = "file")
COMPRESSOR_SMOOTH_SEC :: 0.003 // 3 ms click-free control smoothing (~9 ms 95% settle)
@(private = "file")
COMPRESSOR_DENORM_EPS :: 1e-24
@(private = "file")
COMPRESSOR_BUTTERWORTH_K :: math.SQRT_TWO

// Explicit musical controls. Out-of-range or non-finite values are clamped or
// replaced with safe defaults by compressor_sanitize_params.
Compressor_Params :: struct {
	threshold_db: f64, // [-60, 0] dBFS
	ratio:        f64, // [1, 100] (N:1)
	knee_db:      f64, // [0, 24] dB soft-knee width (0 = hard knee)
	attack_ms:    f64, // [0.05, 250] ms (1 - 1/e time constant)
	release_ms:   f64, // [5, 2500] ms (1 - 1/e time constant)
	makeup_db:    f64, // [-24, 24] dB post-compression wet gain
	mix:          f64, // [0, 1] parallel wet/dry mix
	detector_hp:  f64, // Hz; 0 = off, else [20, min(500, 0.4*rate)]
	bypass:       bool, // click-free dry bypass
}

// Gain reduction readouts in dB (<= 0.0; 0.0 means no attenuation).
Compressor_Meter :: struct {
	gain_reduction_db: f32, // end-of-block gain reduction
	peak_reduction_db: f32, // deepest gain reduction in the processed block
}

// Self-contained compressor instance. Owns no heap memory.
Compressor :: struct {
	rate:                  int,
	params:                Compressor_Params,
	meter:                 Compressor_Meter,
	initialized:           bool,

	// Per-sample smoothed parameters (f64 for drift-free accuracy).
	smoothing:             bool,
	smooth_coeff:          f64,
	cur_threshold_db:      f64,
	cur_inv_slope:         f64,
	cur_knee_db:           f64,
	cur_below_knee_lin:    f64,
	target_below_knee_lin: f64,
	cur_makeup_lin:        f64,
	cur_wet:               f64,
	cur_bypass_wet:        f64,
	target_threshold_db:   f64,
	target_inv_slope:      f64,
	target_knee_db:        f64,
	target_makeup_lin:     f64,
	target_wet:            f64,
	target_bypass_wet:     f64,

	// Log-domain branching ballistics state.
	attack_coeff:          f64,
	release_coeff:         f64,
	gr_db:                 f64, // <= 0.0

	// Stereo 2nd-order Butterworth TPT SVF for optional detector high-pass.
	hp_enabled:            bool,
	cur_hp_mix:            f64,
	target_hp_mix:         f64,
	cur_hp_g:              f64,
	target_hp_g:           f64,
	hp_a1:                 f64,
	hp_a2:                 f64,
	hp_a3:                 f64,
	hp_ic1:                [2]f64,
	hp_ic2:                [2]f64,
}

compressor_default_params :: proc "contextless" () -> Compressor_Params {
	return Compressor_Params {
		threshold_db = -18.0,
		ratio = 4.0,
		knee_db = 6.0,
		attack_ms = 10.0,
		release_ms = 100.0,
		makeup_db = 0.0,
		mix = 1.0,
		detector_hp = 0.0,
		bypass = false,
	}
}

@(private = "file")
compressor_finite_f64 :: proc "contextless" (v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

@(private = "file")
compressor_finite_f32 :: proc "contextless" (v: f32) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

@(private = "file")
compressor_sanitize_f32 :: #force_inline proc "contextless" (v: f32) -> f32 {
	if !compressor_finite_f32(v) || abs(v) < f32(1e-30) {return 0.0}
	return v
}

@(private = "file")
compressor_clamp_finite :: proc "contextless" (v, lo, hi, fallback: f64) -> f64 {
	if !compressor_finite_f64(v) {return fallback}
	return clamp(v, lo, hi)
}

@(private = "file")
compressor_time_coeff :: proc "contextless" (ms: f64, rate: int) -> f64 {
	tau_samples := (ms * 0.001) * f64(rate)
	if tau_samples <= 0.0 {return 0.0}
	return math.exp(-1.0 / tau_samples)
}

@(private = "file")
compressor_db_to_lin :: proc "contextless" (db: f64) -> f64 {
	return math.exp(db * COMPRESSOR_DB_TO_LN)
}

@(private = "file")
compressor_update_hp_coeffs :: proc "contextless" (c: ^Compressor) {
	g := c.cur_hp_g
	c.hp_a1 = 1.0 / (1.0 + g * (g + COMPRESSOR_BUTTERWORTH_K))
	c.hp_a2 = g * c.hp_a1
	c.hp_a3 = g * c.hp_a2
}

compressor_sanitize_params :: proc "contextless" (
	p: Compressor_Params,
	rate: int,
) -> Compressor_Params {
	def := compressor_default_params()
	r := clamp(rate, COMPRESSOR_MIN_RATE, COMPRESSOR_MAX_RATE)
	out := Compressor_Params {
		threshold_db = compressor_clamp_finite(
			p.threshold_db,
			COMPRESSOR_MIN_THRESHOLD_DB,
			COMPRESSOR_MAX_THRESHOLD_DB,
			def.threshold_db,
		),
		ratio        = compressor_clamp_finite(
			p.ratio,
			COMPRESSOR_MIN_RATIO,
			COMPRESSOR_MAX_RATIO,
			def.ratio,
		),
		knee_db      = compressor_clamp_finite(
			p.knee_db,
			COMPRESSOR_MIN_KNEE_DB,
			COMPRESSOR_MAX_KNEE_DB,
			def.knee_db,
		),
		attack_ms    = compressor_clamp_finite(
			p.attack_ms,
			COMPRESSOR_MIN_ATTACK_MS,
			COMPRESSOR_MAX_ATTACK_MS,
			def.attack_ms,
		),
		release_ms   = compressor_clamp_finite(
			p.release_ms,
			COMPRESSOR_MIN_RELEASE_MS,
			COMPRESSOR_MAX_RELEASE_MS,
			def.release_ms,
		),
		makeup_db    = compressor_clamp_finite(
			p.makeup_db,
			COMPRESSOR_MIN_MAKEUP_DB,
			COMPRESSOR_MAX_MAKEUP_DB,
			def.makeup_db,
		),
		mix          = compressor_clamp_finite(
			p.mix,
			COMPRESSOR_MIN_MIX,
			COMPRESSOR_MAX_MIX,
			def.mix,
		),
		bypass       = p.bypass,
	}
	if !compressor_finite_f64(p.detector_hp) || p.detector_hp <= 0.0 {
		out.detector_hp = 0.0
	} else {
		max_hp := min(COMPRESSOR_MAX_HP_HZ, 0.4 * f64(r))
		out.detector_hp = clamp(p.detector_hp, COMPRESSOR_MIN_HP_HZ, max_hp)
	}
	return out
}

// Initialize a compressor for a valid sample rate in [8000, 192000] Hz.
// Snaps all internal smoothers directly to the sanitized initial parameters.
compressor_init :: proc "contextless" (
	c: ^Compressor,
	rate: int,
	params: Compressor_Params = {
		threshold_db = -18.0,
		ratio = 4.0,
		knee_db = 6.0,
		attack_ms = 10.0,
		release_ms = 100.0,
		makeup_db = 0.0,
		mix = 1.0,
		detector_hp = 0.0,
		bypass = false,
	},
) -> bool {
	if c == nil || rate < COMPRESSOR_MIN_RATE || rate > COMPRESSOR_MAX_RATE {
		return false
	}
	c^ = {}
	c.rate = rate
	c.smooth_coeff = math.exp(-1.0 / (COMPRESSOR_SMOOTH_SEC * f64(rate)))
	c.initialized = true
	compressor_update(c, params)
	compressor_reset(c)
	return true
}

// Update target parameters for smooth click-free transitions during processing.
compressor_update :: proc "contextless" (c: ^Compressor, params: Compressor_Params) {
	if c == nil || !c.initialized {return}
	clean := compressor_sanitize_params(params, c.rate)
	c.params = clean

	c.target_threshold_db = clean.threshold_db
	c.target_inv_slope = 1.0 - (1.0 / clean.ratio)
	c.target_knee_db = clean.knee_db
	c.target_below_knee_lin = compressor_db_to_lin(clean.threshold_db - 0.5 * clean.knee_db)
	if c.cur_threshold_db == c.target_threshold_db && c.cur_knee_db == c.target_knee_db {
		c.cur_below_knee_lin = c.target_below_knee_lin
	} else {
		// Conservative lower bound while threshold/knee ramp avoids per-sample math.exp.
		c.cur_below_knee_lin = min(c.cur_below_knee_lin, c.target_below_knee_lin) * (1.0 - 1e-6)
	}
	c.target_makeup_lin = compressor_db_to_lin(clean.makeup_db)
	c.target_wet = clean.mix
	c.target_bypass_wet = 0.0 if clean.bypass else 1.0

	c.attack_coeff = compressor_time_coeff(clean.attack_ms, c.rate)
	c.release_coeff = compressor_time_coeff(clean.release_ms, c.rate)

	if clean.detector_hp > 0.0 {
		c.target_hp_mix = 1.0
		c.target_hp_g = math.tan(math.PI * clean.detector_hp / f64(c.rate))
		if !c.hp_enabled {
			c.hp_enabled = true
			c.cur_hp_g = c.target_hp_g
			c.hp_ic1 = {}
			c.hp_ic2 = {}
			compressor_update_hp_coeffs(c)
		}
	} else {
		c.target_hp_mix = 0.0
		if c.hp_enabled {
			// Hold current cutoff while crossfading detector HPF smoothly to dry.
			c.target_hp_g = c.cur_hp_g
		} else {
			c.cur_hp_g = 0.0
			c.target_hp_g = 0.0
		}
	}

	c.smoothing =
		c.cur_threshold_db != c.target_threshold_db ||
		c.cur_inv_slope != c.target_inv_slope ||
		c.cur_knee_db != c.target_knee_db ||
		c.cur_makeup_lin != c.target_makeup_lin ||
		c.cur_wet != c.target_wet ||
		c.cur_bypass_wet != c.target_bypass_wet ||
		c.cur_hp_mix != c.target_hp_mix ||
		(c.hp_enabled && c.cur_hp_g != c.target_hp_g)
}

// Clear detector/filter state and snap smoothers to current target parameters.
compressor_reset :: proc "contextless" (c: ^Compressor) {
	if c == nil || !c.initialized {return}
	c.cur_threshold_db = c.target_threshold_db
	c.cur_inv_slope = c.target_inv_slope
	c.cur_knee_db = c.target_knee_db
	c.cur_below_knee_lin = c.target_below_knee_lin
	c.cur_makeup_lin = c.target_makeup_lin
	c.cur_wet = c.target_wet
	c.cur_bypass_wet = c.target_bypass_wet
	c.cur_hp_mix = c.target_hp_mix
	if c.target_hp_mix > 0.0 {
		c.hp_enabled = true
		c.cur_hp_g = c.target_hp_g
		compressor_update_hp_coeffs(c)
	} else {
		c.hp_enabled = false
		c.cur_hp_g = 0.0
		c.target_hp_g = 0.0
	}
	c.smoothing = false
	c.gr_db = 0.0
	c.hp_ic1 = {}
	c.hp_ic2 = {}
	c.meter = {}
}

@(private = "file")
compressor_step_smoothers :: proc "contextless" (c: ^Compressor) {
	a := c.smooth_coeff
	b := 1.0 - a
	active := false

	step_one :: #force_inline proc "contextless" (
		cur: ^f64,
		target, a, b: f64,
		active: ^bool,
	) -> bool {
		if cur^ == target {return false}
		if abs(cur^ - target) <= COMPRESSOR_SMOOTH_EPS {
			cur^ = target
			return true
		}
		v := a * cur^ + b * target
		if abs(v - target) <= COMPRESSOR_SMOOTH_EPS {
			cur^ = target
		} else {
			cur^ = v
			active^ = true
		}
		return true
	}

	knee_changed := step_one(&c.cur_threshold_db, c.target_threshold_db, a, b, &active)
	step_one(&c.cur_inv_slope, c.target_inv_slope, a, b, &active)
	if step_one(&c.cur_knee_db, c.target_knee_db, a, b, &active) {knee_changed = true}
	if knee_changed &&
	   c.cur_threshold_db == c.target_threshold_db &&
	   c.cur_knee_db == c.target_knee_db {
		c.cur_below_knee_lin = c.target_below_knee_lin
	}
	step_one(&c.cur_makeup_lin, c.target_makeup_lin, a, b, &active)
	step_one(&c.cur_wet, c.target_wet, a, b, &active)
	step_one(&c.cur_bypass_wet, c.target_bypass_wet, a, b, &active)
	if step_one(&c.cur_hp_mix, c.target_hp_mix, a, b, &active) && c.cur_hp_mix == 0.0 {
		c.hp_enabled = false
		c.cur_hp_g = 0.0
		c.target_hp_g = 0.0
		c.hp_ic1 = {}
		c.hp_ic2 = {}
	}
	if c.hp_enabled {
		if step_one(&c.cur_hp_g, c.target_hp_g, a, b, &active) {
			compressor_update_hp_coeffs(c)
		}
	}
	c.smoothing = active
}

@(private = "file")
compressor_hp_sample :: #force_inline proc "contextless" (c: ^Compressor, ch: int, x: f64) -> f64 {
	ic1 := c.hp_ic1[ch]
	ic2 := c.hp_ic2[ch]
	v3 := x - ic2
	v1 := c.hp_a1 * ic1 + c.hp_a2 * v3
	v2 := ic2 + c.hp_a2 * ic1 + c.hp_a3 * v3
	n1 := 2.0 * v1 - ic1
	n2 := 2.0 * v2 - ic2
	if abs(n1) < COMPRESSOR_DENORM_EPS {n1 = 0.0}
	if abs(n2) < COMPRESSOR_DENORM_EPS {n2 = 0.0}
	c.hp_ic1[ch] = n1
	c.hp_ic2[ch] = n2
	return x - COMPRESSOR_BUTTERWORTH_K * v1 - v2
}

// Compute instantaneous target gain reduction in dB (<= 0.0) from peak amplitude.
// Uses a C1-continuous quadratic soft knee around threshold_db.
@(private = "file")
compressor_gain_computer :: #force_inline proc "contextless" (c: ^Compressor, peak: f64) -> f64 {
	if c.cur_inv_slope <= 0.0 || peak <= c.cur_below_knee_lin || peak <= COMPRESSOR_FLOOR_LIN {
		return 0.0
	}
	level_db := math.ln(peak) * COMPRESSOR_LN_TO_DB
	over := level_db - c.cur_threshold_db
	half_knee := 0.5 * c.cur_knee_db
	if over <= -half_knee {
		return 0.0
	}
	if over >= half_knee {
		return -c.cur_inv_slope * over
	}
	// Strictly inside the soft knee (cur_knee_db > 0).
	u := over + half_knee
	return -c.cur_inv_slope * (u * u) / (2.0 * c.cur_knee_db)
}

// Process stereo audio in-place. Optional external sidechain supplies the
// detector signal without modifying sidechain or leaking it into audio.
compressor_process :: proc "contextless" (
	c: ^Compressor,
	audio: [][2]f32,
	sidechain: [][2]f32 = nil,
) -> Compressor_Meter {
	if c == nil || !c.initialized || len(audio) == 0 {
		return c.meter if c != nil else {}
	}

	// Settled-bypass fast path: sanitize non-finite/subnormal inputs, skip detector math.
	if !c.smoothing && c.params.bypass && c.cur_bypass_wet == 0.0 {
		for &frame in audio {
			frame[0] = compressor_sanitize_f32(frame[0])
			frame[1] = compressor_sanitize_f32(frame[1])
		}
		c.gr_db = 0.0
		c.hp_ic1 = {}
		c.hp_ic2 = {}
		c.meter = {}
		return c.meter
	}

	use_sc := sidechain != nil
	sc_len := len(sidechain)
	peak_gr := 0.0
	last_gr := 0.0

	for i in 0 ..< len(audio) {
		if c.smoothing {
			compressor_step_smoothers(c)
		}

		in_l := compressor_sanitize_f32(audio[i][0])
		in_r := compressor_sanitize_f32(audio[i][1])

		if !c.smoothing && c.params.bypass && c.cur_bypass_wet == 0.0 {
			c.gr_db = 0.0
			c.hp_ic1 = {}
			c.hp_ic2 = {}
			last_gr = 0.0
			audio[i] = {in_l, in_r}
			continue
		}

		// Detector input (external sidechain or main stereo).
		dl, dr: f64
		if use_sc {
			if i < sc_len {
				dl = f64(compressor_sanitize_f32(sidechain[i][0]))
				dr = f64(compressor_sanitize_f32(sidechain[i][1]))
			}
		} else {
			dl = f64(in_l)
			dr = f64(in_r)
		}

		if c.hp_enabled {
			hp_l := dl
			hp_r := dr
			// Skip filter math only when both input and state are identically zero.
			if dl != 0.0 || c.hp_ic1[0] != 0.0 || c.hp_ic2[0] != 0.0 {
				hp_l = compressor_hp_sample(c, 0, dl)
			}
			if dr != 0.0 || c.hp_ic1[1] != 0.0 || c.hp_ic2[1] != 0.0 {
				hp_r = compressor_hp_sample(c, 1, dr)
			}
			if c.cur_hp_mix >= 1.0 {
				dl = hp_l
				dr = hp_r
			} else {
				m := c.cur_hp_mix
				dl = (1.0 - m) * dl + m * hp_l
				dr = (1.0 - m) * dr + m * hp_r
			}
		}

		// Strict stereo link: single gain-reduction envelope from max(|L|, |R|).
		peak := max(abs(dl), abs(dr))
		g_target := compressor_gain_computer(c, peak)

		if g_target < c.gr_db {
			c.gr_db = c.attack_coeff * c.gr_db + (1.0 - c.attack_coeff) * g_target
		} else if c.gr_db < 0.0 {
			c.gr_db = c.release_coeff * c.gr_db + (1.0 - c.release_coeff) * g_target
			if c.gr_db > -COMPRESSOR_GR_EPS {c.gr_db = 0.0}
		}

		eff_gr := c.gr_db * c.cur_bypass_wet
		if eff_gr < peak_gr {peak_gr = eff_gr}
		last_gr = eff_gr

		// Fast path for near-silence / below-threshold unity gain.
		comp_lin := 1.0
		if c.gr_db < 0.0 {
			comp_lin = compressor_db_to_lin(c.gr_db)
		}
		wet_gain := comp_lin * c.cur_makeup_lin
		active_gain := (1.0 - c.cur_wet) + c.cur_wet * wet_gain
		total_gain := (1.0 - c.cur_bypass_wet) + c.cur_bypass_wet * active_gain

		out_l := compressor_sanitize_f32(f32(f64(in_l) * total_gain))
		out_r := compressor_sanitize_f32(f32(f64(in_r) * total_gain))
		audio[i] = {out_l, out_r}
	}

	c.meter = {
		gain_reduction_db = f32(last_gr),
		peak_reduction_db = f32(peak_gr),
	}
	return c.meter
}
