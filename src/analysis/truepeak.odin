package analysis

import "core:math"

// 4x oversampled inter-sample peak estimator using a per-channel Kaiser-windowed
// sinc polyphase FIR filter.
//
// Design and accuracy envelope:
// - Oversampling factor: 4x (phases 0, 1, 2, 3 represent frame + phase/4).
// - Phase 0 is exact identity: it evaluates the delayed input sample directly
//   with zero filtering error, guaranteeing peak >= sample_peak unconditionally.
// - Fractional phases 1, 2, 3 use a 48-tap (half-width M = 24) Kaiser-windowed
//   sinc kernel (beta = 8.0), normalized per phase to exact unit DC gain.
// - Filter approximation error in steady-state passband:
//     * Sidelobe/image attenuation is ~80 dB.
//     * Passband ripple is < 0.002 dB (~0.02%) up to ~0.44 * fs
//       (~21.1 kHz at 48 kHz, ~19.4 kHz at 44.1 kHz).
//     * Above ~0.44 * fs, the half-band windowed sinc transitions smoothly
//       toward -6.02 dB at Nyquist (0.5 * fs).
// - Fundamental 4x grid quantization under-read bound:
//     * Even with an ideal interpolator, a continuous sinusoid peak falling
//       halfway between two 4x instants (offset = 1/8 input sample) can
//       under-read by up to 1 - cos((pi/4) * (f / fs)):
//         <= 0.03 dB (0.31%) at 0.10 * fs
//         <= 0.17 dB (1.92%) at 0.25 * fs
//         <= 0.44 dB (4.89%) at 0.40 * fs
//         <= 0.55 dB (6.18%) at 0.45 * fs
//         <= 0.69 dB (7.61%) at 0.50 * fs
//     * Abrupt non-band-limited discontinuities (e.g., full-scale steps) produce
//       physical Gibbs overshoot (~+0.75 dB / ~1.09x on a unit step).
//
// Latency and edge semantics:
// - Lookahead latency is fixed and transparent: TRUE_PEAK_LATENCY (24 frames).
// - During streaming append, frames [0, max(0, count - TRUE_PEAK_LATENCY)) are
//   emitted across all 4 phases. Both sample_peak and peak reflect the exact
//   same set of emitted frames (`analyzed`), so peak >= sample_peak always holds.
// - Calling true_peak_flush feeds TRUE_PEAK_LATENCY trailing zero frames to emit
//   all remaining buffered frames through count - 1.
// - Samples outside [0, count) are treated as zero (zero-padded finite edges).
//   Fractional phases are evaluated on [0, count - 1) and phase 0 only on the
//   final frame count - 1, giving time-reversal symmetry over [0, count - 1]
//   with bounded Gibbs edge support of 24 frames at either end.
// - Non-finite samples (NaN, +Inf, -Inf) are counted per channel sample in
//   `invalid` and replaced with 0.0 before entering the delay line.
//
// Differences vs standardized loudness / true-peak meters (no standards claim):
// - This is an original general-purpose estimator and does NOT claim compliance
//   with ITU-R BS.1770, EBU R 128, or ATSC A/85.
// - No loudness metering (no K-weighting, gating, LUFS, or LRA).
// - Uses an original 48-tap/phase Kaiser-windowed sinc with exact identity
//   phase 0 (24-frame latency) rather than the 12-tap/phase reference FIR from
//   ITU-R BS.1770 Annex 2 (6-frame latency), trading extra lookahead for flatter
//   passband accuracy near Nyquist and exact integer-phase pass-through.
// - Always oversamples by 4x regardless of sample rate, applies no headroom
//   attenuation or DC-blocking pre-filter, and reports linear f64 amplitudes.

TRUE_PEAK_OVERSAMPLE :: 4
TRUE_PEAK_HALF_TAPS :: 24
TRUE_PEAK_TAPS :: TRUE_PEAK_HALF_TAPS * 2
TRUE_PEAK_LATENCY :: TRUE_PEAK_HALF_TAPS
TRUE_PEAK_CHANNELS :: 2
TRUE_PEAK_KAISER_BETA :: 8.0

#assert(TRUE_PEAK_OVERSAMPLE == 4)
#assert(TRUE_PEAK_HALF_TAPS >= 1)
#assert(TRUE_PEAK_TAPS == TRUE_PEAK_HALF_TAPS * 2)

// Frame and 4x sub-sample phase of a reconstructed peak (time = frame + phase/4).
True_Peak_Location :: struct {
	frame: int,
	phase: int,
}

// Summary of a streaming or finalized 4x true-peak analysis pass.
True_Peak_Report :: struct {
	sample_peak:    f64,
	peak:           f64,
	location:       True_Peak_Location,
	channel:        int,
	count:          int,
	analyzed:       int,
	latency:        int,
	invalid:        int,
	flushed:        bool,
	channel_sample: [TRUE_PEAK_CHANNELS]f64,
	channel_peak:   [TRUE_PEAK_CHANNELS]f64,
}

// Precomputed read-only polyphase coefficients for fractional phases 1, 2, 3.
// Initialize once outside audio processing with true_peak_kernel_init; may be
// shared read-only across multiple True_Peak_Meter instances.
True_Peak_Kernel :: struct {
	taps:  [TRUE_PEAK_OVERSAMPLE - 1][TRUE_PEAK_TAPS]f64,
	ready: bool,
}

// Caller-owned streaming meter state. Performs zero allocations in update/flush.
True_Peak_Meter :: struct {
	kernel:         ^True_Peak_Kernel,
	history:        [TRUE_PEAK_CHANNELS][TRUE_PEAK_TAPS * 2]f64,
	head:           int,
	pushed:         int,
	count:          int,
	analyzed:       int,
	invalid:        int,
	flushed:        bool,
	sample_peak:    f64,
	peak:           f64,
	location:       True_Peak_Location,
	channel:        int,
	channel_sample: [TRUE_PEAK_CHANNELS]f64,
	channel_peak:   [TRUE_PEAK_CHANNELS]f64,
}

@(private = "file")
bessel_i0 :: proc(x: f64) -> f64 {
	t := 0.25 * x * x
	sum := 1.0
	term := 1.0
	for m in 1 ..= 64 {
		term *= t / f64(m * m)
		sum += term
		if term <= sum * 1e-16 {
			break
		}
	}
	return sum
}

@(private = "file")
normalized_sinc :: proc(x: f64) -> f64 {
	if x == 0.0 {
		return 1.0
	}
	px := math.PI * x
	return math.sin(px) / px
}

@(private = "file")
is_finite_sample :: proc(x: f32) -> bool {
	return !math.is_nan(x) && !math.is_inf(x)
}

// Precompute the 4x Kaiser-windowed sinc polyphase coefficients for phases 1..3.
// Safe to call outside real-time/streaming loops; performs zero allocations.
true_peak_kernel_init :: proc(k: ^True_Peak_Kernel) {
	if k == nil {return}
	inv_i0_beta := 1.0 / bessel_i0(TRUE_PEAK_KAISER_BETA)
	inv_half := 1.0 / f64(TRUE_PEAK_HALF_TAPS)

	for p in 1 ..< TRUE_PEAK_OVERSAMPLE {
		frac := f64(p) / f64(TRUE_PEAK_OVERSAMPLE)
		phase_sum := 0.0
		for j in 0 ..< TRUE_PEAK_TAPS {
			tau := f64(TRUE_PEAK_HALF_TAPS - 1 - j) + frac
			u := tau * inv_half
			w := 0.0
			u2 := u * u
			if u2 < 1.0 {
				w = bessel_i0(TRUE_PEAK_KAISER_BETA * math.sqrt(1.0 - u2)) * inv_i0_beta
			}
			coeff := normalized_sinc(tau) * w
			k.taps[p - 1][j] = coeff
			phase_sum += coeff
		}
		if phase_sum != 0.0 {
			inv_sum := 1.0 / phase_sum
			for j in 0 ..< TRUE_PEAK_TAPS {
				k.taps[p - 1][j] *= inv_sum
			}
		}
	}
	k.ready = true
}

// Initialize a streaming meter with a precomputed kernel. Returns false if
// either pointer is nil or the kernel has not been initialized.
true_peak_init :: proc(m: ^True_Peak_Meter, k: ^True_Peak_Kernel) -> bool {
	if m == nil || k == nil || !k.ready {
		return false
	}
	m^ = True_Peak_Meter {
		kernel = k,
	}
	return true
}

// Clear streaming state and accumulators while keeping the bound kernel.
true_peak_reset :: proc(m: ^True_Peak_Meter) {
	if m == nil {return}
	k := m.kernel
	m^ = True_Peak_Meter {
		kernel = k,
	}
}

@(private = "file")
push_pair :: proc(m: ^True_Peak_Meter, l, r: f64) {
	h := m.head
	m.history[0][h] = l
	m.history[0][h + TRUE_PEAK_TAPS] = l
	m.history[1][h] = r
	m.history[1][h + TRUE_PEAK_TAPS] = r
	h += 1
	if h == TRUE_PEAK_TAPS {
		h = 0
	}
	m.head = h
	m.pushed += 1
}

@(private = "file")
record_peak :: proc(m: ^True_Peak_Meter, mag: f64, frame, phase, ch: int) {
	if mag > m.channel_peak[ch] {
		m.channel_peak[ch] = mag
	}
	if mag > m.peak {
		m.peak = mag
		m.location = True_Peak_Location {
			frame = frame,
			phase = phase,
		}
		m.channel = ch
	}
}

@(private = "file")
emit_frame :: proc(m: ^True_Peak_Meter, frame: int, include_fractional: bool) {
	base := m.head
	win_l := m.history[0][base:base + TRUE_PEAK_TAPS]
	win_r := m.history[1][base:base + TRUE_PEAK_TAPS]

	// Phase 0: exact integer-phase sample without filtering.
	p0_l := math.abs(win_l[TRUE_PEAK_HALF_TAPS - 1])
	p0_r := math.abs(win_r[TRUE_PEAK_HALF_TAPS - 1])

	if p0_l > m.channel_sample[0] {m.channel_sample[0] = p0_l}
	if p0_r > m.channel_sample[1] {m.channel_sample[1] = p0_r}
	if p0_l > m.sample_peak {m.sample_peak = p0_l}
	if p0_r > m.sample_peak {m.sample_peak = p0_r}

	record_peak(m, p0_l, frame, 0, 0)
	record_peak(m, p0_r, frame, 0, 1)

	if include_fractional {
		k1 := &m.kernel.taps[0]
		k2 := &m.kernel.taps[1]
		k3 := &m.kernel.taps[2]

		s1_l, s2_l, s3_l: f64
		s1_r, s2_r, s3_r: f64
		for j in 0 ..< TRUE_PEAK_TAPS {
			xl := win_l[j]
			xr := win_r[j]
			c1 := k1[j]
			c2 := k2[j]
			c3 := k3[j]
			s1_l += xl * c1
			s2_l += xl * c2
			s3_l += xl * c3
			s1_r += xr * c1
			s2_r += xr * c2
			s3_r += xr * c3
		}

		// Record in strict chronological (phase, channel) order for deterministic ties.
		record_peak(m, math.abs(s1_l), frame, 1, 0)
		record_peak(m, math.abs(s1_r), frame, 1, 1)
		record_peak(m, math.abs(s2_l), frame, 2, 0)
		record_peak(m, math.abs(s2_r), frame, 2, 1)
		record_peak(m, math.abs(s3_l), frame, 3, 0)
		record_peak(m, math.abs(s3_r), frame, 3, 1)
	}

	m.analyzed += 1
}

// Stream interleaved stereo f32 frames through the 4x polyphase estimator.
// Performs zero allocations. Ignored if uninitialized, empty, or already flushed.
true_peak_append :: proc(m: ^True_Peak_Meter, samples: [][2]f32) {
	if m == nil || m.kernel == nil || !m.kernel.ready || m.flushed || len(samples) == 0 {
		return
	}
	for s in samples {
		l, r: f64
		if is_finite_sample(s[0]) {
			l = f64(s[0])
		} else {
			m.invalid += 1
		}
		if is_finite_sample(s[1]) {
			r = f64(s[1])
		} else {
			m.invalid += 1
		}
		push_pair(m, l, r)
		m.count += 1
		frame := m.pushed - 1 - TRUE_PEAK_LATENCY
		if frame >= 0 {
			emit_frame(m, frame, true)
		}
	}
}

// Read the current report snapshot without mutating the meter.
true_peak_report :: proc(m: ^True_Peak_Meter) -> True_Peak_Report {
	if m == nil {
		return True_Peak_Report{latency = TRUE_PEAK_LATENCY}
	}
	return True_Peak_Report {
		sample_peak = m.sample_peak,
		peak = m.peak,
		location = m.location,
		channel = m.channel,
		count = m.count,
		analyzed = m.analyzed,
		latency = TRUE_PEAK_LATENCY,
		invalid = m.invalid,
		flushed = m.flushed,
		channel_sample = m.channel_sample,
		channel_peak = m.channel_peak,
	}
}

// Finalize the stream by draining the TRUE_PEAK_LATENCY lookahead tail with
// trailing zero padding. Idempotent once finalized; returns the final report.
true_peak_flush :: proc(m: ^True_Peak_Meter) -> True_Peak_Report {
	if m == nil || m.kernel == nil || !m.kernel.ready {
		return true_peak_report(m)
	}
	if !m.flushed {
		if m.count > 0 {
			for _ in 0 ..< TRUE_PEAK_LATENCY {
				push_pair(m, 0.0, 0.0)
				frame := m.pushed - 1 - TRUE_PEAK_LATENCY
				if frame >= 0 {
					emit_frame(m, frame, frame < m.count - 1)
				}
			}
		}
		m.flushed = true
	}
	return true_peak_report(m)
}

// Convenience one-shot helper for a complete stereo buffer using a caller-owned
// initialized kernel. Performs zero heap allocations.
true_peak_analyze :: proc(k: ^True_Peak_Kernel, samples: [][2]f32) -> True_Peak_Report {
	meter: True_Peak_Meter
	if !true_peak_init(&meter, k) {
		return True_Peak_Report{latency = TRUE_PEAK_LATENCY}
	}
	true_peak_append(&meter, samples)
	return true_peak_flush(&meter)
}
