package analysis

import "core:math"

SIZE :: 2048
BINS :: SIZE / 2 + 1
MIN_DB :: -96.0
MIN_FREQ :: 30.0
MAX_FREQ :: 20000.0

@(private = "file")
MIN_POWER :: 2.5118864315095823e-10 // 10^(MIN_DB / 10)

#assert(SIZE & (SIZE - 1) == 0)
#assert(SIZE >= 4)
#assert(SIZE <= int(max(u16)) + 1)

// Reusable FFT workspace and precomputed tables; caller-owned so analysis
// performs zero heap allocations. Zero value is valid: tables initialize once
// on first analyze call, or eagerly via scratch_init.
Scratch :: struct {
	re:         [SIZE]f64,
	im:         [SIZE]f64,
	hann:       [SIZE]f64,
	twiddle_re: [SIZE]f64,
	twiddle_im: [SIZE]f64,
	bitrev:     [SIZE]u16,
	ready:      bool,
}

// Single-frame stereo mean-power spectrum in dBFS (0 dBFS = full-scale sine).
Spectrum :: struct {
	db:       [BINS]f32,
	peak_bin: int,
	peak_db:  f32,
	peak_hz:  f32,
	rate:     int,
}

@(private = "file")
is_finite_f32 :: proc(x: f32) -> bool {
	return !math.is_nan(x) && !math.is_inf(x)
}

@(private = "file")
power_to_db :: proc(power: f64) -> f32 {
	if !(power > MIN_POWER) || math.is_nan(power) || math.is_inf(power) {
		return MIN_DB
	}
	db := f32(10.0 * math.log10(power))
	if math.is_nan(db) || math.is_inf(db) || db < MIN_DB {
		return MIN_DB
	}
	return db
}

// Prepare Hann window, bit-reversal permutation, and stage-packed FFT twiddle
// coefficients once inside scratch. Performs zero heap allocations.
scratch_init :: proc(scratch: ^Scratch) {
	if scratch == nil {return}
	inv_size := 1.0 / f64(SIZE)
	for i in 0 ..< SIZE {
		scratch.hann[i] = 0.5 * (1.0 - math.cos(math.TAU * f64(i) * inv_size))
	}

	scratch.bitrev[0] = 0
	half_bit := u16(SIZE >> 1)
	for i in 1 ..< SIZE {
		r := scratch.bitrev[i >> 1] >> 1
		if (i & 1) != 0 {
			r |= half_bit
		}
		scratch.bitrev[i] = r
	}

	for half := 1; half < SIZE; half <<= 1 {
		step := half << 1
		angle := -math.TAU / f64(step)
		for k in 0 ..< half {
			theta := angle * f64(k)
			scratch.twiddle_re[half + k] = math.cos(theta)
			scratch.twiddle_im[half + k] = math.sin(theta)
		}
	}
	scratch.ready = true
}

@(private = "file")
fft :: proc(scratch: ^Scratch) {
	re, im := &scratch.re, &scratch.im

	// Stage 1 (half = 1, step = 2): twiddle is always (1, 0).
	for base := 0; base < SIZE; base += 2 {
		a_re, a_im := re[base], im[base]
		b_re, b_im := re[base + 1], im[base + 1]
		re[base] = a_re + b_re
		im[base] = a_im + b_im
		re[base + 1] = a_re - b_re
		im[base + 1] = a_im - b_im
	}

	// Stage 2 (half = 2, step = 4): k = 0 uses (1, 0), k = 1 uses (0, -1).
	for base := 0; base < SIZE; base += 4 {
		u0_re, u0_im := re[base], im[base]
		v0_re, v0_im := re[base + 2], im[base + 2]
		re[base] = u0_re + v0_re
		im[base] = u0_im + v0_im
		re[base + 2] = u0_re - v0_re
		im[base + 2] = u0_im - v0_im

		u1_re, u1_im := re[base + 1], im[base + 1]
		v1_re, v1_im := re[base + 3], im[base + 3]
		re[base + 1] = u1_re + v1_im
		im[base + 1] = u1_im - v1_re
		re[base + 3] = u1_re - v1_im
		im[base + 3] = u1_im + v1_re
	}

	// Remaining stages use unit-stride contiguous slices and stage-packed twiddles.
	for half := 4; half < SIZE; half <<= 1 {
		step := half << 1
		tw_re := scratch.twiddle_re[half:step]
		tw_im := scratch.twiddle_im[half:step]
		for base := 0; base < SIZE; base += step {
			u_re := re[base:base + half]
			u_im := im[base:base + half]
			v_re := re[base + half:base + step]
			v_im := im[base + half:base + step]
			for k in 0 ..< half {
				wr := tw_re[k]
				wi := tw_im[k]
				vr := v_re[k]
				vi := v_im[k]
				t_re := wr * vr - wi * vi
				t_im := wr * vi + wi * vr
				ur := u_re[k]
				ui := u_im[k]
				v_re[k] = ur - t_re
				v_im[k] = ui - t_im
				u_re[k] = ur + t_re
				u_im[k] = ui + t_im
			}
		}
	}
}

// Compute a Hann-windowed stereo mean-power FFT from interleaved stereo frames.
// Packs L into real and R into imaginary so one complex FFT yields exact
// P[k] = (|X_L[k]|^2 + |X_R[k]|^2) / 2 without anti-phase cancellation.
analyze :: proc(scratch: ^Scratch, samples: [][2]f32, rate: int, out: ^Spectrum) {
	if scratch == nil || out == nil {return}
	if !scratch.ready {
		scratch_init(scratch)
	}
	out.rate = rate
	re, im := &scratch.re, &scratch.im
	hann := &scratch.hann
	bitrev := &scratch.bitrev

	// Fuse Hann windowing with bit-reversed scatter in one pass.
	n := min(len(samples), SIZE)
	for i in 0 ..< n {
		j := int(bitrev[i])
		w := hann[i]
		s := samples[i]
		l := f64(s.x) if is_finite_f32(s.x) else 0.0
		r := f64(s.y) if is_finite_f32(s.y) else 0.0
		re[j] = w * l
		im[j] = w * r
	}
	for i in n ..< SIZE {
		j := int(bitrev[i])
		re[j] = 0
		im[j] = 0
	}

	fft(scratch)

	inv_n2 := 1.0 / f64(SIZE * SIZE)
	edge_scale := 2.0 * inv_n2
	mid_scale := 4.0 * inv_n2

	out.db[0] = power_to_db((re[0] * re[0] + im[0] * im[0]) * edge_scale)
	out.db[SIZE / 2] = power_to_db(
		(re[SIZE / 2] * re[SIZE / 2] + im[SIZE / 2] * im[SIZE / 2]) * edge_scale,
	)
	for k in 1 ..< SIZE / 2 {
		m := SIZE - k
		p := (re[k] * re[k] + im[k] * im[k] + re[m] * re[m] + im[m] * im[m]) * mid_scale
		out.db[k] = power_to_db(p)
	}

	best_bin := 0
	best_db := f32(MIN_DB)
	for k in 1 ..< BINS {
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
		if best_bin > 1 && best_bin < BINS - 1 {
			a := out.db[best_bin - 1]
			b := out.db[best_bin]
			c := out.db[best_bin + 1]
			if a > MIN_DB && c > MIN_DB {
				denom := a - 2 * b + c
				if denom < -1e-6 {
					frac = clamp(0.5 * (a - c) / denom, -0.5, 0.5)
				}
			}
		}
		out.peak_hz = (f32(best_bin) + frac) * f32(rate) / f32(SIZE)
	}
}

// Normalized [0, 1] x-coordinate of hz on a logarithmic [min_hz, max_hz] axis.
log_norm :: proc(hz, min_hz, max_hz: f32) -> f32 {
	if hz <= min_hz || min_hz <= 0 || max_hz <= min_hz {return 0}
	if hz >= max_hz {return 1}
	return f32(math.ln(f64(hz / min_hz)) / math.ln(f64(max_hz / min_hz)))
}

// Resample linear FFT bins onto logarithmically spaced display bands [min_hz, max_hz].
// Interpolates sub-bin bands at low frequencies and takes max-bin envelopes at high frequencies.
log_bins :: proc(spec: ^Spectrum, out: []f32, min_hz: f32 = MIN_FREQ, max_hz: f32 = MAX_FREQ) {
	if len(out) == 0 {return}
	if spec == nil || spec.rate <= 0 || min_hz <= 0 || max_hz <= min_hz {
		for &v in out {v = MIN_DB}
		return
	}
	nyquist := f64(spec.rate) * 0.5
	ratio := f64(max_hz) / f64(min_hz)
	step := math.pow(ratio, 1.0 / f64(len(out)))
	bin_scale := f64(SIZE) / f64(spec.rate)

	f_lo := f64(min_hz)
	last := len(out) - 1
	for i in 0 ..< len(out) {
		f_hi := f64(max_hz) if i == last else f_lo * step
		if f_lo >= nyquist {
			out[i] = MIN_DB
			f_lo = f_hi
			continue
		}
		clamped_hi := min(f_hi, nyquist)
		b_lo := f_lo * bin_scale
		b_hi := clamped_hi * bin_scale
		lo := max(1, int(math.ceil(b_lo)))
		hi := min(BINS - 1, int(math.floor(b_hi)))
		val: f32
		if lo <= hi {
			val = MIN_DB
			for k in lo ..= hi {
				val = max(val, spec.db[k])
			}
		} else {
			mid := clamp(0.5 * (b_lo + b_hi), 1.0, f64(BINS - 1))
			k0 := int(math.floor(mid))
			k1 := min(BINS - 1, k0 + 1)
			t := f32(mid - f64(k0))
			val = spec.db[k0] + (spec.db[k1] - spec.db[k0]) * t
		}
		out[i] = val if is_finite_f32(val) && val >= MIN_DB else MIN_DB
		f_lo = f_hi
	}
}
