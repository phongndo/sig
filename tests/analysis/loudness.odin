package analysis_tests

import "../../src/analysis"
import "core:math"
import "core:testing"

@(private = "file")
tone :: proc(buf: [][2]f32, rate: int, amplitude: f64 = 0.1) {
	for &frame, i in buf {
		sample := f32(amplitude * math.sin(2 * math.PI * 1000 * f64(i) / f64(rate)))
		frame = {sample, sample}
	}
}

@(private = "file")
measure :: proc(
	t: ^testing.T,
	rate: int,
	buf: [][2]f32,
	chunk: int = 0,
) -> analysis.Loudness_Report {
	m: analysis.Loudness_Meter
	testing.expect(t, analysis.loudness_init(&m, rate))
	analysis.loudness_append(&m, nil)
	step := chunk if chunk > 0 else max(1, len(buf))
	for i := 0; i < len(buf); i += step {
		analysis.loudness_append(&m, buf[i:min(i + step, len(buf))])
	}
	r := analysis.loudness_finish(&m)
	testing.expect_value(t, r.frames, len(buf))
	testing.expect_value(t, r.peak.analyzed, len(buf))
	analysis.loudness_append(&m, buf)
	testing.expect_value(t, analysis.loudness_finish(&m), r)
	return r
}

@(test)
loudness_reference_filters :: proc(t: ^testing.T) {
	l: analysis.Loudness_Levels
	testing.expect(t, !analysis.loudness_levels_init(&l, 7999))
	testing.expect(t, !analysis.loudness_levels_init(&l, 192001))
	testing.expect(t, analysis.loudness_levels_init(&l, 48000))
	// ITU-R BS.1770 Annex 1, first and second stage at 48 kHz.
	testing.expect(t, abs(l.shelf.b0 - 1.53512485958697) < 1e-12)
	testing.expect(t, abs(l.shelf.b1 + 2.69169618940638) < 1e-12)
	testing.expect(t, abs(l.shelf.b2 - 1.19839281085285) < 1e-12)
	testing.expect(t, abs(l.shelf.a1 + 1.69065929318241) < 1e-12)
	testing.expect(t, abs(l.shelf.a2 - 0.73248077421585) < 1e-12)
	testing.expect(t, l.rlb.b0 == 1 && l.rlb.b1 == -2 && l.rlb.b2 == 1)
	testing.expect(t, abs(l.rlb.a1 + 1.99004745483398) < 1e-12)
	testing.expect(t, abs(l.rlb.a2 - 0.99007225036621) < 1e-12)
}

@(test)
loudness_complete_windows_and_silence :: proc(t: ^testing.T) {
	rate :: 11025
	buf := make([][2]f32, rate * 3)
	defer delete(buf)
	for n in ([]int{0, 1, len(buf)}) {
		r := measure(t, rate, buf[:n])
		testing.expect(t, r.integrated_lufs == nil && r.true_peak_dbtp == nil)
		testing.expect(t, r.momentary_max_lufs == nil && r.short_term_max_lufs == nil)
		testing.expect_value(t, r.gated_blocks, 0)
	}
	tone(buf, rate)
	before := measure(t, rate, buf[:rate * 4 / 10 - 1])
	testing.expect(t, before.integrated_lufs == nil && before.momentary_max_lufs == nil)
	testing.expect(t, before.true_peak_dbtp != nil)
	start := measure(t, rate, buf[:rate * 4 / 10])
	testing.expect_value(t, start.blocks, 1)
	testing.expect_value(t, start.gated_blocks, 1)
	testing.expect(
		t,
		start.integrated_lufs != nil && start.integrated_lufs == start.momentary_max_lufs,
	)
	partial := measure(t, rate, buf[:3 * rate - 1])
	testing.expect(t, partial.short_term_max_lufs == nil)
	testing.expect_value(t, partial.blocks, 26)
	full := measure(t, rate, buf, 37)
	testing.expect_value(t, full.blocks, 27)
	testing.expect(t, full.short_term_max_lufs != nil)
}

@(test)
loudness_stereo_tone_and_gates :: proc(t: ^testing.T) {
	rate :: 48000
	buf := make([][2]f32, 4 * rate)
	defer delete(buf)
	tone(buf, rate)
	base := measure(t, rate, buf)
	testing.expect_value(t, base.gated_blocks, 37)
	for level in ([4]Maybe(f64){base.integrated_lufs, base.momentary_max_lufs, base.short_term_max_lufs, base.true_peak_dbtp}) {
		testing.expect(t, abs(level.(f64) + 20) < 0.05)
	}
	for &frame in buf[:rate] {frame[1] = 0}
	left := measure(t, rate, buf[:rate])
	testing.expect(
		t,
		abs(base.integrated_lufs.(f64) - left.integrated_lufs.(f64) - 3.0103) < 0.001,
	)

	// A -50 LUFS half remains above the absolute gate, but falls below
	// the relative gate. Three transition blocks still straddle the cut.
	tone(buf[:2 * rate], rate)
	tone(buf[2 * rate:], rate, 0.003162277660168)
	gated := measure(t, rate, buf)
	testing.expect_value(t, gated.blocks, 37)
	testing.expect_value(t, gated.gated_blocks, 20)
	testing.expect(
		t,
		abs(gated.integrated_lufs.(f64) - base.integrated_lufs.(f64) + 0.3386) < 0.01,
	)

	tone(buf[:rate], rate, 0.0001)
	quiet := measure(t, rate, buf[:rate])
	testing.expect_value(t, quiet.gated_blocks, 0)
	testing.expect(t, quiet.integrated_lufs == nil && quiet.momentary_max_lufs.(f64) < -70)
}

@(test)
loudness_partition_and_rates :: proc(t: ^testing.T) {
	for rate in ([]int{8000, 11025, 44100, 48000, 96000, 192000}) {
		buf := make([][2]f32, rate / 2 + 13)
		defer delete(buf)
		tone(buf, rate)
		full := measure(t, rate, buf)
		testing.expect_value(t, full.blocks, 2)
		testing.expect_value(t, full.gated_blocks, 2)
		testing.expect_value(t, measure(t, rate, buf, 1 if rate == 8000 else 137), full)
		testing.expect(t, abs(full.integrated_lufs.(f64) + 20) < 0.5)
	}
}

@(test)
loudness_intersample_peak :: proc(t: ^testing.T) {
	buf: [512][2]f32
	for &frame, i in buf {
		v := math.sin(math.PI * (f64(i) + 0.5) / 2)
		window := min(1.0, f64(min(i, len(buf) - 1 - i)) / 96)
		frame[1] = f32(v * window)
	}
	result := measure(t, 48000, buf[:])
	testing.expect_value(t, result.peak.channel, 1)
	testing.expect(t, result.peak.sample_peak < 0.71 && result.peak.peak > 0.99)
	testing.expect(t, abs(result.true_peak_dbtp.(f64)) < 0.05)
}

@(test)
loudness_curve_and_bounds :: proc(t: ^testing.T) {
	rate :: 8000
	m: analysis.Loudness_Meter
	testing.expect(t, analysis.loudness_init(&m, rate))
	buf: [rate][2]f32
	tone(buf[:], rate)
	buf[0] = {math.nan_f32(), math.inf_f32(1)}
	analysis.loudness_append(&m, buf[:])
	r := analysis.loudness_finish(&m)
	testing.expect_value(t, r.peak.invalid, 2)
	testing.expect_value(t, r.blocks, 7)
	peak: f64
	for power in m.power[:r.blocks] {peak = max(peak, power)}
	testing.expect_value(t, analysis.loudness_lufs(peak), r.momentary_max_lufs)

	// A reset clears all timing and filter state. Appending beyond the
	// offline limit fails the whole measurement instead of truncating.
	testing.expect(t, analysis.loudness_init(&m, rate))
	testing.expect_value(t, m.levels.frames, 0)
	m.levels.frames = rate * 600
	analysis.loudness_append(&m, buf[:1])
	testing.expect(t, m.failed)
	testing.expect_value(t, analysis.loudness_finish(&m), analysis.Loudness_Report{})
}
