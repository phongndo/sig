package compressor_tests

import "../../src/dsp"
import "core:fmt"
import "core:math"
import "core:testing"
import "core:time"

@(private = "file")
db_to_lin :: proc(db: f64) -> f32 {
	return f32(math.pow(10.0, db / 20.0))
}

@(private = "file")
lin_to_db :: proc(lin: f64) -> f64 {
	return 20.0 * math.log10(max(lin, 1e-12))
}

@(private = "file")
fill_dc :: proc(buf: [][2]f32, l, r: f32) {
	for &f in buf {f = {l, r}}
}

@(private = "file")
fill_sine :: proc(buf: [][2]f32, rate: int, freq_hz: f64, amp_l, amp_r: f32, phase_offset := 0) {
	w := 2.0 * math.PI * freq_hz / f64(rate)
	for &f, i in buf {
		s := f32(math.sin(w * f64(i + phase_offset)))
		f = {amp_l * s, amp_r * s}
	}
}

@(private = "file")
rms_stereo :: proc(buf: [][2]f32) -> (f64, f64) {
	sl, sr: f64
	for f in buf {
		sl += f64(f[0]) * f64(f[0])
		sr += f64(f[1]) * f64(f[1])
	}
	n := f64(max(1, len(buf)))
	return math.sqrt(sl / n), math.sqrt(sr / n)
}

@(test)
compressor_init_and_param_sanitization :: proc(t: ^testing.T) {
	c: dsp.Compressor
	testing.expect(t, !dsp.compressor_init(nil, 48000))
	testing.expect(t, !dsp.compressor_init(&c, 0))
	testing.expect(t, !dsp.compressor_init(&c, -48000))
	testing.expect(t, !dsp.compressor_init(&c, dsp.COMPRESSOR_MIN_RATE - 1))
	testing.expect(t, !dsp.compressor_init(&c, dsp.COMPRESSOR_MAX_RATE + 1))

	for rate in ([5]int{8000, 44100, 48000, 96000, 192000}) {
		testing.expect(t, dsp.compressor_init(&c, rate))
	}

	nan := math.nan_f64()
	inf := math.inf_f64(1)
	ninf := math.inf_f64(-1)
	bad := dsp.Compressor_Params {
		threshold_db = nan,
		ratio        = ninf,
		knee_db      = inf,
		attack_ms    = -5.0,
		release_ms   = 99999.0,
		makeup_db    = 100.0,
		mix          = -2.0,
		detector_hp  = 9000.0,
	}
	clean := dsp.compressor_sanitize_params(bad, 8000)
	def := dsp.compressor_default_params()
	testing.expect_value(t, clean.threshold_db, def.threshold_db)
	testing.expect_value(t, clean.ratio, def.ratio)
	testing.expect_value(t, clean.knee_db, def.knee_db)
	testing.expect_value(t, clean.attack_ms, dsp.COMPRESSOR_MIN_ATTACK_MS)
	testing.expect_value(t, clean.release_ms, dsp.COMPRESSOR_MAX_RELEASE_MS)
	testing.expect_value(t, clean.makeup_db, dsp.COMPRESSOR_MAX_MAKEUP_DB)
	testing.expect_value(t, clean.mix, dsp.COMPRESSOR_MIN_MIX)
	testing.expect_value(t, clean.detector_hp, dsp.COMPRESSOR_MAX_HP_HZ)
}

@(test)
compressor_steady_levels_ratio_makeup_and_mix :: proc(t: ^testing.T) {
	RATE :: 48000
	N :: 4800 // 100 ms, well settled for 1 ms attack
	buf := make([][2]f32, N)
	defer delete(buf)

	c: dsp.Compressor
	params := dsp.Compressor_Params {
		threshold_db = -20.0,
		ratio        = 4.0,
		knee_db      = 0.0,
		attack_ms    = 1.0,
		release_ms   = 50.0,
		makeup_db    = 0.0,
		mix          = 1.0,
	}
	testing.expect(t, dsp.compressor_init(&c, RATE, params))

	// Below threshold (-30 dBFS): zero gain reduction, exact unity.
	a_low := db_to_lin(-30.0)
	fill_dc(buf, a_low, a_low)
	m := dsp.compressor_process(&c, buf)
	testing.expect(t, abs(m.gain_reduction_db) < 1e-5)
	testing.expect(t, abs(buf[N - 1][0] - a_low) < 1e-6)

	// At threshold (-20 dBFS, hard knee): zero gain reduction.
	dsp.compressor_reset(&c)
	a_th := db_to_lin(-20.0)
	fill_dc(buf, a_th, a_th)
	m = dsp.compressor_process(&c, buf)
	testing.expect(t, abs(m.gain_reduction_db) < 1e-5)
	testing.expect(t, abs(buf[N - 1][0] - a_th) < 1e-6)

	// +12 dB over threshold (-8 dBFS) at 4:1 -> -9.0 dB GR, -17.0 dBFS output.
	dsp.compressor_reset(&c)
	a_hi := db_to_lin(-8.0)
	fill_dc(buf, a_hi, a_hi)
	m = dsp.compressor_process(&c, buf)
	testing.expectf(
		t,
		abs(m.gain_reduction_db - (-9.0)) < 0.02,
		"expected -9.0 dB GR, got %.4f",
		m.gain_reduction_db,
	)
	out_db := lin_to_db(f64(buf[N - 1][0]))
	testing.expectf(t, abs(out_db - (-17.0)) < 0.02, "expected -17.0 dBFS, got %.4f", out_db)

	// Ratio 1:1 -> zero gain reduction even at 0 dBFS.
	params.ratio = 1.0
	testing.expect(t, dsp.compressor_init(&c, RATE, params))
	fill_dc(buf, 1.0, 1.0)
	m = dsp.compressor_process(&c, buf)
	testing.expect(t, abs(m.gain_reduction_db) < 1e-5)
	testing.expect(t, abs(buf[N - 1][0] - 1.0) < 1e-6)

	// Ratio 100:1 (limiting): 0 dBFS with -20 dB threshold -> -19.8 dB GR.
	params.ratio = 100.0
	testing.expect(t, dsp.compressor_init(&c, RATE, params))
	fill_dc(buf, 1.0, 1.0)
	m = dsp.compressor_process(&c, buf)
	testing.expectf(
		t,
		abs(m.gain_reduction_db - (-19.8)) < 0.02,
		"expected -19.8 dB GR, got %.4f",
		m.gain_reduction_db,
	)

	// Makeup gain +6 dB shifts output by +6 dB without changing GR meter.
	params.ratio = 4.0
	params.makeup_db = 6.0
	testing.expect(t, dsp.compressor_init(&c, RATE, params))
	fill_dc(buf, a_hi, a_hi)
	m = dsp.compressor_process(&c, buf)
	testing.expect(t, abs(m.gain_reduction_db - (-9.0)) < 0.02)
	out_db = lin_to_db(f64(buf[N - 1][0]))
	testing.expectf(t, abs(out_db - (-11.0)) < 0.02, "expected -11.0 dBFS, got %.4f", out_db)

	// Parallel wet mix 0.5: linear blend of dry (-8 dBFS) and wet (-11 dBFS).
	params.mix = 0.5
	testing.expect(t, dsp.compressor_init(&c, RATE, params))
	fill_dc(buf, a_hi, a_hi)
	_ = dsp.compressor_process(&c, buf)
	expected_blend := 0.5 * a_hi + 0.5 * db_to_lin(-11.0)
	testing.expectf(
		t,
		abs(buf[N - 1][0] - expected_blend) < 1e-4,
		"expected %.6f, got %.6f",
		expected_blend,
		buf[N - 1][0],
	)

	// Mix 0.0 -> pure dry.
	params.mix = 0.0
	testing.expect(t, dsp.compressor_init(&c, RATE, params))
	fill_dc(buf, a_hi, a_hi)
	_ = dsp.compressor_process(&c, buf)
	testing.expect(t, abs(buf[N - 1][0] - a_hi) < 1e-6)
}

@(test)
compressor_soft_knee_static_curve :: proc(t: ^testing.T) {
	RATE :: 48000
	N :: 4800
	buf := make([][2]f32, N)
	defer delete(buf)

	// Threshold -18 dBFS, ratio 4:1 (inv_slope = 0.75), knee 12 dB -> knee span [-24, -12].
	c: dsp.Compressor
	params := dsp.Compressor_Params {
		threshold_db = -18.0,
		ratio        = 4.0,
		knee_db      = 12.0,
		attack_ms    = 0.5,
		release_ms   = 50.0,
		makeup_db    = 0.0,
		mix          = 1.0,
	}
	testing.expect(t, dsp.compressor_init(&c, RATE, params))

	Case :: struct {
		in_db:       f64,
		expected_gr: f64,
	}
	cases := [5]Case {
		{-26.0, 0.0},
		{-21.0, -0.75 * 9.0 / 24.0}, // -0.28125 dB
		{-18.0, -0.75 * 36.0 / 24.0}, // -1.125 dB
		{-15.0, -0.75 * 81.0 / 24.0}, // -2.53125 dB
		{-6.0, -9.0}, // above knee: identical to hard knee
	}

	prev_gr := f32(1.0)
	for tc in cases {
		dsp.compressor_reset(&c)
		a := db_to_lin(tc.in_db)
		fill_dc(buf, a, a)
		m := dsp.compressor_process(&c, buf)
		testing.expectf(
			t,
			abs(f64(m.gain_reduction_db) - tc.expected_gr) < 0.015,
			"in=%.1f dB: expected GR=%.5f, got %.5f",
			tc.in_db,
			tc.expected_gr,
			m.gain_reduction_db,
		)
		testing.expect(t, m.gain_reduction_db <= prev_gr)
		prev_gr = m.gain_reduction_db
	}
}

@(test)
compressor_attack_and_release_durations :: proc(t: ^testing.T) {
	for rate in ([2]int{48000, 96000}) {
		c: dsp.Compressor
		params := dsp.Compressor_Params {
			threshold_db = -20.0,
			ratio        = 4.0,
			knee_db      = 0.0,
			attack_ms    = 10.0,
			release_ms   = 100.0,
			makeup_db    = 0.0,
			mix          = 1.0,
		}
		testing.expect(t, dsp.compressor_init(&c, rate, params))

		atk_samples := rate / 100 // 10 ms
		rel_samples := rate / 10 // 100 ms

		// Step up to 0 dBFS (+20 dB over -> -15.0 dB target GR).
		atk_buf := make([][2]f32, atk_samples)
		defer delete(atk_buf)
		fill_dc(atk_buf, 1.0, 1.0)
		m1 := dsp.compressor_process(&c, atk_buf)
		// 1 - e^-1 = 63.212% of -15.0 dB = -9.4818 dB.
		expected_atk := -15.0 * (1.0 - math.exp(-1.0))
		testing.expectf(
			t,
			abs(f64(m1.gain_reduction_db) - expected_atk) < 0.15,
			"rate=%d attack 1-tau: expected %.3f dB, got %.3f dB",
			rate,
			expected_atk,
			m1.gain_reduction_db,
		)
		// Monotonic attack, no overshoot past -15 dB.
		testing.expect(t, m1.peak_reduction_db >= -15.01)

		// Settle for 8x attack time -> near full -15.0 dB.
		settle_buf := make([][2]f32, 8 * atk_samples)
		defer delete(settle_buf)
		fill_dc(settle_buf, 1.0, 1.0)
		m_settle := dsp.compressor_process(&c, settle_buf)
		testing.expectf(
			t,
			abs(f64(m_settle.gain_reduction_db) - (-15.0)) < 0.05,
			"rate=%d settled GR: got %.3f dB",
			rate,
			m_settle.gain_reduction_db,
		)

		// Step down to silence (-40 dBFS) for 1 release time constant (100 ms).
		rel_buf := make([][2]f32, rel_samples)
		defer delete(rel_buf)
		fill_dc(rel_buf, db_to_lin(-40.0), db_to_lin(-40.0))
		m_rel := dsp.compressor_process(&c, rel_buf)
		// e^-1 = 36.788% of -15.0 dB = -5.5182 dB.
		expected_rel := -15.0 * math.exp(-1.0)
		testing.expectf(
			t,
			abs(f64(m_rel.gain_reduction_db) - expected_rel) < 0.15,
			"rate=%d release 1-tau: expected %.3f dB, got %.3f dB",
			rate,
			expected_rel,
			m_rel.gain_reduction_db,
		)
		testing.expect(t, m_rel.gain_reduction_db <= 0.0)

		// Release to full recovery (8 * release_ms).
		tail_buf := make([][2]f32, 8 * rel_samples)
		defer delete(tail_buf)
		fill_dc(tail_buf, 0.0, 0.0)
		m_tail := dsp.compressor_process(&c, tail_buf)
		testing.expect(t, m_tail.gain_reduction_db > -0.02 && m_tail.gain_reduction_db <= 0.0)
	}
}

@(test)
compressor_stereo_imaging_preserved :: proc(t: ^testing.T) {
	RATE :: 48000
	N :: 4800
	buf := make([][2]f32, N)
	defer delete(buf)

	c: dsp.Compressor
	params := dsp.Compressor_Params {
		threshold_db = -20.0,
		ratio        = 6.0,
		knee_db      = 6.0,
		attack_ms    = 2.0,
		release_ms   = 60.0,
		makeup_db    = 3.0,
		mix          = 1.0,
	}
	testing.expect(t, dsp.compressor_init(&c, RATE, params))

	// Left is 12 dB hotter than right (exact 4:1 amplitude ratio).
	al := db_to_lin(-3.0)
	ar := al * 0.25
	fill_sine(buf, RATE, 1000.0, al, ar)
	m_left := dsp.compressor_process(&c, buf)
	testing.expect(t, m_left.peak_reduction_db < -10.0)

	for f in buf {
		if abs(f[1]) > 1e-4 {
			ratio := f[0] / f[1]
			testing.expectf(t, abs(ratio - 4.0) < 1e-4, "stereo ratio drifted: %.6f", ratio)
		}
	}

	// Mirror (right 12 dB hotter than left) must produce identical peak GR.
	dsp.compressor_reset(&c)
	fill_sine(buf, RATE, 1000.0, ar, al)
	m_right := dsp.compressor_process(&c, buf)
	testing.expect(t, abs(m_left.peak_reduction_db - m_right.peak_reduction_db) < 1e-5)
}

@(test)
compressor_detector_high_pass_preserves_bass :: proc(t: ^testing.T) {
	RATE :: 48000
	N :: 9600 // 200 ms
	buf_no_hp := make([][2]f32, N)
	buf_hp := make([][2]f32, N)
	defer delete(buf_no_hp)
	defer delete(buf_hp)

	amp := db_to_lin(-6.0)
	fill_sine(buf_no_hp, RATE, 40.0, amp, amp)
	fill_sine(buf_hp, RATE, 40.0, amp, amp)

	c_no_hp, c_hp: dsp.Compressor
	base := dsp.Compressor_Params {
		threshold_db = -24.0,
		ratio        = 8.0,
		knee_db      = 0.0,
		attack_ms    = 2.0,
		release_ms   = 80.0,
		makeup_db    = 0.0,
		mix          = 1.0,
		detector_hp  = 0.0,
	}
	with_hp := base
	with_hp.detector_hp = 150.0
	testing.expect(t, dsp.compressor_init(&c_no_hp, RATE, base))
	testing.expect(t, dsp.compressor_init(&c_hp, RATE, with_hp))

	m_no_hp := dsp.compressor_process(&c_no_hp, buf_no_hp)
	m_hp := dsp.compressor_process(&c_hp, buf_hp)
	// Without HPF, 40 Hz -6 dBFS sine triggers heavy compression (>10 dB GR).
	testing.expectf(
		t,
		m_no_hp.gain_reduction_db < -10.0,
		"no_hp GR=%.2f",
		m_no_hp.gain_reduction_db,
	)
	// With 150 Hz 2nd-order HPF (~-23 dB at 40 Hz), detector stays below -24 dBFS threshold.
	testing.expectf(t, m_hp.gain_reduction_db > -1.0, "hp GR=%.2f", m_hp.gain_reduction_db)

	// Main audio bass must remain unfiltered (RMS matches original -6 dBFS sine).
	rms_l, _ := rms_stereo(buf_hp[N / 2:])
	expected_rms := f64(amp) / math.SQRT_TWO
	testing.expectf(
		t,
		abs(rms_l - expected_rms) < 0.02,
		"bass filtered out of main audio: rms=%.4f expected=%.4f",
		rms_l,
		expected_rms,
	)

	// High-frequency 2 kHz sine passes HPF and compresses nearly identically.
	dsp.compressor_reset(&c_no_hp)
	dsp.compressor_reset(&c_hp)
	fill_sine(buf_no_hp, RATE, 2000.0, amp, amp)
	fill_sine(buf_hp, RATE, 2000.0, amp, amp)
	m_hi_no := dsp.compressor_process(&c_no_hp, buf_no_hp)
	m_hi_hp := dsp.compressor_process(&c_hp, buf_hp)
	testing.expectf(
		t,
		abs(m_hi_no.gain_reduction_db - m_hi_hp.gain_reduction_db) < 0.5,
		"2kHz mismatch: no_hp=%.2f hp=%.2f",
		m_hi_no.gain_reduction_db,
		m_hi_hp.gain_reduction_db,
	)
}

@(test)
compressor_external_sidechain_isolated :: proc(t: ^testing.T) {
	RATE :: 48000
	N :: 4800
	main_buf := make([][2]f32, N)
	sc_buf := make([][2]f32, N)
	sc_copy := make([][2]f32, N)
	defer delete(main_buf)
	defer delete(sc_buf)
	defer delete(sc_copy)

	c: dsp.Compressor
	params := dsp.Compressor_Params {
		threshold_db = -18.0,
		ratio        = 6.0,
		knee_db      = 0.0,
		attack_ms    = 1.0,
		release_ms   = 50.0,
		makeup_db    = 0.0,
		mix          = 1.0,
	}
	testing.expect(t, dsp.compressor_init(&c, RATE, params))

	// Quiet main (-24 dBFS, below threshold) ducked by loud sidechain (-3 dBFS).
	a_main := db_to_lin(-24.0)
	a_sc := db_to_lin(-3.0)
	fill_dc(main_buf, a_main, a_main)
	fill_dc(sc_buf, a_sc, a_sc)
	copy(sc_copy, sc_buf)

	m := dsp.compressor_process(&c, main_buf, sc_buf)
	// +15 dB over threshold at 6:1 -> -12.5 dB GR -> main ducks to -36.5 dBFS.
	testing.expectf(
		t,
		abs(m.gain_reduction_db - (-12.5)) < 0.05,
		"sc GR=%.3f",
		m.gain_reduction_db,
	)
	out_db := lin_to_db(f64(main_buf[N - 1][0]))
	testing.expectf(t, abs(out_db - (-36.5)) < 0.05, "ducked main=%.3f dBFS", out_db)

	// Sidechain buffer must never be modified.
	for i in 0 ..< N {
		testing.expect(t, sc_buf[i] == sc_copy[i])
	}

	// Silent main + loud sidechain -> zero bleed into main output, meter still tracks GR.
	dsp.compressor_reset(&c)
	fill_dc(main_buf, 0.0, 0.0)
	m_silent := dsp.compressor_process(&c, main_buf, sc_buf)
	testing.expect(t, m_silent.gain_reduction_db < -12.0)
	for f in main_buf {
		testing.expect(t, f[0] == 0.0 && f[1] == 0.0)
	}

	// Shorter sidechain slice safely pads remaining frames with silence.
	dsp.compressor_reset(&c)
	fill_dc(main_buf, a_main, a_main)
	m_short := dsp.compressor_process(&c, main_buf, sc_buf[:256])
	testing.expect(t, m_short.peak_reduction_db < -5.0)
	testing.expect(t, m_short.gain_reduction_db > m_short.peak_reduction_db)
}

@(test)
compressor_parameter_smoothing_and_bypass :: proc(t: ^testing.T) {
	RATE :: 48000
	BLK :: 2400 // 50 ms
	buf := make([][2]f32, BLK)
	orig := make([][2]f32, BLK)
	defer delete(buf)
	defer delete(orig)

	c: dsp.Compressor
	params := dsp.Compressor_Params {
		threshold_db = -6.0,
		ratio        = 4.0,
		knee_db      = 0.0,
		attack_ms    = 5.0,
		release_ms   = 50.0,
		makeup_db    = 0.0,
		mix          = 1.0,
	}
	testing.expect(t, dsp.compressor_init(&c, RATE, params))

	// Warm up on a steady -6 dBFS DC signal, then jump threshold/makeup aggressively.
	amp := db_to_lin(-6.0)
	fill_dc(buf, amp, amp)
	_ = dsp.compressor_process(&c, buf)
	prev_sample := buf[BLK - 1][0]

	params.threshold_db = -42.0
	params.makeup_db = 12.0
	params.knee_db = 12.0
	dsp.compressor_update(&c, params)

	fill_dc(buf, amp, amp)
	_ = dsp.compressor_process(&c, buf)
	max_step: f32 = 0.0
	for f in buf {
		step := abs(f[0] - prev_sample)
		if step > max_step {max_step = step}
		prev_sample = f[0]
	}
	// Smooth 5 ms ramp keeps single-sample jump tiny (vs >1.0 instantaneous click).
	testing.expectf(t, max_step < 0.02, "parameter update click detected: max_step=%.5f", max_step)

	// Click-free bypass transition (active -> bypassed -> active).
	params.bypass = true
	dsp.compressor_update(&c, params)
	fill_dc(buf, amp, amp)
	_ = dsp.compressor_process(&c, buf)
	max_byp_step: f32 = 0.0
	for f in buf {
		step := abs(f[0] - prev_sample)
		if step > max_byp_step {max_byp_step = step}
		prev_sample = f[0]
	}
	testing.expectf(t, max_byp_step < 0.02, "bypass toggle click: max_step=%.5f", max_byp_step)

	// Once bypass has settled, output must equal dry input bit-for-bit and GR == 0.
	fill_sine(buf, RATE, 440.0, 0.7, 0.35)
	copy(orig, buf)
	m_byp := dsp.compressor_process(&c, buf)
	testing.expect(t, m_byp.gain_reduction_db == 0.0 && m_byp.peak_reduction_db == 0.0)
	for i in 0 ..< BLK {
		testing.expect(t, buf[i] == orig[i])
	}
}

@(test)
compressor_extreme_controls_nonfinite_and_denormals :: proc(t: ^testing.T) {
	N :: 512
	buf := make([][2]f32, N)
	sc := make([][2]f32, N)
	defer delete(buf)
	defer delete(sc)

	extremes := [4]dsp.Compressor_Params {
		{-60.0, 100.0, 0.0, 0.05, 5.0, 24.0, 1.0, 500.0, false},
		{0.0, 1.0, 24.0, 250.0, 2500.0, -24.0, 0.0, 20.0, false},
		{-30.0, 20.0, 24.0, 0.05, 2500.0, 12.0, 0.5, 120.0, false},
		{-60.0, 100.0, 0.0, 0.05, 5.0, 24.0, 1.0, 200.0, true},
	}

	nan32 := math.nan_f32()
	inf32 := math.inf_f32(1)
	ninf32 := math.inf_f32(-1)

	for rate in ([2]int{8000, 192000}) {
		for p in extremes {
			c: dsp.Compressor
			testing.expect(t, dsp.compressor_init(&c, rate, p))
			for i in 0 ..< N {
				switch i % 8 {
				case 0:
					buf[i] = {nan32, inf32}
					sc[i] = {ninf32, nan32}
				case 1:
					buf[i] = {1e-40, -1e-40} // subnormals
					sc[i] = {1e-42, 0.0}
				case 2:
					buf[i] = {4.0, -4.0} // hot +12 dBFS
					sc[i] = {2.0, -2.0}
				case:
					buf[i] = {0.0, 0.0}
					sc[i] = {0.0, 0.0}
				}
			}
			m := dsp.compressor_process(&c, buf, sc)
			testing.expect(
				t,
				!math.is_nan(m.gain_reduction_db) &&
				!math.is_inf(m.gain_reduction_db) &&
				m.gain_reduction_db <= 0.0,
			)
			testing.expect(
				t,
				!math.is_nan(m.peak_reduction_db) &&
				!math.is_inf(m.peak_reduction_db) &&
				m.peak_reduction_db <= 0.0,
			)
			for f in buf {
				testing.expect(t, !math.is_nan(f[0]) && !math.is_inf(f[0]))
				testing.expect(t, !math.is_nan(f[1]) && !math.is_inf(f[1]))
			}
		}
	}
}

@(test)
compressor_block_size_equivalence :: proc(t: ^testing.T) {
	RATE :: 48000
	TOTAL :: 4096
	UPDATE_AT :: 1500

	src := make([][2]f32, TOTAL)
	ref := make([][2]f32, TOTAL)
	chunked := make([][2]f32, TOTAL)
	defer delete(src)
	defer delete(ref)
	defer delete(chunked)

	// Multi-section synthetic signal: silence -> burst -> quiet -> mid -> burst.
	for i in 0 ..< TOTAL {
		amp: f32 = 0.0
		if i >= 200 &&
		   i <
			   1200 {amp = 0.9} else if i >= 1200 && i < 2200 {amp = 0.05} else if i >= 2200 && i < 3400 {amp = 0.6}
		s := f32(math.sin(2.0 * math.PI * 330.0 * f64(i) / f64(RATE)))
		c2 := f32(math.cos(2.0 * math.PI * 71.0 * f64(i) / f64(RATE)))
		src[i] = {amp * (0.7 * s + 0.3 * c2), amp * (0.4 * s + 0.6 * c2)}
	}
	copy(ref, src)
	copy(chunked, src)

	p1 := dsp.Compressor_Params {
		threshold_db = -18.0,
		ratio        = 5.0,
		knee_db      = 8.0,
		attack_ms    = 4.0,
		release_ms   = 60.0,
		makeup_db    = 3.0,
		mix          = 0.85,
		detector_hp  = 100.0,
	}
	p2 := p1
	p2.threshold_db = -28.0
	p2.ratio = 10.0
	p2.makeup_db = 6.0
	p2.detector_hp = 180.0

	c_ref, c_chk: dsp.Compressor
	testing.expect(t, dsp.compressor_init(&c_ref, RATE, p1))
	testing.expect(t, dsp.compressor_init(&c_chk, RATE, p1))

	// Reference: single call before UPDATE_AT, single call after.
	_ = dsp.compressor_process(&c_ref, ref[:UPDATE_AT])
	dsp.compressor_update(&c_ref, p2)
	m_ref := dsp.compressor_process(&c_ref, ref[UPDATE_AT:])

	// Chunked: irregular block sizes, applying update at exact same sample UPDATE_AT.
	sizes := [9]int{1, 3, 7, 16, 31, 64, 127, 256, 513}
	pos := 0
	si := 0
	updated := false
	m_chk: dsp.Compressor_Meter
	for pos < TOTAL {
		if !updated && pos == UPDATE_AT {
			dsp.compressor_update(&c_chk, p2)
			updated = true
		}
		limit := UPDATE_AT if !updated else TOTAL
		n := min(sizes[si % len(sizes)], limit - pos)
		si += 1
		m_chk = dsp.compressor_process(&c_chk, chunked[pos:pos + n])
		pos += n
	}

	for i in 0 ..< TOTAL {
		testing.expectf(
			t,
			ref[i] == chunked[i],
			"block-size mismatch at sample %d: ref=%v chunked=%v",
			i,
			ref[i],
			chunked[i],
		)
	}
	testing.expect_value(t, m_ref.gain_reduction_db, m_chk.gain_reduction_db)
}

@(test)
compressor_micro_updates_hp_crossfade_and_bypass_subnormals :: proc(t: ^testing.T) {
	RATE :: 48000

	// 1) Micro-updates (<= 1e-6 per step) must not stall smoothing.
	c: dsp.Compressor
	p := dsp.Compressor_Params {
		threshold_db = -18.0,
		ratio        = 4.0,
		knee_db      = 0.0,
		attack_ms    = 1.0,
		release_ms   = 50.0,
		makeup_db    = 0.0,
		mix          = 1.0,
	}
	testing.expect(t, dsp.compressor_init(&c, RATE, p))
	blk: [16][2]f32
	for step in 1 ..= 2000 {
		p.mix = 1.0 - f64(step) * 5e-7 // 0.001 total via sub-epsilon steps
		dsp.compressor_update(&c, p)
		fill_dc(blk[:], 0.5, 0.5)
		_ = dsp.compressor_process(&c, blk[:])
	}
	testing.expectf(
		t,
		abs(c.cur_wet - 0.999) < 1e-9,
		"micro-update stalled: cur_wet=%.9f",
		c.cur_wet,
	)

	// 2) Bypass settle + subnormal flushing is block-size invariant.
	N :: 2048
	sub := transmute(f32)u32(1)
	src := make([][2]f32, N)
	ref := make([][2]f32, N)
	chk := make([][2]f32, N)
	defer delete(src)
	defer delete(ref)
	defer delete(chk)
	for i in 0 ..< N {
		if i % 4 == 0 {
			src[i] = {sub, -sub}
		} else {
			s := f32(0.4 * math.sin(2.0 * math.PI * 220.0 * f64(i) / f64(RATE)))
			src[i] = {s, s}
		}
	}
	copy(ref, src)
	copy(chk, src)

	c_ref, c_chk: dsp.Compressor
	bp_params := dsp.compressor_default_params()
	testing.expect(t, dsp.compressor_init(&c_ref, RATE, bp_params))
	testing.expect(t, dsp.compressor_init(&c_chk, RATE, bp_params))
	bp_params.bypass = true
	dsp.compressor_update(&c_ref, bp_params)
	dsp.compressor_update(&c_chk, bp_params)

	_ = dsp.compressor_process(&c_ref, ref)
	splits := [5]int{7, 31, 64, 128, 257}
	for pos, si := 0, 0; pos < N; si += 1 {
		n := min(splits[si % len(splits)], N - pos)
		_ = dsp.compressor_process(&c_chk, chk[pos:pos + n])
		pos += n
	}
	for i in 0 ..< N {
		testing.expectf(t, ref[i] == chk[i], "bypass subnormal mismatch at %d", i)
		if i % 4 == 0 {
			testing.expect(t, ref[i][0] == 0.0 && ref[i][1] == 0.0)
		}
	}

	// 3) Detector HPF 0 -> 150 Hz -> 0 crossfades smoothly and stays block-size invariant.
	HP_N :: 9600
	hp_src := make([][2]f32, HP_N)
	hp_ref := make([][2]f32, HP_N)
	hp_chk := make([][2]f32, HP_N)
	defer delete(hp_src)
	defer delete(hp_ref)
	defer delete(hp_chk)
	fill_sine(hp_src, RATE, 40.0, db_to_lin(-6.0), db_to_lin(-6.0))
	copy(hp_ref, hp_src)
	copy(hp_chk, hp_src)

	hp_base := dsp.Compressor_Params {
		threshold_db = -24.0,
		ratio        = 8.0,
		knee_db      = 0.0,
		attack_ms    = 1.0,
		release_ms   = 20.0,
		makeup_db    = 0.0,
		mix          = 1.0,
		detector_hp  = 0.0,
	}
	hp_on := hp_base
	hp_on.detector_hp = 150.0
	testing.expect(t, dsp.compressor_init(&c_ref, RATE, hp_base))
	testing.expect(t, dsp.compressor_init(&c_chk, RATE, hp_base))

	// Warm up (0..3200), enable HPF at 3200, disable HPF at 6400.
	_ = dsp.compressor_process(&c_ref, hp_ref[:3200])
	dsp.compressor_update(&c_ref, hp_on)
	m_on := dsp.compressor_process(&c_ref, hp_ref[3200:6400])
	dsp.compressor_update(&c_ref, hp_base)
	m_off := dsp.compressor_process(&c_ref, hp_ref[6400:])

	testing.expectf(
		t,
		m_on.gain_reduction_db > -1.0,
		"hp-on settled GR=%.2f",
		m_on.gain_reduction_db,
	)
	testing.expectf(
		t,
		m_off.gain_reduction_db < -10.0,
		"hp-off settled GR=%.2f",
		m_off.gain_reduction_db,
	)
	testing.expect(t, !c_ref.hp_enabled && c_ref.cur_hp_mix == 0.0)

	// Verify smooth sample-to-sample step across both HPF toggle points.
	for edge in ([2]int{3200, 6400}) {
		max_step: f32 = 0.0
		for i in edge ..< edge + 512 {
			step := abs(hp_ref[i][0] - hp_ref[i - 1][0])
			if step > max_step {max_step = step}
		}
		testing.expectf(
			t,
			max_step < 0.015,
			"HPF toggle click near %d: max_step=%.5f",
			edge,
			max_step,
		)
	}

	// Verify exact block-size equivalence across both HPF toggles.
	for pos, si := 0, 0; pos < HP_N; si += 1 {
		if pos == 3200 {dsp.compressor_update(&c_chk, hp_on)}
		if pos == 6400 {dsp.compressor_update(&c_chk, hp_base)}
		limit := 3200 if pos < 3200 else 6400 if pos < 6400 else HP_N
		n := min(splits[si % len(splits)], limit - pos)
		_ = dsp.compressor_process(&c_chk, hp_chk[pos:pos + n])
		pos += n
	}
	for i in 0 ..< HP_N {
		testing.expectf(t, hp_ref[i] == hp_chk[i], "HPF toggle block mismatch at %d", i)
	}

	// 4) Deferred below-knee linear bound stays exact through threshold/knee reversal.
	tk_params := dsp.Compressor_Params {
		threshold_db = -12.0,
		ratio        = 4.0,
		knee_db      = 0.0,
		attack_ms    = 0.5,
		release_ms   = 20.0,
		makeup_db    = 0.0,
		mix          = 1.0,
	}
	testing.expect(t, dsp.compressor_init(&c, RATE, tk_params))
	tk_buf := make([][2]f32, 2400)
	defer delete(tk_buf)
	fill_dc(tk_buf, db_to_lin(-18.0), db_to_lin(-18.0))
	tk_params.threshold_db = -30.0
	tk_params.knee_db = 12.0
	dsp.compressor_update(&c, tk_params)
	_ = dsp.compressor_process(&c, tk_buf[:64]) // mid-ramp
	tk_params.threshold_db = -24.0
	tk_params.knee_db = 0.0
	dsp.compressor_update(&c, tk_params)
	m_tk := dsp.compressor_process(&c, tk_buf[64:])
	// -18 dBFS is +6 dB over -24 dB threshold at 4:1 -> -4.5 dB GR.
	testing.expectf(
		t,
		abs(m_tk.gain_reduction_db - (-4.5)) < 0.02,
		"reversed threshold ramp GR=%.4f",
		m_tk.gain_reduction_db,
	)
	// Below-knee linear bound must snap to exact target once smoothing completes.
	testing.expect(t, !c.smoothing)
	testing.expectf(
		t,
		abs(c.cur_below_knee_lin - f64(db_to_lin(-24.0))) < 1e-6,
		"cur_below_knee_lin=%.8f",
		c.cur_below_knee_lin,
	)
}

@(test)
compressor_release_throughput :: proc(t: ^testing.T) {
	if !#config(SIG_COMPRESSOR_BENCH, false) {return}
	RATE :: 48000
	BLK :: 128
	BLOCKS :: 50000 // 6.4M stereo frames (~133.3 s of 48 kHz audio)

	run_bench :: proc(label: string, p: dsp.Compressor_Params, active: bool) {
		c: dsp.Compressor
		dsp.compressor_init(&c, RATE, p)
		b := make([][2]f32, BLK)
		defer delete(b)
		checksum: f64
		start := time.tick_now()
		for k in 0 ..< BLOCKS {
			if active {
				v := f32(0.75) if (k & 1) == 0 else f32(0.25)
				for &f in b {f = {v, -0.5 * v}}
			} else {
				for &f in b {f = {0.0, 0.0}}
			}
			_ = dsp.compressor_process(&c, b)
			checksum += f64(abs(b[0][0]))
		}
		elapsed := time.duration_seconds(time.tick_since(start))
		frames := f64(BLK * BLOCKS)
		ns_per_frame := elapsed * 1e9 / frames
		realtime_x := (frames / f64(RATE)) / elapsed
		fmt.printfln(
			"[compressor bench] %-24s %.2f ns/frame  (%.0fx realtime, chk=%.1f)",
			label,
			ns_per_frame,
			realtime_x,
			checksum,
		)
	}

	p_active := dsp.compressor_default_params()
	p_hp := p_active
	p_hp.detector_hp = 120.0
	run_bench("active (no HPF)", p_active, true)
	run_bench("active (120Hz HPF)", p_hp, true)
	run_bench("near-silence (no HPF)", p_active, false)
	_ = t
}
