// Zero-latency stereo 4-band parametric EQ with optional 2nd-order Butterworth
// high-pass filter. All processing procedures are contextless and RT-safe:
// zero allocations, zero locks, subnormal-safe, and strictly block-size invariant.
package dsp

import "core:math"

EQ_MIN_RATE :: 8000
EQ_MAX_RATE :: 192000

@(private = "file")
EQ_DENORM :: 1e-24

EQ_Params :: struct {
	high_pass_hz: f64, // 0 = off, else 20..500 Hz
	band1_freq:   f64, // Low shelf, 20..500 Hz
	band1_gain:   f64, // -18..+18 dB
	band2_freq:   f64, // Low-mid bell, 60..2000 Hz
	band2_gain:   f64, // -18..+18 dB
	band2_q:      f64, // 0.3..10.0
	band3_freq:   f64, // High-mid bell, 300..8000 Hz
	band3_gain:   f64, // -18..+18 dB
	band3_q:      f64, // 0.3..10.0
	band4_freq:   f64, // High shelf ("Sparkle"), 1500..20000 Hz
	band4_gain:   f64, // -18..+18 dB
	output_db:    f64, // -24..+24 dB
}

@(private = "file")
EQ_Biquad :: struct {
	active:         bool,
	b0, b1, b2:     f64,
	a1, a2:         f64,
	z1, z2:         [2]f64, // L, R transposed Direct Form II state
}

EQ :: struct {
	rate:        int,
	params:      EQ_Params,
	stages:      [5]EQ_Biquad, // [0]=HPF, [1]=LowShelf, [2]=Bell1, [3]=Bell2, [4]=HighShelf
	output_gain: f64,
	initialized: bool,
}

eq_default_params :: proc "contextless" () -> EQ_Params {
	return {
		high_pass_hz = 0.0,
		band1_freq   = 80.0,
		band1_gain   = 0.0,
		band2_freq   = 320.0,
		band2_gain   = 0.0,
		band2_q      = 1.0,
		band3_freq   = 1800.0,
		band3_gain   = 0.0,
		band3_q      = 1.0,
		band4_freq   = 8000.0,
		band4_gain   = 0.0,
		output_db    = 0.0,
	}
}

@(private = "file")
eq_clamp_freq :: proc "contextless" (freq: f64, rate: int) -> f64 {
	nyq := f64(rate) * 0.45
	return clamp(freq, 10.0, nyq)
}

@(private = "file")
eq_biquad_unity :: proc "contextless" () -> EQ_Biquad {
	return {active = false, b0 = 1.0}
}

@(private = "file")
eq_biquad_hpf :: proc "contextless" (freq: f64, rate: int) -> EQ_Biquad {
	if freq < 20.0 {return eq_biquad_unity()}
	f := eq_clamp_freq(freq, rate)
	w0 := 2.0 * math.PI * f / f64(rate)
	cw := math.cos(w0)
	sw := math.sin(w0)
	alpha := sw / math.SQRT_TWO
	a0 := 1.0 + alpha
	inv := 1.0 / a0
	return {
		active = true,
		b0     = ((1.0 + cw) * 0.5) * inv,
		b1     = -(1.0 + cw) * inv,
		b2     = ((1.0 + cw) * 0.5) * inv,
		a1     = (-2.0 * cw) * inv,
		a2     = (1.0 - alpha) * inv,
	}
}

@(private = "file")
eq_biquad_low_shelf :: proc "contextless" (freq, gain_db: f64, rate: int) -> EQ_Biquad {
	if abs(gain_db) < 1e-6 {return eq_biquad_unity()}
	f := eq_clamp_freq(freq, rate)
	a := math.pow(10.0, gain_db / 40.0)
	w0 := 2.0 * math.PI * f / f64(rate)
	cw := math.cos(w0)
	sw := math.sin(w0)
	alpha := sw * 0.5 * math.SQRT_TWO
	two_sqrt_a_alpha := 2.0 * math.sqrt(a) * alpha
	a0 := (a + 1.0) + (a - 1.0) * cw + two_sqrt_a_alpha
	inv := 1.0 / a0
	return {
		active = true,
		b0     = (a * ((a + 1.0) - (a - 1.0) * cw + two_sqrt_a_alpha)) * inv,
		b1     = (2.0 * a * ((a - 1.0) - (a + 1.0) * cw)) * inv,
		b2     = (a * ((a + 1.0) - (a - 1.0) * cw - two_sqrt_a_alpha)) * inv,
		a1     = (-2.0 * ((a - 1.0) + (a + 1.0) * cw)) * inv,
		a2     = ((a + 1.0) + (a - 1.0) * cw - two_sqrt_a_alpha) * inv,
	}
}

@(private = "file")
eq_biquad_high_shelf :: proc "contextless" (freq, gain_db: f64, rate: int) -> EQ_Biquad {
	if abs(gain_db) < 1e-6 {return eq_biquad_unity()}
	f := eq_clamp_freq(freq, rate)
	a := math.pow(10.0, gain_db / 40.0)
	w0 := 2.0 * math.PI * f / f64(rate)
	cw := math.cos(w0)
	sw := math.sin(w0)
	alpha := sw * 0.5 * math.SQRT_TWO
	two_sqrt_a_alpha := 2.0 * math.sqrt(a) * alpha
	a0 := (a + 1.0) - (a - 1.0) * cw + two_sqrt_a_alpha
	inv := 1.0 / a0
	return {
		active = true,
		b0     = (a * ((a + 1.0) + (a - 1.0) * cw + two_sqrt_a_alpha)) * inv,
		b1     = (-2.0 * a * ((a - 1.0) + (a + 1.0) * cw)) * inv,
		b2     = (a * ((a + 1.0) + (a - 1.0) * cw - two_sqrt_a_alpha)) * inv,
		a1     = (2.0 * ((a - 1.0) - (a + 1.0) * cw)) * inv,
		a2     = ((a + 1.0) - (a - 1.0) * cw - two_sqrt_a_alpha) * inv,
	}
}

@(private = "file")
eq_biquad_peak :: proc "contextless" (freq, gain_db, q: f64, rate: int) -> EQ_Biquad {
	if abs(gain_db) < 1e-6 {return eq_biquad_unity()}
	f := eq_clamp_freq(freq, rate)
	a := math.pow(10.0, gain_db / 40.0)
	w0 := 2.0 * math.PI * f / f64(rate)
	cw := math.cos(w0)
	sw := math.sin(w0)
	alpha := sw / (2.0 * max(0.3, q))
	a0 := 1.0 + alpha / a
	inv := 1.0 / a0
	return {
		active = true,
		b0     = (1.0 + alpha * a) * inv,
		b1     = (-2.0 * cw) * inv,
		b2     = (1.0 - alpha * a) * inv,
		a1     = (-2.0 * cw) * inv,
		a2     = (1.0 - alpha / a) * inv,
	}
}

eq_init :: proc "contextless" (eq: ^EQ, rate: int, params: EQ_Params) -> bool {
	if eq == nil || rate < EQ_MIN_RATE || rate > EQ_MAX_RATE {return false}
	eq^ = {}
	eq.rate = rate
	eq.params = params
	eq.stages[0] = eq_biquad_hpf(params.high_pass_hz, rate)
	eq.stages[1] = eq_biquad_low_shelf(params.band1_freq, params.band1_gain, rate)
	eq.stages[2] = eq_biquad_peak(params.band2_freq, params.band2_gain, params.band2_q, rate)
	eq.stages[3] = eq_biquad_peak(params.band3_freq, params.band3_gain, params.band3_q, rate)
	eq.stages[4] = eq_biquad_high_shelf(params.band4_freq, params.band4_gain, rate)
	eq.output_gain = math.pow(10.0, clamp(params.output_db, -24.0, 24.0) / 20.0)
	eq.initialized = true
	return true
}

eq_reset :: proc "contextless" (eq: ^EQ) {
	if eq == nil {return}
	for &s in eq.stages {
		s.z1 = {}
		s.z2 = {}
	}
}

@(private = "file")
eq_flush :: #force_inline proc "contextless" (x: f64) -> f64 {
	return 0.0 if (x > -EQ_DENORM && x < EQ_DENORM) else x
}

eq_process :: proc "contextless" (eq: ^EQ, buf: [][2]f32) {
	if eq == nil || !eq.initialized || len(buf) == 0 {return}
	any_active := false
	for &s in eq.stages {
		if s.active {any_active = true; break}
	}
	gain := eq.output_gain
	if !any_active {
		if gain != 1.0 {
			g := f32(gain)
			for &sample in buf {
				sample.x *= g
				sample.y *= g
			}
		}
		return
	}
	for &sample in buf {
		l := f64(sample.x)
		r := f64(sample.y)
		if (l - l) != 0 {l = 0}
		if (r - r) != 0 {r = 0}
		for &st in eq.stages {
			if !st.active {continue}
			yl := st.b0 * l + st.z1[0]
			st.z1[0] = eq_flush(st.b1 * l - st.a1 * yl + st.z2[0])
			st.z2[0] = eq_flush(st.b2 * l - st.a2 * yl)
			l = yl

			yr := st.b0 * r + st.z1[1]
			st.z1[1] = eq_flush(st.b1 * r - st.a1 * yr + st.z2[1])
			st.z2[1] = eq_flush(st.b2 * r - st.a2 * yr)
			r = yr
		}
		sample.x = f32(l * gain)
		sample.y = f32(r * gain)
	}
}
