package analysis_tests

import "../../src/analysis"
import "core:strings"
import "core:testing"

@(test)
loopback_stereo :: proc(t: ^testing.T) {
	reference := analysis.loopback_reference()
	defer delete(reference)
	take := make([]i16, len(reference))
	defer delete(take)
	// Unequal cable delays, a sub-sample low pass, attenuation, inversion,
	// DC and low-level periodic noise. All samples are synthesized.
	for i in 1 ..< analysis.LOOPBACK_FRAMES - 240 {
		for side in 0 ..< 2 {
			j := 2 * i + side
			filtered := (3 * reference[j] + reference[j - 2]) / 16
			noise := i16((i * 17 + side * 5) % 19) - 6
			take[j + 2 * (237 + 2 * side)] = noise + (-filtered if side == 0 else filtered)
		}
	}
	rows, delay, why := analysis.measure_loopback(take, 48000, 2)
	defer delete(rows)
	if !testing.expect(t, why == "" && len(rows) == 2, why) {return}
	testing.expect_value(t, delay, 238)
	for row, i in rows {
		testing.expect_value(t, row.input_channel, i + 1)
		testing.expect_value(t, row.output_channel, i + 1)
		testing.expect_value(t, row.inverted, i == 0)
		testing.expect_value(t, row.spread_frames, 0)
		testing.expect_value(t, row.delay_frames, 237 + 2 * i)
		testing.expect(t, row.min_correlation > 0.97 && row.min_correlation <= 1)
	}
}

@(test)
loopback_bounds :: proc(t: ^testing.T) {
	reference := analysis.loopback_reference()
	defer delete(reference)
	take := make([]i16, analysis.LOOPBACK_FRAMES)
	defer delete(take)
	for shift in ([?]int{-48_001, -48_000, -1, 0, 1, 48_000, 48_001}) {
		for &v, i in take {
			j := i - shift
			v = reference[j * 2 + 1] if j >= 0 && j < len(take) else 0
		}
		rows, delay, why := analysis.measure_loopback(take, 48000, 1, 2)
		defer delete(rows)
		if abs(shift) > 48000 {
			testing.expect(t, rows == nil && strings.contains(why, "correction range"), why)
		} else if testing.expect(t, why == "" && len(rows) == 1, why) {
			testing.expect_value(t, rows[0].output_channel, 2)
			testing.expect_value(t, delay, shift)
		}
	}
	for n in ([?]int{0, 1, 11, len(take) - 1}) {
		rows, _, why := analysis.measure_loopback(take[:n], 48000, 2)
		testing.expect(t, rows == nil && why != "")
	}
}

@(test)
loopback_probe_consistency :: proc(t: ^testing.T) {
	reference := analysis.loopback_reference()
	defer delete(reference)
	take := make([]i16, analysis.LOOPBACK_FRAMES)
	defer delete(take)
	for mode in 0 ..< 4 {
		for &v in take {v = 0}
		// Identify the bursts by their boundaries, not internal constants.
		burst := -1
		for i in 1 ..< len(take) {
			v := reference[2 * i]
			if v == 0 {continue}
			if reference[2 * i - 2] == 0 {burst += 1}
			if mode == 2 && burst == 2 {v = -v}
			if mode == 3 && burst == 3 {continue}
			shift := 100 + burst * (6 if mode == 1 else 1)
			take[i + shift] = v
		}
		rows, delay, why := analysis.measure_loopback(take, 48000, 1, 1)
		defer delete(rows)
		switch mode {
		case 0:
			if !testing.expect(t, why == "" && len(rows) == 1, why) {return}
			testing.expect_value(t, delay, 102)
			testing.expect_value(t, rows[0].spread_frames, 4)
			testing.expect_value(t, rows[0].probe_frames, [5]int{100, 101, 102, 103, 104})
		case 1:
			testing.expect(t, rows == nil && strings.contains(why, "clocks"), why)
		case 2:
			testing.expect(t, rows == nil && strings.contains(why, "polarity"), why)
		case 3:
			testing.expect(t, rows == nil && strings.contains(why, "missing"), why)
		}
	}
}
