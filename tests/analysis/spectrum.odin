package analysis_tests

import "../../src/analysis"
import "core:math"
import "core:mem"
import "core:testing"

@(private = "file")
is_finite :: proc(x: f32) -> bool {
	return !math.is_nan(x) && !math.is_inf(x)
}

@(test)
spectrum_silence :: proc(t: ^testing.T) {
	scratch := new(analysis.Scratch)
	defer free(scratch)
	spec := new(analysis.Spectrum)
	defer free(spec)
	buf: [analysis.SIZE][2]f32

	analysis.analyze(scratch, buf[:], 48000, spec)
	testing.expect_value(t, spec.peak_bin, 0)
	testing.expect_value(t, spec.peak_db, f32(analysis.MIN_DB))
	testing.expect_value(t, spec.peak_hz, f32(0))
	for v in spec.db {
		testing.expect(t, is_finite(v) && v == analysis.MIN_DB)
	}

	bands: [64]f32
	analysis.log_bins(spec, bands[:])
	for v in bands {
		testing.expect(t, is_finite(v) && v == analysis.MIN_DB)
	}
}

@(test)
spectrum_exact_on_bin_sine_and_hard_pan :: proc(t: ^testing.T) {
	scratch := new(analysis.Scratch)
	defer free(scratch)
	spec := new(analysis.Spectrum)
	defer free(spec)
	buf: [analysis.SIZE][2]f32

	rate :: 48000
	bin :: 43 // 43 * 48000 / 2048 = 1007.8125 Hz
	want_hz := f32(bin) * f32(rate) / f32(analysis.SIZE)

	// Full-scale in-phase stereo sine -> exact 0 dBFS at bin, exact peak_hz.
	for i in 0 ..< analysis.SIZE {
		v := f32(math.cos(math.TAU * f64(bin * i) / f64(analysis.SIZE)))
		buf[i] = {v, v}
	}
	analysis.analyze(scratch, buf[:], rate, spec)
	testing.expect_value(t, spec.peak_bin, bin)
	testing.expect(t, math.abs(spec.peak_db) < 0.01)
	testing.expect(t, math.abs(spec.peak_hz - want_hz) < 1e-3)
	// Hann main lobe sidelobes are symmetric and far bins stay well below -60 dBFS.
	testing.expect(t, math.abs(spec.db[bin - 1] - spec.db[bin + 1]) < 0.01)
	testing.expect(t, spec.db[bin + 20] < -60.0)

	// Hard-panned sine (L only, R silent) -> exact -3.0103 dBFS (half stereo mean power).
	for i in 0 ..< analysis.SIZE {
		buf[i].y = 0
	}
	analysis.analyze(scratch, buf[:], rate, spec)
	testing.expect_value(t, spec.peak_bin, bin)
	testing.expect(t, math.abs(spec.peak_db - (-3.0103)) < 0.02)

	// Half-amplitude (-6.02 dB) stereo sine -> exact -6.0206 dBFS.
	for i in 0 ..< analysis.SIZE {
		v := 0.5 * f32(math.cos(math.TAU * f64(bin * i) / f64(analysis.SIZE)))
		buf[i] = {v, v}
	}
	analysis.analyze(scratch, buf[:], rate, spec)
	testing.expect_value(t, spec.peak_bin, bin)
	testing.expect(t, math.abs(spec.peak_db - (-6.0206)) < 0.02)
}

@(test)
spectrum_antiphase_preserves_stereo_power :: proc(t: ^testing.T) {
	scratch := new(analysis.Scratch)
	defer free(scratch)
	in_phase := new(analysis.Spectrum)
	defer free(in_phase)
	anti_phase := new(analysis.Spectrum)
	defer free(anti_phase)
	buf: [analysis.SIZE][2]f32

	rate :: 48000
	bin :: 17 // ~398.4 Hz
	for i in 0 ..< analysis.SIZE {
		v := f32(math.sin(math.TAU * f64(bin * i) / f64(analysis.SIZE)))
		buf[i] = {v, v}
	}
	analysis.analyze(scratch, buf[:], rate, in_phase)

	// Invert right channel completely (180 degrees out of phase: L + R == 0).
	for i in 0 ..< analysis.SIZE {
		buf[i].y = -buf[i].y
	}
	analysis.analyze(scratch, buf[:], rate, anti_phase)

	testing.expect_value(t, anti_phase.peak_bin, bin)
	testing.expect(t, math.abs(anti_phase.peak_db) < 0.01)
	testing.expect(t, math.abs(anti_phase.peak_db - in_phase.peak_db) < 0.01)
	testing.expect(t, math.abs(anti_phase.peak_hz - in_phase.peak_hz) < 1e-3)

	// Log bands also capture the anti-phase peak near 0 dBFS.
	bands: [128]f32
	analysis.log_bins(anti_phase, bands[:])
	max_band := f32(analysis.MIN_DB)
	for v in bands {
		testing.expect(t, is_finite(v))
		max_band = max(max_band, v)
	}
	testing.expect(t, max_band > -1.0)
}

@(test)
spectrum_nan_and_infinity_safe :: proc(t: ^testing.T) {
	scratch := new(analysis.Scratch)
	defer free(scratch)
	spec := new(analysis.Spectrum)
	defer free(spec)
	buf: [analysis.SIZE][2]f32

	nan := math.nan_f32()
	pos_inf := math.inf_f32(1)
	neg_inf := math.inf_f32(-1)

	// Mix NaN, +Inf, -Inf into an otherwise silent buffer -> stays finite at MIN_DB.
	buf[0] = {nan, pos_inf}
	buf[100] = {neg_inf, nan}
	buf[1024] = {pos_inf, neg_inf}
	analysis.analyze(scratch, buf[:], 48000, spec)
	testing.expect_value(t, spec.peak_bin, 0)
	testing.expect(t, is_finite(spec.peak_db) && is_finite(spec.peak_hz))
	for v in spec.db {
		testing.expect(t, is_finite(v) && v == analysis.MIN_DB)
	}

	// Inject NaN/+Inf into a valid sine wave -> remaining finite signal still resolves cleanly.
	bin :: 64
	for i in 0 ..< analysis.SIZE {
		v := f32(math.cos(math.TAU * f64(bin * i) / f64(analysis.SIZE)))
		buf[i] = {v, v}
	}
	buf[5] = {nan, pos_inf}
	buf[500] = {neg_inf, nan}
	analysis.analyze(scratch, buf[:], 48000, spec)
	testing.expect_value(t, spec.peak_bin, bin)
	testing.expect(t, is_finite(spec.peak_db) && spec.peak_db > -2.0)
	for v in spec.db {
		testing.expect(t, is_finite(v) && v >= analysis.MIN_DB)
	}

	bands: [96]f32
	analysis.log_bins(spec, bands[:])
	for v in bands {
		testing.expect(t, is_finite(v) && v >= analysis.MIN_DB)
	}
}

@(test)
spectrum_log_bins_frequency_placement :: proc(t: ^testing.T) {
	scratch := new(analysis.Scratch)
	defer free(scratch)
	spec := new(analysis.Spectrum)
	defer free(spec)
	buf: [analysis.SIZE][2]f32

	rate :: 48000
	bands: [128]f32
	for hz in ([3]f32{100, 1000, 10000}) {
		for i in 0 ..< analysis.SIZE {
			v := f32(math.sin(math.TAU * f64(hz) * f64(i) / f64(rate)))
			buf[i] = {v, v}
		}
		analysis.analyze(scratch, buf[:], rate, spec)
		testing.expect(t, math.abs(spec.peak_hz - hz) < 25.0)
		analysis.log_bins(spec, bands[:])
		best_i := 0
		for v, i in bands {
			if v > bands[best_i] {best_i = i}
		}
		expected_i := int(
			analysis.log_norm(hz, analysis.MIN_FREQ, analysis.MAX_FREQ) * f32(len(bands)),
		)
		testing.expect(t, abs(best_i - expected_i) <= 2)
		testing.expect(t, bands[best_i] > -2.0)
	}
}

@(private = "file")
next_prng_f32 :: proc(state: ^u64) -> f32 {
	x := state^
	x ~= x >> 12
	x ~= x << 25
	x ~= x >> 27
	state^ = x
	v := (x * 0x2545F4914F6CDD1D) >> 40
	return f32(v) / f32(1 << 23) - 1.0
}

// Independent direct O(N) single-bin stereo mean-power DFT in dBFS.
@(private = "file")
direct_dft_bin_db :: proc(samples: [][2]f32, k: int) -> f32 {
	re_l, im_l: f64
	re_r, im_r: f64
	inv_n := 1.0 / f64(analysis.SIZE)
	for i in 0 ..< analysis.SIZE {
		w := 0.5 * (1.0 - math.cos(math.TAU * f64(i) * inv_n))
		s := samples[i] if i < len(samples) else [2]f32{}
		l := f64(s.x) if is_finite(s.x) else 0.0
		r := f64(s.y) if is_finite(s.y) else 0.0
		theta := -math.TAU * f64(k * i) * inv_n
		c := math.cos(theta)
		sn := math.sin(theta)
		wl := w * l
		wr := w * r
		re_l += wl * c
		im_l += wl * sn
		re_r += wr * c
		im_r += wr * sn
	}
	inv_n2 := inv_n * inv_n
	// Packed complex FFT sums |Z[k]|^2 + |Z[N-k]|^2 = 2*(|X_L[k]|^2 + |X_R[k]|^2)
	// for interior bins, so mid_scale = 4/N^2 on packed Z equals 8/N^2 on separate L, R.
	scale := (2.0 if (k == 0 || k == analysis.SIZE / 2) else 8.0) * inv_n2
	power := (re_l * re_l + im_l * im_l + re_r * re_r + im_r * im_r) * scale
	if !(power > 0) || math.is_nan(power) || math.is_inf(power) {
		return analysis.MIN_DB
	}
	db := f32(10.0 * math.log10(power))
	if math.is_nan(db) || math.is_inf(db) || db < analysis.MIN_DB {
		return analysis.MIN_DB
	}
	return db
}

// Independent reference trig-per-butterfly FFT matching the pre-optimization contract.
@(private = "file")
reference_analyze :: proc(samples: [][2]f32, rate: int, out: ^analysis.Spectrum) {
	re := make([]f64, analysis.SIZE)
	im := make([]f64, analysis.SIZE)
	defer delete(re)
	defer delete(im)

	out.rate = rate
	for i in 0 ..< analysis.SIZE {
		w := 0.5 * (1.0 - math.cos(math.TAU * f64(i) / f64(analysis.SIZE)))
		s := samples[i] if i < len(samples) else [2]f32{}
		l := f64(s.x) if is_finite(s.x) else 0.0
		r := f64(s.y) if is_finite(s.y) else 0.0
		re[i] = w * l
		im[i] = w * r
	}

	j := 0
	for i in 1 ..< analysis.SIZE {
		bit := analysis.SIZE >> 1
		for (j & bit) != 0 {
			j ~= bit
			bit >>= 1
		}
		j ~= bit
		if i < j {
			re[i], re[j] = re[j], re[i]
			im[i], im[j] = im[j], im[i]
		}
	}
	for half := 1; half < analysis.SIZE; half <<= 1 {
		step := half << 1
		angle := -math.TAU / f64(step)
		for k in 0 ..< half {
			theta := angle * f64(k)
			w_re := math.cos(theta)
			w_im := math.sin(theta)
			for base := k; base < analysis.SIZE; base += step {
				v := base + half
				t_re := w_re * re[v] - w_im * im[v]
				t_im := w_re * im[v] + w_im * re[v]
				re[v] = re[base] - t_re
				im[v] = im[base] - t_im
				re[base] += t_re
				im[base] += t_im
			}
		}
	}

	to_db :: proc(power: f64) -> f32 {
		if !(power > 0) || math.is_nan(power) || math.is_inf(power) {
			return analysis.MIN_DB
		}
		db := f32(10.0 * math.log10(power))
		if math.is_nan(db) || math.is_inf(db) || db < analysis.MIN_DB {
			return analysis.MIN_DB
		}
		return db
	}

	inv_n2 := 1.0 / f64(analysis.SIZE * analysis.SIZE)
	edge_scale := 2.0 * inv_n2
	mid_scale := 4.0 * inv_n2
	out.db[0] = to_db((re[0] * re[0] + im[0] * im[0]) * edge_scale)
	out.db[analysis.SIZE / 2] = to_db(
		(re[analysis.SIZE / 2] * re[analysis.SIZE / 2] +
			im[analysis.SIZE / 2] * im[analysis.SIZE / 2]) *
		edge_scale,
	)
	for k in 1 ..< analysis.SIZE / 2 {
		m := analysis.SIZE - k
		p := (re[k] * re[k] + im[k] * im[k] + re[m] * re[m] + im[m] * im[m]) * mid_scale
		out.db[k] = to_db(p)
	}

	best_bin := 0
	best_db := f32(analysis.MIN_DB)
	for k in 1 ..< analysis.BINS {
		if out.db[k] > best_db {
			best_db = out.db[k]
			best_bin = k
		}
	}
	out.peak_bin = best_bin
	out.peak_db = best_db
	out.peak_hz = 0
	if best_bin > 0 && rate > 0 {
		frac := f32(0)
		if best_bin > 1 && best_bin < analysis.BINS - 1 {
			a := out.db[best_bin - 1]
			b := out.db[best_bin]
			c := out.db[best_bin + 1]
			if a > analysis.MIN_DB && c > analysis.MIN_DB {
				denom := a - 2 * b + c
				if denom < -1e-6 {
					frac = clamp(0.5 * (a - c) / denom, -0.5, 0.5)
				}
			}
		}
		out.peak_hz = (f32(best_bin) + frac) * f32(rate) / f32(analysis.SIZE)
	}
}

@(test)
spectrum_scratch_init_and_zero_alloc :: proc(t: ^testing.T) {
	lazy := new(analysis.Scratch)
	defer free(lazy)
	eager := new(analysis.Scratch)
	defer free(eager)
	spec_lazy := new(analysis.Spectrum)
	defer free(spec_lazy)
	spec_eager := new(analysis.Spectrum)
	defer free(spec_eager)

	testing.expect(t, !lazy.ready)
	testing.expect(t, !eager.ready)

	// Verify zero heap allocations for scratch_init, analyze, and log_bins.
	buf: [analysis.SIZE][2]f32
	for i in 0 ..< analysis.SIZE {
		v := f32(0.5 * math.sin(math.TAU * 31.0 * f64(i) / f64(analysis.SIZE)))
		buf[i] = {v, -v}
	}
	bands: [128]f32

	saved_alloc, saved_temp := context.allocator, context.temp_allocator
	context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
	analysis.scratch_init(eager)
	analysis.analyze(eager, buf[:], 48000, spec_eager)
	analysis.analyze(lazy, buf[:], 48000, spec_lazy)
	analysis.log_bins(spec_eager, bands[:])
	context.allocator, context.temp_allocator = saved_alloc, saved_temp

	testing.expect(t, eager.ready)
	testing.expect(t, lazy.ready)
	testing.expect_value(t, spec_eager^, spec_lazy^)

	// Table invariants: Hann endpoints/symmetry, bitrev involution, unit twiddles.
	testing.expect_value(t, eager.hann[0], 0.0)
	testing.expect_value(t, eager.hann[analysis.SIZE / 2], 1.0)
	for i in 1 ..< analysis.SIZE / 2 {
		testing.expect(t, math.abs(eager.hann[i] - eager.hann[analysis.SIZE - i]) < 1e-15)
	}
	for i in 0 ..< analysis.SIZE {
		r := int(eager.bitrev[i])
		testing.expect(t, r >= 0 && r < analysis.SIZE)
		testing.expect_value(t, int(eager.bitrev[r]), i)
	}
	for idx in 1 ..< analysis.SIZE {
		mag2 :=
			eager.twiddle_re[idx] * eager.twiddle_re[idx] +
			eager.twiddle_im[idx] * eager.twiddle_im[idx]
		testing.expect(t, math.abs(mag2 - 1.0) < 1e-14)
	}
}

@(test)
spectrum_equivalence_vs_reference_and_direct_dft :: proc(t: ^testing.T) {
	scratch := new(analysis.Scratch)
	defer free(scratch)
	got := new(analysis.Spectrum)
	defer free(got)
	ref := new(analysis.Spectrum)
	defer free(ref)
	buf: [analysis.SIZE][2]f32

	rate :: 48000
	seed: u64 = 0x51a7_c0de_2048_120f

	// Test 4 deterministic random / mixed stereo workloads:
	// 0: full-scale uncorrelated stereo noise
	// 1: partial short buffer (777 < SIZE, verifies zero-padding path)
	// 2: quiet near-floor noise (-84 dBFS, exercises MIN_POWER / MIN_DB boundary)
	// 3: broadband noise + strong anti-phase off-bin tone (exercises peak interpolation)
	for mode in 0 ..< 4 {
		buf = {}
		length := 777 if mode == 1 else analysis.SIZE
		scale := f32(6e-5) if mode == 2 else f32(0.8)
		for i in 0 ..< length {
			l := scale * next_prng_f32(&seed)
			r := scale * next_prng_f32(&seed)
			if mode == 3 {
				tone := f32(0.6 * math.cos(math.TAU * 1234.5 * f64(i) / f64(rate)))
				l += tone
				r -= tone
			}
			buf[i] = {l, r}
		}

		slice_in := buf[:length]
		analysis.analyze(scratch, slice_in, rate, got)
		reference_analyze(slice_in, rate, ref)

		// Tight equivalence across all 1025 bins, peak_bin, peak_db, and peak_hz.
		testing.expect_value(t, got.peak_bin, ref.peak_bin)
		testing.expect(t, math.abs(got.peak_db - ref.peak_db) < 1e-4)
		testing.expect(t, math.abs(got.peak_hz - ref.peak_hz) < 1e-3)
		for k in 0 ..< analysis.BINS {
			testing.expect(t, math.abs(got.db[k] - ref.db[k]) < 1e-4)
		}

		// Independent direct O(N) DFT verification on DC, Nyquist, peak neighborhood,
		// and strided bins across the full spectrum.
		check_bins := [?]int {
			0,
			1,
			2,
			7,
			19,
			53,
			127,
			256,
			389,
			512,
			701,
			911,
			analysis.SIZE / 2 - 1,
			analysis.SIZE / 2,
		}
		for k in check_bins {
			dft_db := direct_dft_bin_db(slice_in, k)
			testing.expect(t, math.abs(got.db[k] - dft_db) < 1e-4)
		}
		if got.peak_bin > 0 {
			for d in -1 ..= 1 {
				k := clamp(got.peak_bin + d, 0, analysis.BINS - 1)
				dft_db := direct_dft_bin_db(slice_in, k)
				testing.expect(t, math.abs(got.db[k] - dft_db) < 1e-4)
			}
		}

		// Verify log_bins output stays finite and matches baseline pow-per-band within 1e-4 dB.
		bands: [128]f32
		analysis.log_bins(got, bands[:])
		ratio := f64(analysis.MAX_FREQ) / f64(analysis.MIN_FREQ)
		inv_count := 1.0 / f64(len(bands))
		bin_scale := f64(analysis.SIZE) / f64(rate)
		nyquist := f64(rate) * 0.5
		for i in 0 ..< len(bands) {
			testing.expect(t, is_finite(bands[i]) && bands[i] >= analysis.MIN_DB)
			f_lo := f64(analysis.MIN_FREQ) * math.pow(ratio, f64(i) * inv_count)
			f_hi := min(f64(analysis.MIN_FREQ) * math.pow(ratio, f64(i + 1) * inv_count), nyquist)
			lo := max(1, int(math.ceil(f_lo * bin_scale)))
			hi := min(analysis.BINS - 1, int(math.floor(f_hi * bin_scale)))
			want: f32
			if lo <= hi {
				want = analysis.MIN_DB
				for k in lo ..= hi {want = max(want, ref.db[k])}
			} else {
				mid := clamp(0.5 * (f_lo + f_hi) * bin_scale, 1.0, f64(analysis.BINS - 1))
				k0 := int(math.floor(mid))
				k1 := min(analysis.BINS - 1, k0 + 1)
				frac := f32(mid - f64(k0))
				want = ref.db[k0] + (ref.db[k1] - ref.db[k0]) * frac
			}
			testing.expect(t, math.abs(bands[i] - want) < 1e-4)
		}
	}
}
