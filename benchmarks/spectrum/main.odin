// Standalone live-120Hz spectrum analysis benchmark (48 kHz stereo, 2048 frames, 128 log bands).
// Compares the original trig-per-FFT baseline against analysis.analyze + analysis.log_bins.
// Usage: odin run benchmarks/spectrum -o:speed [-- --smoke]
// Also time the production audio capture and idle path without opening a device:
// odin test apps/desktop -o:speed -define:SIG_SCOPE_BENCH=true -define:ODIN_TEST_NAMES=main.probe_spectrum
//
// Measured on y (Darwin 27.2.0 arm64, odin dev-2026-12, -o:speed, iters=2000, 64-frame polyphase pool):
//   before (trig/FFT+pow/band):  p50=39417 ns  p95=47375 ns  p99=51875 ns  max=62833 ns  (0.47% of 120 Hz)
//   after (precomputed Scratch): p50=13042 ns  p95=16209 ns  p99=19625 ns  max=29708 ns  (0.16% of 120 Hz)
//   scratch_init=23917 ns (one-time, 0 heap allocs), speedup=3.02x (p50),
//   checksum=598425fac2f823dd (identical), max_bin_diff=0 dB, max_band_diff=0 dB, max_hz_diff=0 Hz.
package main

import "../../src/analysis"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:time"

RATE :: 48000
BANDS :: 128
POOL_FRAMES :: 64
DEADLINE_120HZ_NS :: i64(8_333_333) // 1 / 120 s

Bench_Stats :: struct {
	p50, p95, p99, max_ns: i64,
	total_ns:              i64,
	iters:                 int,
	checksum:              u64,
}

// Polyphase synthetic stereo bank: 64 windows of 2048 frames advancing by a
// 400-frame hop (120 Hz at 48 kHz) over multi-tone in-phase + anti-phase tones.
build_polyphase_pool :: proc() -> [][analysis.SIZE][2]f32 {
	pool := make([][analysis.SIZE][2]f32, POOL_FRAMES)
	hop :: RATE / 120 // 400 frames per 120 Hz update
	inv_rate := 1.0 / f64(RATE)
	for w in 0 ..< POOL_FRAMES {
		base := w * hop
		phase_shift := f64(w) * 0.13
		for i in 0 ..< analysis.SIZE {
			t := f64(base + i) * inv_rate
			// Fundamental + odd/even harmonics + high polyphase carrier + stereo decorrelation.
			l :=
				0.42 * math.sin(math.TAU * 110.0 * t + phase_shift) +
				0.24 * math.cos(math.TAU * 997.0 * t - 0.5 * phase_shift) +
				0.18 * math.sin(math.TAU * 4127.0 * t + 0.3) +
				0.11 * math.cos(math.TAU * 11213.0 * t + 1.1 * phase_shift)
			r :=
				0.38 * math.sin(math.TAU * 110.0 * t + phase_shift + 0.8) -
				0.24 * math.cos(math.TAU * 997.0 * t - 0.5 * phase_shift) +
				0.19 * math.sin(math.TAU * 2803.0 * t - 0.7) +
				0.12 * math.cos(math.TAU * 14983.0 * t - 0.9 * phase_shift)
			pool[w][i] = {f32(l), f32(r)}
		}
	}
	return pool
}

// Verbatim pre-optimization baseline (trig calls per Hann sample and per FFT butterfly).
Baseline_Scratch :: struct {
	re: [analysis.SIZE]f64,
	im: [analysis.SIZE]f64,
}

baseline_is_finite :: proc(x: f32) -> bool {
	return !math.is_nan(x) && !math.is_inf(x)
}

baseline_power_to_db :: proc(power: f64) -> f32 {
	if !(power > 0) || math.is_nan(power) || math.is_inf(power) {
		return analysis.MIN_DB
	}
	db := f32(10.0 * math.log10(power))
	if math.is_nan(db) || math.is_inf(db) || db < analysis.MIN_DB {
		return analysis.MIN_DB
	}
	return db
}

baseline_fft :: proc(re, im: ^[analysis.SIZE]f64) {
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
}

baseline_analyze :: proc(
	scratch: ^Baseline_Scratch,
	samples: [][2]f32,
	rate: int,
	out: ^analysis.Spectrum,
) {
	if scratch == nil || out == nil {return}
	out.rate = rate
	re, im := &scratch.re, &scratch.im
	for i in 0 ..< analysis.SIZE {
		w := 0.5 * (1.0 - math.cos(math.TAU * f64(i) / f64(analysis.SIZE)))
		s := samples[i] if i < len(samples) else [2]f32{}
		l := f64(s.x) if baseline_is_finite(s.x) else 0.0
		r := f64(s.y) if baseline_is_finite(s.y) else 0.0
		re[i] = w * l
		im[i] = w * r
	}
	baseline_fft(re, im)

	inv_n2 := 1.0 / f64(analysis.SIZE * analysis.SIZE)
	edge_scale := 2.0 * inv_n2
	mid_scale := 4.0 * inv_n2

	out.db[0] = baseline_power_to_db((re[0] * re[0] + im[0] * im[0]) * edge_scale)
	out.db[analysis.SIZE / 2] = baseline_power_to_db(
		(re[analysis.SIZE / 2] * re[analysis.SIZE / 2] +
			im[analysis.SIZE / 2] * im[analysis.SIZE / 2]) *
		edge_scale,
	)
	for k in 1 ..< analysis.SIZE / 2 {
		m := analysis.SIZE - k
		p := (re[k] * re[k] + im[k] * im[k] + re[m] * re[m] + im[m] * im[m]) * mid_scale
		out.db[k] = baseline_power_to_db(p)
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

baseline_log_bins :: proc(
	spec: ^analysis.Spectrum,
	out: []f32,
	min_hz: f32 = analysis.MIN_FREQ,
	max_hz: f32 = analysis.MAX_FREQ,
) {
	if len(out) == 0 {return}
	if spec == nil || spec.rate <= 0 || min_hz <= 0 || max_hz <= min_hz {
		for &v in out {v = analysis.MIN_DB}
		return
	}
	nyquist := f64(spec.rate) * 0.5
	ratio := f64(max_hz) / f64(min_hz)
	inv_count := 1.0 / f64(len(out))
	bin_scale := f64(analysis.SIZE) / f64(spec.rate)

	for i in 0 ..< len(out) {
		f_lo := f64(min_hz) * math.pow(ratio, f64(i) * inv_count)
		f_hi := f64(min_hz) * math.pow(ratio, f64(i + 1) * inv_count)
		if f_lo >= nyquist {
			out[i] = analysis.MIN_DB
			continue
		}
		f_hi = min(f_hi, nyquist)
		b_lo := f_lo * bin_scale
		b_hi := f_hi * bin_scale
		lo := max(1, int(math.ceil(b_lo)))
		hi := min(analysis.BINS - 1, int(math.floor(b_hi)))
		val: f32
		if lo <= hi {
			val = analysis.MIN_DB
			for k in lo ..= hi {
				val = max(val, spec.db[k])
			}
		} else {
			mid := clamp(0.5 * (b_lo + b_hi), 1.0, f64(analysis.BINS - 1))
			k0 := int(math.floor(mid))
			k1 := min(analysis.BINS - 1, k0 + 1)
			t := f32(mid - f64(k0))
			val = spec.db[k0] + (spec.db[k1] - spec.db[k0]) * t
		}
		out[i] = val if baseline_is_finite(val) && val >= analysis.MIN_DB else analysis.MIN_DB
	}
}

// Quantized checksum (0.001 dB / 0.01 Hz) prevents dead-code elimination while
// reflecting meaningful output agreement across floating-point rounding variants.
fold_output :: proc(h: u64, spec: ^analysis.Spectrum, bands: []f32) -> u64 {
	acc := h
	mix :: proc(a: u64, v: u64) -> u64 {
		return (a ~ v) * 1099511628211
	}
	acc = mix(acc, u64(spec.peak_bin))
	acc = mix(acc, u64(i64(math.round(f64(spec.peak_db) * 1000.0))))
	acc = mix(acc, u64(i64(math.round(f64(spec.peak_hz) * 100.0))))
	for b in bands {
		acc = mix(acc, u64(i64(math.round(f64(b) * 1000.0))))
	}
	return acc
}

summarize :: proc(times: []i64, checksum: u64) -> Bench_Stats {
	total: i64 = 0
	for dt in times {total += dt}
	slice.sort(times)
	n := len(times)
	return Bench_Stats {
		p50 = times[(n - 1) / 2],
		p95 = times[(n * 95 - 1) / 100],
		p99 = times[(n * 99 - 1) / 100],
		max_ns = times[n - 1],
		total_ns = total,
		iters = n,
		checksum = checksum,
	}
}

print_row :: proc(label: string, st: Bench_Stats) {
	pct_120hz := 100.0 * f64(st.p50) / f64(DEADLINE_120HZ_NS)
	fmt.printf(
		"%-28s %8d %8d %8d %8d  %6.2f%%  %016x\n",
		label,
		st.p50,
		st.p95,
		st.p99,
		st.max_ns,
		pct_120hz,
		st.checksum,
	)
}

main :: proc() {
	smoke := false
	for arg in os.args[1:] {
		if arg == "--smoke" {smoke = true}
	}
	iters := 128 if smoke else 2000
	warm := 32 if smoke else 128

	pool := build_polyphase_pool()
	defer delete(pool)

	times := make([]i64, iters)
	defer delete(times)

	base_scratch := new(Baseline_Scratch)
	defer free(base_scratch)
	scratch := new(analysis.Scratch)
	defer free(scratch)
	spec := new(analysis.Spectrum)
	defer free(spec)
	ref_spec := new(analysis.Spectrum)
	defer free(ref_spec)
	bands: [BANDS]f32
	ref_bands: [BANDS]f32

	fmt.printf(
		"Sig spectrum benchmark · %d Hz stereo · %d frames · %d log bands · iters=%d\n",
		RATE,
		analysis.SIZE,
		BANDS,
		iters,
	)
	fmt.printf(
		"%-28s %8s %8s %8s %8s  %7s  %s\n",
		"variant",
		"p50 ns",
		"p95 ns",
		"p99 ns",
		"max ns",
		"120Hz%",
		"checksum",
	)

	// Before: verbatim trig-per-FFT baseline + original log_bins.
	{
		checksum: u64 = 14695981039346656037
		saved_alloc, saved_temp := context.allocator, context.temp_allocator
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		for i in 0 ..< warm {
			frame := pool[i % len(pool)][:]
			baseline_analyze(base_scratch, frame, RATE, spec)
			baseline_log_bins(spec, bands[:])
		}
		for i in 0 ..< iters {
			frame := pool[i % len(pool)][:]
			t0 := time.tick_now()
			baseline_analyze(base_scratch, frame, RATE, spec)
			baseline_log_bins(spec, bands[:])
			times[i] = i64(time.tick_diff(t0, time.tick_now()))
			checksum = fold_output(checksum, spec, bands[:])
		}
		context.allocator, context.temp_allocator = saved_alloc, saved_temp
		before := summarize(times, checksum)
		print_row("before (trig/FFT+pow/band)", before)

		// One-time Scratch table preparation (zero heap allocations).
		t_init0 := time.tick_now()
		analysis.scratch_init(scratch)
		init_ns := i64(time.tick_diff(t_init0, time.tick_now()))

		// After: analysis.analyze + analysis.log_bins (zero allocations in hot loop).
		checksum_after: u64 = 14695981039346656037
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		for i in 0 ..< warm {
			frame := pool[i % len(pool)][:]
			analysis.analyze(scratch, frame, RATE, spec)
			analysis.log_bins(spec, bands[:])
		}
		for i in 0 ..< iters {
			frame := pool[i % len(pool)][:]
			t0 := time.tick_now()
			analysis.analyze(scratch, frame, RATE, spec)
			analysis.log_bins(spec, bands[:])
			times[i] = i64(time.tick_diff(t0, time.tick_now()))
			checksum_after = fold_output(checksum_after, spec, bands[:])
		}
		context.allocator, context.temp_allocator = saved_alloc, saved_temp
		after := summarize(times, checksum_after)
		print_row("after (precomputed Scratch)", after)

		// Verify numerical agreement across the entire polyphase pool.
		max_bin_diff: f32 = 0
		max_band_diff: f32 = 0
		max_hz_diff: f32 = 0
		for w in 0 ..< len(pool) {
			frame := pool[w][:]
			baseline_analyze(base_scratch, frame, RATE, ref_spec)
			baseline_log_bins(ref_spec, ref_bands[:])
			analysis.analyze(scratch, frame, RATE, spec)
			analysis.log_bins(spec, bands[:])
			max_hz_diff = max(max_hz_diff, math.abs(spec.peak_hz - ref_spec.peak_hz))
			for k in 0 ..< analysis.BINS {
				max_bin_diff = max(max_bin_diff, math.abs(spec.db[k] - ref_spec.db[k]))
			}
			for b in 0 ..< BANDS {
				max_band_diff = max(max_band_diff, math.abs(bands[b] - ref_bands[b]))
			}
		}
		speedup := f64(before.p50) / f64(max(1, after.p50))
		fmt.printf(
			"scratch_init=%d ns  speedup=%.2fx (p50)  max_bin_diff=%.6g dB  max_band_diff=%.6g dB  max_hz_diff=%.6g Hz\n",
			init_ns,
			speedup,
			max_bin_diff,
			max_band_diff,
			max_hz_diff,
		)
	}
}
