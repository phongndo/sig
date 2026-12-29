package analysis_tests

import "../../src/analysis"
import "core:math"
import "core:testing"

@(private = "file")
is_finite_f64 :: proc(x: f64) -> bool {
	return !math.is_nan(x) && !math.is_inf(x)
}

// Smooth Hann-tapered flat-top envelope on [0, n): ramps over `edge` frames at
// each end and stays exactly 1.0 in [edge, n - edge - 1].
@(private = "file")
taper_window :: proc(t: f64, n, edge: int) -> f64 {
	if t <= 0.0 || t >= f64(n - 1) {
		return 0.0
	}
	fe := f64(edge)
	if t < fe {
		return 0.5 * (1.0 - math.cos(math.PI * t / fe))
	}
	rem := f64(n - 1) - t
	if rem < fe {
		return 0.5 * (1.0 - math.cos(math.PI * rem / fe))
	}
	return 1.0
}

// Independent continuous-time tapered cosine evaluated at arbitrary real time t.
@(private = "file")
tapered_cosine :: proc(t, freq, peak_time, amp: f64, n, edge: int) -> f64 {
	return amp * taper_window(t, n, edge) * math.cos(math.TAU * freq * (t - peak_time))
}

// Independent high-precision peak of a tapered cosine via dense 256x analytical evaluation.
@(private = "file")
reference_cosine_peak :: proc(freq, peak_time, amp: f64, n, edge: int) -> f64 {
	best := 0.0
	steps :: 256
	inv_steps := 1.0 / f64(steps)
	for i in 0 ..< (n - 1) * steps + 1 {
		t := f64(i) * inv_steps
		v := math.abs(tapered_cosine(t, freq, peak_time, amp, n, edge))
		if v > best {
			best = v
		}
	}
	return best
}

// Independent scalar Kaiser-windowed sinc reference for analytical kernel checks.
@(private = "file")
ref_kaiser_sinc :: proc(tau: f64, half_taps: int, beta: f64) -> f64 {
	i0 :: proc(x: f64) -> f64 {
		t := 0.25 * x * x
		s := 1.0
		term := 1.0
		for m in 1 ..= 64 {
			term *= t / f64(m * m)
			s += term
			if term <= s * 1e-16 {break}
		}
		return s
	}
	u := tau / f64(half_taps)
	if u * u >= 1.0 {return 0.0}
	w := i0(beta * math.sqrt(1.0 - u * u)) / i0(beta)
	if tau == 0.0 {return w}
	px := math.PI * tau
	return (math.sin(px) / px) * w
}

@(test)
true_peak_kernel_invariants :: proc(t: ^testing.T) {
	kernel: analysis.True_Peak_Kernel
	testing.expect(t, !kernel.ready)

	meter: analysis.True_Peak_Meter
	testing.expect(t, !analysis.true_peak_init(&meter, &kernel))
	testing.expect(t, !analysis.true_peak_init(&meter, nil))
	testing.expect(t, !analysis.true_peak_init(nil, &kernel))

	analysis.true_peak_kernel_init(&kernel)
	testing.expect(t, kernel.ready)
	testing.expect(t, analysis.true_peak_init(&meter, &kernel))

	// Exact unit DC gain for every fractional phase.
	for p in 0 ..< analysis.TRUE_PEAK_OVERSAMPLE - 1 {
		sum := 0.0
		for c in kernel.taps[p] {
			testing.expect(t, is_finite_f64(c))
			sum += c
		}
		testing.expect(t, math.abs(sum - 1.0) < 1e-14)
	}

	// Symmetry: phase 2 is self-symmetric; phase 1 and phase 3 are exact mirrors.
	for j in 0 ..< analysis.TRUE_PEAK_TAPS {
		rev := analysis.TRUE_PEAK_TAPS - 1 - j
		testing.expect(t, math.abs(kernel.taps[1][j] - kernel.taps[1][rev]) < 1e-15)
		testing.expect(t, math.abs(kernel.taps[0][j] - kernel.taps[2][rev]) < 1e-15)
	}
}

@(test)
true_peak_silence_empty_and_lifecycle :: proc(t: ^testing.T) {
	kernel: analysis.True_Peak_Kernel
	analysis.true_peak_kernel_init(&kernel)

	// Empty stream.
	empty := analysis.true_peak_analyze(&kernel, nil)
	testing.expect_value(t, empty.count, 0)
	testing.expect_value(t, empty.analyzed, 0)
	testing.expect_value(t, empty.latency, analysis.TRUE_PEAK_LATENCY)
	testing.expect_value(t, empty.invalid, 0)
	testing.expect_value(t, empty.flushed, true)
	testing.expect_value(t, empty.sample_peak, 0.0)
	testing.expect_value(t, empty.peak, 0.0)
	testing.expect_value(t, empty.location.frame, 0)
	testing.expect_value(t, empty.location.phase, 0)
	testing.expect_value(t, empty.channel, 0)

	// Silent buffer.
	silence: [256][2]f32
	rep := analysis.true_peak_analyze(&kernel, silence[:])
	testing.expect_value(t, rep.count, len(silence))
	testing.expect_value(t, rep.analyzed, len(silence))
	testing.expect_value(t, rep.invalid, 0)
	testing.expect_value(t, rep.flushed, true)
	testing.expect_value(t, rep.sample_peak, 0.0)
	testing.expect_value(t, rep.peak, 0.0)
	testing.expect_value(t, rep.location.frame, 0)
	testing.expect_value(t, rep.location.phase, 0)
	testing.expect_value(t, rep.channel, 0)

	// Flush idempotency, post-flush append ignored, and reset reuse.
	meter: analysis.True_Peak_Meter
	testing.expect(t, analysis.true_peak_init(&meter, &kernel))
	one := [1][2]f32{{0.5, 0.0}}
	analysis.true_peak_append(&meter, one[:])
	first := analysis.true_peak_flush(&meter)
	second := analysis.true_peak_flush(&meter)
	testing.expect_value(t, first, second)
	testing.expect_value(t, first.peak, 0.5)

	loud := [1][2]f32{{0.95, 0.95}}
	analysis.true_peak_append(&meter, loud[:])
	testing.expect_value(t, analysis.true_peak_report(&meter), first)

	analysis.true_peak_reset(&meter)
	analysis.true_peak_append(&meter, loud[:])
	reused := analysis.true_peak_flush(&meter)
	testing.expect_value(t, reused.count, 1)
	testing.expect_value(t, reused.analyzed, 1)
	testing.expect(t, math.abs(reused.peak - f64(f32(0.95))) < 1e-12)
	testing.expect_value(t, reused.channel, 0)
}

@(test)
true_peak_impulse_exact_integer_and_two_sample :: proc(t: ^testing.T) {
	kernel: analysis.True_Peak_Kernel
	analysis.true_peak_kernel_init(&kernel)

	// Single impulse at start, middle, and final frame on L and R (positive and negative).
	buf: [128][2]f32
	cases := [?]struct {
		frame: int,
		ch:    int,
		amp:   f32,
	}{{0, 0, 1.0}, {64, 0, 0.875}, {127, 0, -0.75}, {0, 1, -0.625}, {53, 1, 1.0}, {127, 1, 0.5}}

	for c in cases {
		buf = {}
		buf[c.frame][c.ch] = c.amp
		rep := analysis.true_peak_analyze(&kernel, buf[:])
		want := math.abs(f64(c.amp))
		testing.expect_value(t, rep.count, len(buf))
		testing.expect_value(t, rep.analyzed, len(buf))
		testing.expect_value(t, rep.sample_peak, want)
		testing.expect_value(t, rep.peak, want)
		testing.expect_value(t, rep.location.frame, c.frame)
		testing.expect_value(t, rep.location.phase, 0)
		testing.expect_value(t, rep.channel, c.ch)
		testing.expect_value(t, rep.channel_peak[c.ch], want)
		testing.expect_value(t, rep.channel_peak[1 - c.ch], 0.0)
	}

	// Single-frame buffer N = 1.
	single := [1][2]f32{{-0.25, 0.75}}
	srep := analysis.true_peak_analyze(&kernel, single[:])
	testing.expect_value(t, srep.count, 1)
	testing.expect_value(t, srep.analyzed, 1)
	testing.expect_value(t, srep.sample_peak, 0.75)
	testing.expect_value(t, srep.peak, 0.75)
	testing.expect_value(t, srep.location.frame, 0)
	testing.expect_value(t, srep.location.phase, 0)
	testing.expect_value(t, srep.channel, 1)

	// Two-sample [1, 1] impulse creates an inter-sample peak at phase 2 (t = k + 0.5).
	// Compute independent analytical reference for phase-2 normalized sum of two adjacent unit samples.
	phase2_sum := 0.0
	for j in 0 ..< analysis.TRUE_PEAK_TAPS {
		tau := f64(analysis.TRUE_PEAK_HALF_TAPS - 1 - j) + 0.5
		phase2_sum += ref_kaiser_sinc(
			tau,
			analysis.TRUE_PEAK_HALF_TAPS,
			analysis.TRUE_PEAK_KAISER_BETA,
		)
	}
	want_two_peak :=
		2.0 *
		ref_kaiser_sinc(0.5, analysis.TRUE_PEAK_HALF_TAPS, analysis.TRUE_PEAK_KAISER_BETA) /
		phase2_sum

	for pos in ([3]int{0, 64, len(buf) - 2}) {
		buf = {}
		buf[pos][0] = 1.0
		buf[pos + 1][0] = 1.0
		rep := analysis.true_peak_analyze(&kernel, buf[:])
		testing.expect_value(t, rep.sample_peak, 1.0)
		testing.expect(t, rep.peak > 1.27)
		testing.expect(t, math.abs(rep.peak - want_two_peak) < 1e-12)
		testing.expect_value(t, rep.location.frame, pos)
		testing.expect_value(t, rep.location.phase, 2)
		testing.expect_value(t, rep.channel, 0)
	}

	// Negative inter-sample trough [-1, -1] reports positive linear magnitude.
	buf = {}
	buf[40][1] = -1.0
	buf[41][1] = -1.0
	neg_rep := analysis.true_peak_analyze(&kernel, buf[:])
	testing.expect_value(t, neg_rep.sample_peak, 1.0)
	testing.expect(t, math.abs(neg_rep.peak - want_two_peak) < 1e-12)
	testing.expect_value(t, neg_rep.location.frame, 40)
	testing.expect_value(t, neg_rep.location.phase, 2)
	testing.expect_value(t, neg_rep.channel, 1)

	// Smoothly tapered (C^3) DC plateau preserves unity gain to < 1e-4 (< 0.001 dB).
	dc_buf: [256][2]f32
	for i in 0 ..< len(dc_buf) {
		s := taper_window(f64(i), len(dc_buf), 64)
		w := s * s * (3.0 - 2.0 * s)
		v := f32(0.75 * w)
		dc_buf[i] = {v, -v}
	}
	dc_rep := analysis.true_peak_analyze(&kernel, dc_buf[:])
	testing.expect_value(t, dc_rep.sample_peak, 0.75)
	testing.expectf(
		t,
		dc_rep.peak >= 0.75 && math.abs(dc_rep.peak - 0.75) < 1e-4,
		"expected tapered DC peak near 0.75, got %.9f",
		dc_rep.peak,
	)
}

@(test)
true_peak_sample_vs_intersample_all_phases :: proc(t: ^testing.T) {
	kernel: analysis.True_Peak_Kernel
	analysis.true_peak_kernel_init(&kernel)

	// Procedural fs/4 cosine tapered smoothly over 64 frames at each end so edges
	// do not ring. Shift peak_time across all 4 sub-sample phases (0, 1, 2, 3).
	N :: 512
	EDGE :: 64
	buf: [N][2]f32

	phase_cases := [?]struct {
		phase:       int,
		want_sample: f64,
	} {
		{0, 1.0},
		{1, math.cos(math.PI / 8.0)},
		{2, math.SQRT_TWO * 0.5},
		{3, math.cos(math.PI / 8.0)},
	}

	for pc in phase_cases {
		peak_time := 256.0 + f64(pc.phase) * 0.25
		for i in 0 ..< N {
			v := f32(tapered_cosine(f64(i), 0.25, peak_time, 1.0, N, EDGE))
			buf[i] = {v, 0}
		}
		rep := analysis.true_peak_analyze(&kernel, buf[:])
		testing.expect(t, math.abs(rep.sample_peak - pc.want_sample) < 1e-5)
		testing.expect(t, math.abs(rep.peak - 1.0) < 2e-4)
		testing.expect_value(t, rep.location.phase, pc.phase)
		testing.expect_value(t, rep.channel, 0)
		if pc.phase != 0 {
			testing.expect(t, rep.peak > rep.sample_peak + 0.05)
		}
	}

	// Localized band-limited multi-tone burst centered at t0 = 200.5:
	// Gaussian envelope (sigma = 16 frames) keeps the spectrum inside [0, 0.43*fs]
	// while making t0 = 200.5 the unique global continuous peak (1.20) with all
	// integer samples strictly below 0.85.
	t0 :: 200.5
	sigma :: 16.0
	freqs := [3]f64{0.11, 0.25, 0.37}
	amps := [3]f64{0.4, 0.4, 0.4}
	buf = {}
	for i in 0 ..< N {
		tf := f64(i)
		d := (tf - t0) / sigma
		env := math.exp(-d * d)
		s := 0.0
		for k in 0 ..< 3 {
			s += amps[k] * math.cos(math.TAU * freqs[k] * (tf - t0))
		}
		buf[i] = {0, f32(env * s)}
	}

	// Independent dense continuous reference peak around the burst.
	ref_peak := 0.0
	for step in 0 ..< (N - 1) * 64 + 1 {
		tf := f64(step) / 64.0
		d := (tf - t0) / sigma
		env := math.exp(-d * d)
		s := 0.0
		for k in 0 ..< 3 {
			s += amps[k] * math.cos(math.TAU * freqs[k] * (tf - t0))
		}
		ref_peak = max(ref_peak, math.abs(env * s))
	}

	rep := analysis.true_peak_analyze(&kernel, buf[:])
	testing.expect(t, math.abs(ref_peak - 1.2) < 1e-6)
	testing.expect(t, rep.sample_peak < 0.85)
	testing.expect(t, rep.peak > 1.199)
	testing.expect(t, math.abs(rep.peak - ref_peak) < 5e-4)
	testing.expect_value(t, rep.location.frame, 200)
	testing.expect_value(t, rep.location.phase, 2)
	testing.expect_value(t, rep.channel, 1)
}

@(test)
true_peak_reference_error_envelope_sweep :: proc(t: ^testing.T) {
	kernel: analysis.True_Peak_Kernel
	analysis.true_peak_kernel_init(&kernel)

	N :: 512
	EDGE :: 96
	buf: [N][2]f32

	// Sweep frequencies across the documented passband (0.05..0.43 * fs) and all
	// 16 sub-sample offsets (including worst-case 1/8-sample off-grid peaks).
	freqs := [?]f64{0.05, 0.10, 0.20, 0.25, 0.33, 0.40, 0.43}
	for freq in freqs {
		grid_min_ratio := math.cos((math.PI * 0.25) * freq)
		for sub in 0 ..< 16 {
			peak_time := 256.0 + f64(sub) / 16.0
			for i in 0 ..< N {
				v := f32(tapered_cosine(f64(i), freq, peak_time, 1.0, N, EDGE))
				buf[i] = {v, -v}
			}
			ref := reference_cosine_peak(freq, peak_time, 1.0, N, EDGE)
			rep := analysis.true_peak_analyze(&kernel, buf[:])

			// Over-read bounded by tiny passband ripple (< 0.0006 linear / < 0.005 dB).
			testing.expect(t, rep.peak <= ref + 6e-4)
			// Under-read bounded by theoretical 4x grid bound + small filter margin.
			testing.expect(t, rep.peak >= ref * grid_min_ratio - 1.5e-3)
			// When the peak lands directly on a 4x grid instant, filter accuracy is < 5e-4.
			if sub % 4 == 0 {
				testing.expect(t, math.abs(rep.peak - ref) < 5e-4)
			}
			testing.expect(t, rep.peak >= rep.sample_peak)
		}
	}

	// Near-Nyquist transition band (0.48 * fs): smooth attenuation, no overshoot blow-up.
	for i in 0 ..< N {
		v := f32(tapered_cosine(f64(i), 0.48, 256.5, 1.0, N, EDGE))
		buf[i] = {v, 0}
	}
	nyq_rep := analysis.true_peak_analyze(&kernel, buf[:])
	testing.expect(t, nyq_rep.peak >= nyq_rep.sample_peak)
	testing.expect(t, nyq_rep.peak > 0.5 && nyq_rep.peak <= 1.001)
}

@(test)
true_peak_variable_blocks_bit_exact :: proc(t: ^testing.T) {
	kernel: analysis.True_Peak_Kernel
	analysis.true_peak_kernel_init(&kernel)

	N :: 600
	buf: [N][2]f32
	for i in 0 ..< N {
		tf := f64(i)
		w := taper_window(tf, N, 32)
		l :=
			w *
			(0.55 * math.cos(math.TAU * 0.25 * (tf - 120.5)) +
					0.3 * math.sin(math.TAU * 0.07 * tf))
		r :=
			w *
			(0.65 * math.cos(math.TAU * 0.37 * (tf - 410.25)) -
					0.2 * math.cos(math.TAU * 0.13 * tf))
		buf[i] = {f32(l), f32(r)}
	}
	// Add a sharp inter-sample tail feature and an interior impulse.
	buf[200][0] = -0.92
	buf[N - 4][1] = 0.88
	buf[N - 3][1] = 0.88

	ref := analysis.true_peak_analyze(&kernel, buf[:])

	// 1-frame chunks.
	meter: analysis.True_Peak_Meter
	testing.expect(t, analysis.true_peak_init(&meter, &kernel))
	for i in 0 ..< N {
		analysis.true_peak_append(&meter, buf[i:i + 1])
	}
	one_by_one := analysis.true_peak_flush(&meter)
	testing.expect_value(t, one_by_one, ref)

	// Irregular prime chunks including zero-length slices.
	analysis.true_peak_reset(&meter)
	chunks := [?]int{0, 1, 3, 7, 0, 13, 2, 29, 5, 64, 17, 41, 11, 97}
	pos := 0
	ci := 0
	for pos < N {
		step := chunks[ci % len(chunks)]
		ci += 1
		end := min(N, pos + step)
		analysis.true_peak_append(&meter, buf[pos:end])
		pos = end
	}
	irregular := analysis.true_peak_flush(&meter)
	testing.expect_value(t, irregular, ref)

	// Large fixed blocks (256 frames).
	analysis.true_peak_reset(&meter)
	for base := 0; base < N; base += 256 {
		end := min(N, base + 256)
		analysis.true_peak_append(&meter, buf[base:end])
	}
	blocked := analysis.true_peak_flush(&meter)
	testing.expect_value(t, blocked, ref)
}

@(test)
true_peak_latency_end_flush_and_symmetry :: proc(t: ^testing.T) {
	kernel: analysis.True_Peak_Kernel
	analysis.true_peak_kernel_init(&kernel)

	// Quiet body followed by an inter-sample peak strictly inside the latency tail.
	N :: 128
	buf: [N][2]f32
	for i in 0 ..< N {
		buf[i] = {0.1 * f32(math.sin(math.TAU * 0.05 * f64(i))), 0}
	}
	tail_pos := N - 5
	buf[tail_pos][1] = 0.9
	buf[tail_pos + 1][1] = 0.9

	meter: analysis.True_Peak_Meter
	testing.expect(t, analysis.true_peak_init(&meter, &kernel))
	analysis.true_peak_append(&meter, buf[:])

	before := analysis.true_peak_report(&meter)
	testing.expect_value(t, before.count, N)
	testing.expect_value(t, before.analyzed, N - analysis.TRUE_PEAK_LATENCY)
	testing.expect_value(t, before.latency, analysis.TRUE_PEAK_LATENCY)
	testing.expect_value(t, before.flushed, false)
	testing.expect(t, before.peak >= before.sample_peak)
	// Tail peak has not cleared the lookahead window yet.
	testing.expect(t, before.peak < 0.25)

	after := analysis.true_peak_flush(&meter)
	testing.expect_value(t, after.count, N)
	testing.expect_value(t, after.analyzed, N)
	testing.expect_value(t, after.flushed, true)
	testing.expect(t, after.peak > 1.14)
	testing.expect(t, after.peak > after.sample_peak)
	testing.expect_value(t, after.location.frame, tail_pos)
	testing.expect_value(t, after.location.phase, 2)
	testing.expect_value(t, after.channel, 1)

	// Short buffers around TRUE_PEAK_LATENCY boundary.
	short_lengths := [?]int {
		1,
		2,
		5,
		analysis.TRUE_PEAK_LATENCY - 1,
		analysis.TRUE_PEAK_LATENCY,
		analysis.TRUE_PEAK_LATENCY + 1,
	}
	for n in short_lengths {
		small: [analysis.TRUE_PEAK_LATENCY + 2][2]f32
		small[n - 1][0] = 0.8
		if n >= 2 {
			small[n - 2][0] = 0.8
		}
		analysis.true_peak_reset(&meter)
		analysis.true_peak_append(&meter, small[:n])
		mid := analysis.true_peak_report(&meter)
		testing.expect_value(t, mid.count, n)
		testing.expect_value(t, mid.analyzed, max(0, n - analysis.TRUE_PEAK_LATENCY))
		testing.expect(t, mid.peak >= mid.sample_peak)

		fin := analysis.true_peak_flush(&meter)
		testing.expect_value(t, fin.count, n)
		testing.expect_value(t, fin.analyzed, n)
		testing.expect_value(t, fin.flushed, true)
		if n == 1 {
			testing.expect(t, math.abs(fin.peak - f64(f32(0.8))) < 1e-12)
			testing.expect_value(t, fin.location.frame, 0)
			testing.expect_value(t, fin.location.phase, 0)
		} else {
			testing.expect(t, fin.peak > 1.0)
			testing.expect_value(t, fin.location.frame, n - 2)
			testing.expect_value(t, fin.location.phase, 2)
		}
	}

	// Time-reversal symmetry over [0, N - 1]: reversed signal has identical peak amplitude.
	rev: [N][2]f32
	for i in 0 ..< N {
		rev[i] = buf[N - 1 - i]
	}
	fwd_rep := analysis.true_peak_analyze(&kernel, buf[:])
	rev_rep := analysis.true_peak_analyze(&kernel, rev[:])
	testing.expect(t, math.abs(fwd_rep.sample_peak - rev_rep.sample_peak) < 1e-12)
	testing.expect(t, math.abs(fwd_rep.peak - rev_rep.peak) < 1e-12)
	testing.expect(t, math.abs(fwd_rep.channel_peak[0] - rev_rep.channel_peak[0]) < 1e-12)
	testing.expect(t, math.abs(fwd_rep.channel_peak[1] - rev_rep.channel_peak[1]) < 1e-12)
}

@(test)
true_peak_invalid_samples_and_channel_ties :: proc(t: ^testing.T) {
	kernel: analysis.True_Peak_Kernel
	analysis.true_peak_kernel_init(&kernel)

	nan := math.nan_f32()
	pos_inf := math.inf_f32(1)
	neg_inf := math.inf_f32(-1)

	// Buffer with only non-finite values and zeros -> stays finite at 0, counts every bad sample.
	bad: [64][2]f32
	bad[0] = {nan, 0} // +1
	bad[10] = {0, pos_inf} // +1
	bad[20] = {neg_inf, nan} // +2
	bad[63] = {pos_inf, neg_inf} // +2 -> total 6 invalid samples
	rep := analysis.true_peak_analyze(&kernel, bad[:])
	testing.expect_value(t, rep.count, len(bad))
	testing.expect_value(t, rep.analyzed, len(bad))
	testing.expect_value(t, rep.invalid, 6)
	testing.expect(t, is_finite_f64(rep.sample_peak) && rep.sample_peak == 0.0)
	testing.expect(t, is_finite_f64(rep.peak) && rep.peak == 0.0)

	// Non-finite samples on L do not contaminate valid inter-sample tone on R.
	N :: 256
	mixed: [N][2]f32
	for i in 0 ..< N {
		r := f32(tapered_cosine(f64(i), 0.25, 128.5, 0.8, N, 48))
		mixed[i] = {0, r}
	}
	mixed[127][0] = nan
	mixed[128][0] = pos_inf
	mixed[129][0] = neg_inf
	mrep := analysis.true_peak_analyze(&kernel, mixed[:])
	testing.expect_value(t, mrep.invalid, 3)
	testing.expect(t, is_finite_f64(mrep.peak))
	testing.expect(t, math.abs(mrep.peak - 0.8) < 2e-4)
	testing.expect_value(t, mrep.channel, 1)
	testing.expect_value(t, mrep.location.phase, 2)
	testing.expect_value(t, mrep.channel_peak[0], 0.0)

	// Deterministic tie-breaking: identical L/R peaks choose L (channel 0);
	// repeated identical peaks choose earliest frame.
	tie: [64][2]f32
	tie[15] = {0.6, 0.6}
	tie[30] = {0.6, 0.6}
	trep := analysis.true_peak_analyze(&kernel, tie[:])
	testing.expect_value(t, trep.channel, 0)
	testing.expect_value(t, trep.location.frame, 15)
	testing.expect_value(t, trep.location.phase, 0)
}
