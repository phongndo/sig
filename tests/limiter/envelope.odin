package limiter_tests

import "../../src/dsp"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:time"

@(private = "file")
db_to_lin :: proc(db: f64) -> f64 {
	return math.pow(10.0, db / 20.0)
}

@(private = "file")
is_finite_f32 :: proc(x: f32) -> bool {
	return (transmute(u32)x & 0x7f80_0000) != 0x7f80_0000
}

@(private = "file")
is_denormal_f32 :: proc(x: f32) -> bool {
	bits := transmute(u32)x
	exp := bits & 0x7f80_0000
	mant := bits & 0x007f_ffff
	return exp == 0 && mant != 0
}

// Independent 32-tap Hann-windowed 4x sinc intersample peak meter for external
// verification of true-peak limiting (completely separate from limiter FIR).
@(private = "file")
independent_true_peak_4x :: proc(buf: [][2]f32) -> f64 {
	TAPS :: 32
	HALF :: TAPS / 2
	peak: f64 = 0
	for s in buf {
		peak = max(peak, abs(f64(s.x)), abs(f64(s.y)))
	}
	if len(buf) < TAPS {return peak}
	coeffs: [3][TAPS]f64
	for p in 0 ..< 3 {
		delta := 0.25 * f64(p + 1)
		sum: f64 = 0
		for k in 0 ..< TAPS {
			x := f64(k) - f64(HALF) + delta
			sinc := math.sin(math.PI * x) / (math.PI * x)
			u := (x + f64(HALF)) / f64(TAPS)
			w := 0.5 * (1.0 - math.cos(2.0 * math.PI * u))
			coeffs[p][k] = sinc * w
			sum += coeffs[p][k]
		}
		for k in 0 ..< TAPS {coeffs[p][k] /= sum}
	}
	for i in HALF ..< len(buf) - HALF {
		for p in 0 ..< 3 {
			acc_l, acc_r: f64 = 0, 0
			for k in 0 ..< TAPS {
				s := buf[i + HALF - k]
				w := coeffs[p][k]
				acc_l += f64(s.x) * w
				acc_r += f64(s.y) * w
			}
			peak = max(peak, abs(acc_l), abs(acc_r))
		}
	}
	return peak
}

@(test)
limiter_impulses_latency_ceiling_and_rates :: proc(t: ^testing.T) {
	lim := new(dsp.Limiter)
	defer free(lim)

	// Invalid rates rejected.
	testing.expect(t, !dsp.limiter_init(nil, 48000, dsp.limiter_default_config()))
	testing.expect(t, !dsp.limiter_init(lim, 7999, dsp.limiter_default_config()))
	testing.expect(t, !dsp.limiter_init(lim, 192001, dsp.limiter_default_config()))

	for rate in ([]int{8000, 44100, 48000, 96000, 192000}) {
		cfg := dsp.Limiter_Config {
			ceiling_db   = -1.0,
			drive_db     = 0.0,
			release_ms   = 50.0,
			lookahead_ms = 4.0,
			true_peak    = false,
		}
		if !testing.expect(t, dsp.limiter_init(lim, rate, cfg)) {return}
		lat := dsp.limiter_latency(lim)
		// Fixed bounded latency ~4 ms (3..5 ms target).
		la_ms := f64(lat) * 1000.0 / f64(rate)
		testing.expectf(t, la_ms >= 3.5 && la_ms <= 4.5, "rate=%d la_ms=%f", rate, la_ms)

		ceil := f32(db_to_lin(-1.0))
		n := lat + rate / 5 + 32
		buf := make([][2]f32, n)
		defer delete(buf)
		// +12 dBFS (4.0) single-sample impulse at frame 10.
		imp_in := 10
		buf[imp_in] = {4.0, -4.0}

		meter: dsp.Limiter_Meter
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			meter = dsp.limiter_process(lim, buf)
		}

		// Strict brickwall ceiling: zero overshoot.
		testing.expectf(
			t,
			meter.output_peak <= ceil,
			"rate=%d peak %f > ceil %f",
			rate,
			meter.output_peak,
			ceil,
		)
		// Impulse exits at exact latency (imp_in + lat) right at ceiling (not over-attenuated).
		imp_out := imp_in + lat
		testing.expectf(
			t,
			abs(buf[imp_out].x - ceil) < 1e-4 && abs(buf[imp_out].y + ceil) < 1e-4,
			"rate=%d imp_out=(%f,%f) ceil=%f",
			rate,
			buf[imp_out].x,
			buf[imp_out].y,
			ceil,
		)
		// All non-impulse samples remain exact zero (no ringing in sample-peak mode).
		for s, i in buf {
			if i != imp_out {
				if !testing.expect(t, s.x == 0 && s.y == 0) {return}
			}
		}
		// Accurate peak gain reduction reporting: expected 20*log10(ceil / 4.0) ≈ -13.04 dB.
		want_gr := 20.0 * math.log10(f64(ceil) / 4.0)
		testing.expectf(
			t,
			abs(f64(meter.gain_reduction_db) - want_gr) < 0.05,
			"rate=%d gr=%f want=%f",
			rate,
			meter.gain_reduction_db,
			want_gr,
		)
	}
}

@(test)
limiter_abrupt_step_sine_thd_and_stereo_image :: proc(t: ^testing.T) {
	lim := new(dsp.Limiter)
	defer free(lim)

	rate := 48000
	cfg := dsp.Limiter_Config {
		ceiling_db   = -0.5,
		drive_db     = 6.0, // +6 dB drive pushes 0 dBFS sine to +6 dBFS
		release_ms   = 80.0,
		lookahead_ms = 4.0,
		true_peak    = false,
	}
	testing.expect(t, dsp.limiter_init(lim, rate, cfg))
	lat := dsp.limiter_latency(lim)
	ceil := f32(db_to_lin(-0.5))

	// 1) Abrupt +36 dB level step: -24 dBFS -> 0 dBFS (+6 dB driven = +6 dBFS) -> silence.
	n_step := 48000
	step_buf := make([][2]f32, n_step)
	defer delete(step_buf)
	for i in 0 ..< n_step {
		amp: f32 = 0.0625 // -24 dBFS
		if i >= 4800 && i < 24000 {amp = 1.0}
		if i >= 24000 {amp = 0.0}
		s := amp * f32(math.sin(2.0 * math.PI * 1000.0 * f64(i) / f64(rate)))
		step_buf[i] = {s, s}
	}
	m_step := dsp.limiter_process(lim, step_buf)
	testing.expectf(
		t,
		m_step.output_peak <= ceil,
		"step overshoot: %f > %f",
		m_step.output_peak,
		ceil,
	)
	// Verify every sample strictly <= ceiling and no huge discontinuities across step entry.
	for s in step_buf {
		if !testing.expect(t, abs(s.x) <= ceil && abs(s.y) <= ceil) {return}
	}

	// 2) Full-scale 1 kHz sine driven +6 dB over ceiling: measure steady-state THD!
	// Wait past lookahead + settle, measure 1024 exact cycles (or 4800 samples = 100 exact cycles).
	dsp.limiter_reset(lim)
	sine_len := 14400
	sine_buf := make([][2]f32, sine_len)
	defer delete(sine_buf)
	for i in 0 ..< sine_len {
		s := f32(math.sin(2.0 * math.PI * 1000.0 * f64(i) / f64(rate)))
		sine_buf[i] = {s, s}
	}
	m_sine := dsp.limiter_process(lim, sine_buf)
	testing.expect(t, m_sine.output_peak <= ceil)

	// DFT over 4800 steady-state samples (100 exact cycles of 1 kHz at 48 kHz).
	win := sine_buf[4800:9600]
	harm_mag := proc(samples: [][2]f32, cycles: int) -> f64 {
		re, im: f64 = 0, 0
		n := len(samples)
		for s, i in samples {
			ang := 2.0 * math.PI * f64(cycles * i) / f64(n)
			re += f64(s.x) * math.cos(ang)
			im -= f64(s.x) * math.sin(ang)
		}
		return math.sqrt(re * re + im * im) * 2.0 / f64(n)
	}
	fund := harm_mag(win, 100)
	harm_pow: f64 = 0
	for h in 2 ..= 9 {
		m := harm_mag(win, 100 * h)
		harm_pow += m * m
	}
	thd_db := 20.0 * math.log10(max(math.sqrt(harm_pow) / max(fund, 1e-12), 1e-12))
	// Fundamental sits cleanly right at ceiling; THD on steady 1 kHz is ultra-low (<-90 dB).
	testing.expectf(t, abs(fund - f64(ceil)) < 0.005, "fund=%f ceil=%f", fund, ceil)
	testing.expectf(t, thd_db < -90.0, "1 kHz sine THD too high: %f dB", thd_db)

	// 3) Stereo image preservation: 4:1 asymmetric L/R signal maintains exact 4:1 ratio everywhere.
	dsp.limiter_reset(lim)
	dual := make([][2]f32, 4800)
	defer delete(dual)
	for i in 0 ..< len(dual) {
		v := f32(math.sin(2.0 * math.PI * 440.0 * f64(i) / f64(rate)))
		dual[i] = {v, 0.25 * v}
	}
	m_dual := dsp.limiter_process(lim, dual)
	testing.expect(t, m_dual.output_peak <= ceil)
	testing.expect(t, m_dual.gain_reduction_db < -5.0)
	for i in lat ..< len(dual) {
		if abs(dual[i].y) > 1e-3 {
			ratio := dual[i].x / dual[i].y
			if !testing.expectf(t, abs(ratio - 4.0) < 1e-4, "stereo ratio drifted: %f", ratio) {
				return
			}
		}
	}
}

@(test)
limiter_block_equivalence_tail_flush_and_release_timing :: proc(t: ^testing.T) {
	lim_a := new(dsp.Limiter)
	lim_b := new(dsp.Limiter)
	defer free(lim_a)
	defer free(lim_b)

	rate := 48000
	cfg := dsp.Limiter_Config {
		ceiling_db   = -1.0,
		drive_db     = 3.0,
		release_ms   = 60.0,
		lookahead_ms = 4.0,
		true_peak    = false,
	}
	testing.expect(t, dsp.limiter_init(lim_a, rate, cfg))
	testing.expect(t, dsp.limiter_init(lim_b, rate, cfg))
	lat := dsp.limiter_latency(lim_a)

	// Mixed test workload: silence, impulse, quiet sine, loud burst, tail silence.
	total := 16000
	ref := make([][2]f32, total)
	chunked := make([][2]f32, total)
	defer delete(ref)
	defer delete(chunked)
	for i in 0 ..< total {
		s: [2]f32
		if i == 100 {
			s = {2.5, -1.2}
		} else if i >= 600 && i < 3600 {
			v := f32(math.sin(2.0 * math.PI * 330.0 * f64(i) / f64(rate)))
			s = {1.8 * v, 0.9 * v}
		} else if i >= 6000 && i < 7000 {
			v := f32(math.sin(2.0 * math.PI * 100.0 * f64(i) / f64(rate)))
			s = {0.4 * v, 1.4 * v}
		}
		ref[i] = s
		chunked[i] = s
	}

	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		_ = dsp.limiter_process(lim_a, ref)
		// Include zero-length block and irregular block sizes.
		_ = dsp.limiter_process(lim_b, chunked[:0])
		for i := 0; i < total; {
			n := min(1 + (i * 32771) % 257, total - i)
			_ = dsp.limiter_process(lim_b, chunked[i:i + n])
			i += n
		}
	}
	// Bit-exact block-size invariance.
	testing.expect(t, slice.equal(ref, chunked))
	testing.expect_value(t, lim_a.current_gain, lim_b.current_gain)

	// Tail flush: feed a known marker at the end of a block, flush exact latency zeros -> exits intact.
	dsp.limiter_reset(lim_a)
	burst := make([][2]f32, 64)
	defer delete(burst)
	burst[63] = {0.5, -0.25} // below ceiling after +3 dB drive (~0.707 < 0.891)
	_ = dsp.limiter_process(lim_a, burst)
	tail := make([][2]f32, lat + 16)
	defer delete(tail)
	_ = dsp.limiter_process(lim_a, tail)
	want_l := f32(0.5 * db_to_lin(3.0))
	want_r := f32(-0.25 * db_to_lin(3.0))
	testing.expect(t, abs(tail[lat - 1].x - want_l) < 1e-5 && abs(tail[lat - 1].y - want_r) < 1e-5)
	for s in tail[lat:] {
		if !testing.expect(t, s.x == 0 && s.y == 0) {return}
	}

	// Release timing verification: after a +12 dB burst ends, verify gain recovers ~63.2%
	// after 1*release_ms and >98% after 5*release_ms.
	for rel_ms in ([]f32{20.0, 100.0}) {
		rcfg := dsp.Limiter_Config {
			ceiling_db   = 0.0,
			drive_db     = 0.0,
			release_ms   = rel_ms,
			lookahead_ms = 4.0,
		}
		testing.expect(t, dsp.limiter_init(lim_a, rate, rcfg))
		// Saturate hold + smoother with constant 4.0 (+12 dB, target gain = 0.25).
		hold_buf := make([][2]f32, lat * 3)
		for &s in hold_buf {s = {4.0, 4.0}}
		_ = dsp.limiter_process(lim_a, hold_buf)
		delete(hold_buf)
		testing.expect(t, abs(lim_a.current_gain - 0.25) < 1e-3)

		// Pass hold_len frames of silence to let the hold window clear, then 1*release_ms.
		tau_frames := int(math.round(f64(rate) * f64(rel_ms) / 1000.0))
		one_tau := make([][2]f32, lat + tau_frames)
		_ = dsp.limiter_process(lim_a, one_tau)
		delete(one_tau)
		// Gain should have recovered from 0.25 toward 1.0 by ~63.2% (0.25 + 0.75 * 0.632 ≈ 0.724).
		testing.expectf(
			t,
			lim_a.current_gain > 0.62 && lim_a.current_gain < 0.82,
			"rel_ms=%f gain@1tau=%f",
			rel_ms,
			lim_a.current_gain,
		)

		four_tau := make([][2]f32, 4 * tau_frames + lat)
		_ = dsp.limiter_process(lim_a, four_tau)
		delete(four_tau)
		testing.expectf(
			t,
			lim_a.current_gain > 0.985,
			"rel_ms=%f gain@5tau=%f",
			rel_ms,
			lim_a.current_gain,
		)
	}
}

@(test)
limiter_param_changes_nans_denormals_and_true_peak_4x :: proc(t: ^testing.T) {
	lim := new(dsp.Limiter)
	defer free(lim)

	rate := 48000
	cfg := dsp.limiter_default_config()
	testing.expect(t, dsp.limiter_init(lim, rate, cfg))
	lat0 := dsp.limiter_latency(lim)

	// 1) NaN, +-Inf, and denormal injection: zero NaN/Inf/denormal outputs and clean recovery.
	dirty := make([][2]f32, 1024)
	defer delete(dirty)
	nan := math.nan_f32()
	inf := math.inf_f32(1)
	denorm := transmute(f32)u32(1) // smallest subnormal ~1.4e-45
	dirty[0] = {nan, -nan}
	dirty[1] = {inf, -inf}
	dirty[2] = {denorm, -denorm}
	for i in 10 ..< 1024 {
		v := 0.5 * f32(math.sin(2.0 * math.PI * 1000.0 * f64(i) / f64(rate)))
		dirty[i] = {v, v}
	}
	_ = dsp.limiter_process(lim, dirty)
	for s in dirty {
		if !testing.expect(t, is_finite_f32(s.x) && is_finite_f32(s.y)) {return}
		if !testing.expect(t, !is_denormal_f32(s.x) && !is_denormal_f32(s.y)) {return}
	}
	// Audio after NaN/Inf recovers cleanly (non-zero sine at end of buffer).
	tail_peak: f32 = 0
	for s in dirty[600:] {tail_peak = max(tail_peak, abs(s.x))}
	testing.expect(t, tail_peak > 0.4)

	// 2) Live parameter updates (drive, ceiling, release, including NaN params):
	// latency stays invariant, output transitions smoothly and honors new lower ceiling.
	dsp.limiter_reset(lim)
	seg := make([][2]f32, 2400)
	defer delete(seg)
	for pass in 0 ..< 3 {
		for i in 0 ..< len(seg) {
			v := 0.8 * f32(math.sin(2.0 * math.PI * 500.0 * f64(pass * len(seg) + i) / f64(rate)))
			seg[i] = {v, v}
		}
		if pass == 1 {
			cfg.drive_db = 9.0
			cfg.ceiling_db = -6.0
			cfg.release_ms = 30.0
			dsp.limiter_update(lim, cfg)
			testing.expect_value(t, dsp.limiter_latency(lim), lat0)
		} else if pass == 2 {
			// Malformed NaN config values are clamped safely.
			dsp.limiter_update(
				lim,
				dsp.Limiter_Config{ceiling_db = nan, drive_db = inf, release_ms = -5},
			)
		}
		_ = dsp.limiter_process(lim, seg)
		for s in seg {
			if !testing.expect(t, is_finite_f32(s.x) && is_finite_f32(s.y)) {return}
		}
		if pass == 1 {
			// Include every already queued sample under the new ceiling.
			ceil6 := f32(db_to_lin(-6.0))
			for s in seg {
				if !testing.expectf(
					t,
					abs(s.x) <= ceil6 + 1e-4,
					"post-update peak %f > %f",
					abs(s.x),
					ceil6,
				) {return}
			}
		}
	}

	// 3) Independent 4x intersample true-peak validation on worst-case fs/4 (+3.01 dB ISP) sine!
	// Sample peak of sin(pi/2 * n + pi/4) is 0.7071; scaled by sqrt(2) -> sample peak = 1.0,
	// true intersample peak = sqrt(2) ≈ 1.4142 (+3.01 dBFS)!
	n_isp := 4800
	isp_sp := make([][2]f32, n_isp)
	isp_tp := make([][2]f32, n_isp)
	defer delete(isp_sp)
	defer delete(isp_tp)
	for i in 0 ..< n_isp {
		v := f32(math.SQRT_TWO * math.sin(0.5 * math.PI * f64(i) + 0.25 * math.PI))
		isp_sp[i] = {v, v}
		isp_tp[i] = {v, v}
	}

	ceil_tp := db_to_lin(-1.0)
	sp_cfg := dsp.Limiter_Config {
		ceiling_db   = -1.0,
		drive_db     = 0.0,
		release_ms   = 60.0,
		lookahead_ms = 4.0,
		true_peak    = false,
	}
	tp_cfg := sp_cfg
	tp_cfg.true_peak = true

	testing.expect(t, dsp.limiter_init(lim, rate, sp_cfg))
	m_sp := dsp.limiter_process(lim, isp_sp)
	testing.expect(t, f64(m_sp.output_peak) <= ceil_tp)
	// Confirm sample-peak mode honestly leaves >+2 dB intersample overshoot above ceiling.
	sp_4x := independent_true_peak_4x(isp_sp[1000:4000])
	testing.expect(t, sp_4x > ceil_tp * 1.3)

	// True-peak mode catches the +3.01 dB intersample peak and holds independent 4x ISP <= ceiling!
	testing.expect(t, dsp.limiter_init(lim, rate, tp_cfg))
	testing.expect_value(t, dsp.limiter_latency(lim), lat0 + dsp.LIM_TP_DELAY)
	m_tp := dsp.limiter_process(lim, isp_tp)
	testing.expect(t, f64(m_tp.output_peak) <= ceil_tp)
	tp_4x := independent_true_peak_4x(isp_tp[1000:4000])
	testing.expectf(
		t,
		tp_4x <= ceil_tp * 1.005,
		"independent 4x true peak %f exceeded ceiling %f",
		tp_4x,
		ceil_tp,
	)
	// Verify true-peak mode applied ~3 dB more attenuation than sample-peak mode.
	testing.expect(t, m_tp.gain_reduction_db < m_sp.gain_reduction_db - 2.5)
}

@(test)
limiter_queued_ceiling_automation :: proc(t: ^testing.T) {
	lim := new(dsp.Limiter)
	defer free(lim)
	for rate in ([?]int{8000, 48000, 192000}) {
		for tp in ([2]bool{false, true}) {
			cfg := dsp.Limiter_Config {
				lookahead_ms = 5,
				true_peak    = tp,
				release_ms   = 5,
			}
			testing.expect(t, dsp.limiter_init(lim, rate, cfg))
			latency := dsp.limiter_latency(lim)
			buf := make([][2]f32, latency * 3)
			defer delete(buf)
			// Put high samples at both ends of the delay line. Every detector
			// target before the update is unity in sample-peak mode.
			for &f in buf {f = {0.95, -0.475}}
			dsp.limiter_process(lim, buf)
			for db in ([?]f32{-12, -18, -24}) {
				cfg.ceiling_db = db
				ceiling := f32(db_to_lin(f64(db)))
				for &f in buf {f = {0.95, -0.475}}
				{
					context.allocator, context.temp_allocator =
						mem.panic_allocator(), mem.panic_allocator()
					dsp.limiter_update(lim, cfg)
					dsp.limiter_process(lim, buf[:1])
					dsp.limiter_process(lim, buf[1:])
				}
				for s, i in buf {
					if !testing.expectf(
						t,
						s.x <= ceiling && s.x >= ceiling * 0.97 && s.y == -0.5 * s.x,
						"rate %d TP=%v ceiling %f frame %d output %v",
						rate,
						tp,
						ceiling,
						i,
						s,
					) {return}
				}
			}
		}
	}
}

@(test)
limiter_high_band_bursts_and_short_lookahead :: proc(t: ^testing.T) {
	lim := new(dsp.Limiter)
	defer free(lim)
	cfg := dsp.Limiter_Config {
		ceiling_db   = -1,
		true_peak    = true,
		lookahead_ms = 1,
		release_ms   = 5,
	}
	ceiling := db_to_lin(-1)
	buf := make([][2]f32, 12000)
	defer delete(buf)
	chunks := make([][2]f32, len(buf))
	defer delete(chunks)
	for rate in ([?]int{8000, 48000, 192000}) {
		for frequency in ([?]f64{0.25, 0.375, 0.4, 0.42, 0.44}) {
			testing.expect(t, dsp.limiter_init(lim, rate, cfg))
			for &s, i in buf {
				// Short packets alternate with sustained tones and quiet gaps.
				x := i % 1000
				a := 2.2 if x < 500 || x >= 699 && x <= 702 || x == 812 else 0.0
				if i > len(buf) - 1500 {a = 0}
				left := f32(a * math.cos(math.TAU * f64(i) * frequency + 0.31))
				right := f32(a * math.sin(math.TAU * f64(i) * frequency + 0.17))
				s = {left, right}
			}
			copy(chunks, buf)
			dsp.limiter_process(lim, buf)
			dsp.limiter_reset(lim)
			for pos := 0; pos < len(chunks); {
				end := min(pos + 1 + pos % 257, len(chunks))
				dsp.limiter_process(lim, chunks[pos:end])
				pos = end
			}
			testing.expect(t, slice.equal(buf, chunks))
			measured := independent_true_peak_4x(buf)
			testing.expectf(
				t,
				measured <= ceiling * 1.005 && measured > ceiling * 0.8,
				"rate %d frequency %.3f Fs peak %.6f ceiling %.6f",
				rate,
				frequency,
				measured,
				ceiling,
			)
		}
	}
}

@(test)
limiter_scalar_benchmark :: proc(t: ^testing.T) {
	lim := new(dsp.Limiter)
	defer free(lim)

	rate := 48000
	block := make([][2]f32, 256)
	defer delete(block)
	for i in 0 ..< len(block) {
		v := 1.4 * f32(math.sin(2.0 * math.PI * 440.0 * f64(i) / f64(rate)))
		block[i] = {v, 0.7 * v}
	}
	work := make([][2]f32, 256)
	defer delete(work)

	for tp in ([2]bool{false, true}) {
		cfg := dsp.Limiter_Config {
			ceiling_db   = -0.3,
			drive_db     = 4.0,
			release_ms   = 80.0,
			lookahead_ms = 4.0,
			true_peak    = tp,
		}
		testing.expect(t, dsp.limiter_init(lim, rate, cfg))
		blocks :: 4000 // ~1.024M stereo frames (~21.3 s at 48 kHz)
		start := time.tick_now()
		sink: f32 = 0
		for _ in 0 ..< blocks {
			copy(work, block)
			m := dsp.limiter_process(lim, work)
			sink += m.output_peak
		}
		elapsed := time.tick_since(start)
		frames := f64(blocks * len(block))
		ns_per_frame := f64(time.duration_nanoseconds(elapsed)) / frames
		rt_x := (frames / f64(rate)) / time.duration_seconds(elapsed)
		testing.expect(t, sink > 0)
		fmt.printf(
			"[bench] limiter true_peak=%v: %.1f ns/frame (%.0fx realtime @ 48kHz, 256-frame blocks)\n",
			tp,
			ns_per_frame,
			rt_x,
		)
	}
}

@(test)
limiter_long_release_at_max_rate_returns_to_unity :: proc(t: ^testing.T) {
	cfg := dsp.limiter_default_config()
	cfg.release_ms = 2000
	cfg.ceiling_db = 0
	l: dsp.Limiter
	if !testing.expect(t, dsp.limiter_init(&l, 192000, cfg)) {return}
	block: [1024][2]f32
	block[0] = {2, 2}
	dsp.limiter_process(&l, block[:])
	testing.expect(t, l.current_gain < 0.51)
	// 3,000 blocks is eight release constants. A single-precision
	// recurrence can stall indefinitely at a gain below 0.99.
	for _ in 0 ..< 3000 {
		block = {}
		dsp.limiter_process(&l, block[:])
	}
	testing.expectf(
		t,
		l.current_gain > 0.9998 && l.current_gain < 0.9999,
		"gain %.9f",
		l.current_gain,
	)
}
