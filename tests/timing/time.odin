package timing_test

import model "../../src/model"
import "core:testing"

import "core:math/rand"

@(private)
rng_range :: proc(r: ^rand.Default_Random_State, lo, hi: int) -> int {
	return rand.int_range(lo, hi + 1, rand.default_random_generator(r))
}

// Verifies exact round-half-up against the rational (tick * 60000 * rate) / (tempo_milli * PPQ):
//   (2*f - 1) * denom <= 2 * num < (2*f + 1) * denom.
@(private)
is_exact_round_half_up :: proc(got, tick, tempo_milli, rate: int) -> bool {
	if got < 0 {
		return false
	}
	num := i128(tick) * 60000 * i128(rate)
	denom := i128(tempo_milli) * model.PPQ
	f := i128(got)
	two_num := 2 * num
	return (2 * f - 1) * denom <= two_num && two_num < (2 * f + 1) * denom
}

@(private)
decompose_tick :: proc(tick: int) -> (bar, beat, subtick: int) {
	bar = tick / model.BAR + 1
	rem := tick % model.BAR
	beat = rem / model.PPQ + 1
	subtick = rem % model.PPQ
	return
}

@(test)
test_frame_exact_round_half_up_property :: proc(t: ^testing.T) {
	rates := [?]int {
		8_000,
		8_001,
		11_025,
		22_050,
		32_000,
		44_100,
		44_101,
		48_000,
		88_200,
		96_000,
		176_400,
		191_999,
		192_000,
	}
	tempos := [?]int {
		20_000,
		20_001,
		33_333,
		60_000,
		66_667,
		99_999,
		120_000,
		123_457,
		125_000,
		137_500,
		174_999,
		250_031,
		399_999,
		400_000,
	}
	fixed_ticks := [?]int {
		0,
		1,
		2,
		7,
		16,
		model.PPQ / 3,
		model.PPQ - 1,
		model.PPQ,
		model.BAR,
		1_000_000,
		500_000_000,
		model.MAX_TICK - 1,
		model.MAX_TICK,
	}

	for rate in rates {
		for tempo in tempos {
			testing.expect_value(t, model.frame(0, tempo, rate), 0)
			for tick in fixed_ticks {
				got := model.frame(tick, tempo, rate)
				testing.expectf(
					t,
					is_exact_round_half_up(got, tick, tempo, rate),
					"frame(%d, %d, %d) = %d violated exact round-half-up",
					tick,
					tempo,
					rate,
					got,
				)
			}
		}
	}

	// Deterministic random sweep across the entire valid domain.
	rng := rand.create_u64(0x51a0_0001)
	for _ in 0 ..< 2000 {
		tick := rng_range(&rng, 0, model.MAX_TICK)
		tempo := rng_range(&rng, 20_000, 400_000)
		rate := rng_range(&rng, 8_000, 192_000)
		got := model.frame(tick, tempo, rate)
		testing.expectf(
			t,
			is_exact_round_half_up(got, tick, tempo, rate),
			"random frame(%d, %d, %d) = %d violated exact round-half-up",
			tick,
			tempo,
			rate,
			got,
		)
	}
}

@(test)
test_frame_fractional_rounding_boundaries :: proc(t: ^testing.T) {
	// An unusually fine fractional step around 0.5.
	// (125 * 8001) / (2 * 250_031) = 1_000_125 / 500_062 = 2 + 1/500_062 frames/tick.
	// At tick = 250_031, exact value is 500_062.5 (even integer + 0.5 -> must round half-up to 500_063).
	testing.expect_value(t, model.frame(250_030, 250_031, 8_001), 500_060)
	testing.expect_value(t, model.frame(250_031, 250_031, 8_001), 500_063)
	testing.expect_value(t, model.frame(250_032, 250_031, 8_001), 500_065)

	// Standard 120 BPM @ 44.1 kHz: 735/32 = 22.96875 frames/tick.
	// tick=15 -> 344.53125, tick=16 -> 367.5 (odd + 0.5), tick=17 -> 390.46875,
	// tick=32 -> 735.0, tick=48 -> 1102.5 (even + 0.5).
	testing.expect_value(t, model.frame(15, 120_000, 44_100), 345)
	testing.expect_value(t, model.frame(16, 120_000, 44_100), 368)
	testing.expect_value(t, model.frame(17, 120_000, 44_100), 390)
	testing.expect_value(t, model.frame(32, 120_000, 44_100), 735)
	testing.expect_value(t, model.frame(48, 120_000, 44_100), 1103)

	// Minimum frames/tick in the valid domain: 400 BPM @ 8 kHz = 1.25 frames/tick.
	testing.expect_value(t, model.frame(0, 400_000, 8_000), 0)
	testing.expect_value(t, model.frame(1, 400_000, 8_000), 1)
	testing.expect_value(t, model.frame(2, 400_000, 8_000), 3) // 2.5 -> 3
	testing.expect_value(t, model.frame(3, 400_000, 8_000), 4) // 3.75 -> 4
	testing.expect_value(t, model.frame(4, 400_000, 8_000), 5)

	// Absolute conversion avoids cumulative rounding drift:
	// 125 BPM @ 45 kHz is exactly 22.5 frames/tick.
	single := model.frame(1, 125_000, 45_000)
	testing.expect_value(t, single, 23)
	testing.expect_value(t, model.frame(2, 125_000, 45_000), 45)
	testing.expect_value(t, model.frame(1_000, 125_000, 45_000), 22_500)
	testing.expect(t, single * 1_000 != model.frame(1_000, 125_000, 45_000))

	// Triplet subdivisions (PPQ = 960 is divisible by 3) stay exact at 120 BPM @ 48 kHz.
	testing.expect_value(t, model.frame(model.PPQ / 3, 120_000, 48_000), 8_000)
	testing.expect_value(t, model.frame(2 * (model.PPQ / 3), 120_000, 48_000), 16_000)
	testing.expect_value(t, model.frame(model.PPQ, 120_000, 48_000), 24_000)
}

@(test)
test_frame_long_durations_monotonicity_and_scaling :: proc(t: ^testing.T) {
	// Long-duration anchors up to MAX_TICK.
	// Note: MAX_TICK * 60000 * 192_000 = 1.152e19 > max(i64), exercising i128 arithmetic.
	testing.expect_value(t, model.frame(model.MAX_TICK, 20_000, 192_000), 600_000_000_000)
	testing.expect_value(t, model.frame(model.MAX_TICK, 400_000, 8_000), 1_250_000_000)
	testing.expect_value(t, model.frame(model.MAX_TICK, 120_000, 48_000), 25_000_000_000)
	testing.expect_value(t, model.frame(model.MAX_TICK, 120_000, 44_100), 22_968_750_000)

	// 100,000 bars at 120 BPM @ 48 kHz = 200,000 seconds = 9,600,000,000 frames.
	bar_100k := model.position(100_001, 1, 0)
	testing.expect_value(t, bar_100k, 100_000 * model.BAR)
	testing.expect_value(t, model.frame(bar_100k, 120_000, 48_000), 9_600_000_000)

	rng := rand.create_u64(0x51a0_0002)
	for _ in 0 ..< 1000 {
		tempo := rng_range(&rng, 20_000, 400_000)
		rate := rng_range(&rng, 8_000, 192_000)

		// Strict monotonicity in tick: min frames/tick is 1.25 > 1, so adjacent ticks never collide.
		tick := rng_range(&rng, 0, model.MAX_TICK - 1)
		f0 := model.frame(tick, tempo, rate)
		f1 := model.frame(tick + 1, tempo, rate)
		testing.expectf(
			t,
			f0 >= 0 && f1 > f0,
			"expected frame(%d)=%d < frame(%d)=%d (tempo=%d, rate=%d)",
			tick,
			f0,
			tick + 1,
			f1,
			tempo,
			rate,
		)

		// Near-additivity (zero cumulative drift): |frame(a+b) - (frame(a) + frame(b))| <= 1.
		a := rng_range(&rng, 0, model.MAX_TICK)
		b := rng_range(&rng, 0, model.MAX_TICK - a)
		fa := model.frame(a, tempo, rate)
		fb := model.frame(b, tempo, rate)
		fab := model.frame(a + b, tempo, rate)
		diff := fab - (fa + fb)
		testing.expectf(
			t,
			diff >= -1 && diff <= 1,
			"additivity drift %d for a=%d, b=%d, tempo=%d, rate=%d",
			diff,
			a,
			b,
			tempo,
			rate,
		)

		// Monotonicity in rate (non-decreasing) and tempo (non-increasing).
		r1 := rng_range(&rng, 8_000, 191_999)
		r2 := rng_range(&rng, r1 + 1, 192_000)
		testing.expect(t, model.frame(tick, tempo, r1) <= model.frame(tick, tempo, r2))

		b1 := rng_range(&rng, 20_000, 399_999)
		b2 := rng_range(&rng, b1 + 1, 400_000)
		testing.expect(t, model.frame(tick, b1, rate) >= model.frame(tick, b2, rate))

		// Exact rational scaling invariances:
		// Doubling tempo and tick keeps frame identical; doubling tempo and rate keeps frame identical.
		small_tempo := rng_range(&rng, 20_000, 200_000)
		small_tick := rng_range(&rng, 0, model.MAX_TICK / 2)
		small_rate := rng_range(&rng, 8_000, 96_000)
		testing.expect_value(
			t,
			model.frame(small_tick * 2, small_tempo * 2, rate),
			model.frame(small_tick, small_tempo, rate),
		)
		testing.expect_value(
			t,
			model.frame(tick, small_tempo * 2, small_rate * 2),
			model.frame(tick, small_tempo, small_rate),
		)
	}
}

@(test)
test_frame_invalid_inputs_and_edge_cases :: proc(t: ^testing.T) {
	// Boundary validity checks.
	testing.expect(t, model.frame(0, 20_000, 8_000) == 0)
	testing.expect(t, model.frame(model.MAX_TICK, 20_000, 8_000) > 0)
	testing.expect(t, model.frame(model.MAX_TICK, 400_000, 192_000) > 0)

	invalid_ticks := [?]int{min(int), -1_000_000, -1, model.MAX_TICK + 1, max(int)}
	invalid_tempos := [?]int{min(int), -120_000, 0, 19_999, 400_001, max(int)}
	invalid_rates := [?]int{min(int), -48_000, 0, 7_999, 192_001, max(int)}

	for tick in invalid_ticks {
		testing.expect_value(t, model.frame(tick, 120_000, 48_000), -1)
	}
	for tempo in invalid_tempos {
		testing.expect_value(t, model.frame(model.PPQ, tempo, 48_000), -1)
	}
	for rate in invalid_rates {
		testing.expect_value(t, model.frame(model.PPQ, 120_000, rate), -1)
	}

	// Multiple simultaneous out-of-range inputs (including extreme int limits).
	for tick in invalid_ticks {
		for tempo in invalid_tempos {
			testing.expect_value(t, model.frame(tick, tempo, 48_000), -1)
		}
		for rate in invalid_rates {
			testing.expect_value(t, model.frame(tick, 120_000, rate), -1)
		}
	}
}

@(test)
test_position_bijection_and_ordering_property :: proc(t: ^testing.T) {
	// Exhaustive round-trip over the opening two bars and the final two bars up to MAX_TICK.
	for tick in 0 ..< 2 * model.BAR {
		bar, beat, sub := decompose_tick(tick)
		testing.expect_value(t, model.position(bar, beat, sub), tick)
	}
	for tick in (model.MAX_TICK - 2 * model.BAR) ..= model.MAX_TICK {
		bar, beat, sub := decompose_tick(tick)
		testing.expect_value(t, model.position(bar, beat, sub), tick)
	}

	// Carry and musical-unit step checks.
	testing.expect_value(t, model.position(1, 1, 0), 0)
	testing.expect_value(t, model.position(1, 1, model.PPQ - 1) + 1, model.position(1, 2, 0))
	testing.expect_value(t, model.position(1, 4, model.PPQ - 1) + 1, model.position(2, 1, 0))
	testing.expect_value(t, model.position(2, 1, 0), model.BAR)

	// Deterministic random bijection, carry, ordering, and position->frame composition.
	rng := rand.create_u64(0x51a0_0003)
	for _ in 0 ..< 1500 {
		t1 := rng_range(&rng, 0, model.MAX_TICK)
		t2 := rng_range(&rng, 0, model.MAX_TICK)
		b1, q1, s1 := decompose_tick(t1)
		b2, q2, s2 := decompose_tick(t2)

		p1 := model.position(b1, q1, s1)
		p2 := model.position(b2, q2, s2)
		testing.expect_value(t, p1, t1)
		testing.expect_value(t, p2, t2)

		lex_lt := b1 < b2 || (b1 == b2 && (q1 < q2 || (q1 == q2 && s1 < s2)))
		testing.expect_value(t, p1 < p2, lex_lt)

		if t1 + model.BAR <= model.MAX_TICK {
			testing.expect_value(t, model.position(b1 + 1, q1, s1) - p1, model.BAR)
		}

		// Composing valid position with frame preserves ordering.
		tempo := rng_range(&rng, 20_000, 400_000)
		rate := rng_range(&rng, 8_000, 192_000)
		f1 := model.frame(p1, tempo, rate)
		f2 := model.frame(p2, tempo, rate)
		testing.expect(t, f1 >= 0 && f2 >= 0)
		if p1 < p2 {
			testing.expect(t, f1 < f2)
		} else if p1 > p2 {
			testing.expect(t, f1 > f2)
		} else {
			testing.expect_value(t, f1, f2)
		}
	}
}

@(test)
test_position_invalid_and_max_tick_boundary :: proc(t: ^testing.T) {
	// Exact MAX_TICK decomposition: 1_000_000_000 = 260_416 * 3840 + 2 * 960 + 640.
	max_bar, max_beat, max_sub := decompose_tick(model.MAX_TICK)
	testing.expect_value(t, max_bar, 260_417)
	testing.expect_value(t, max_beat, 3)
	testing.expect_value(t, max_sub, 640)

	testing.expect_value(t, model.position(max_bar, max_beat, max_sub - 1), model.MAX_TICK - 1)
	testing.expect_value(t, model.position(max_bar, max_beat, max_sub), model.MAX_TICK)

	// Just past MAX_TICK inside the final partial bar.
	testing.expect_value(t, model.position(max_bar, max_beat, max_sub + 1), -1)
	testing.expect_value(t, model.position(max_bar, max_beat, model.PPQ - 1), -1)
	testing.expect_value(t, model.position(max_bar, 4, 0), -1)
	testing.expect_value(t, model.position(max_bar, 4, model.PPQ - 1), -1)
	testing.expect_value(t, model.position(max_bar + 1, 1, 0), -1)

	invalid_bars := [?]int{min(int), -100, -1, 0, max_bar + 1, 1_000_000_000, max(int)}
	invalid_beats := [?]int{min(int), -1, 0, 5, 16, max(int)}
	invalid_subs := [?]int {
		min(int),
		-1,
		model.PPQ,
		model.PPQ + 1,
		model.BAR,
		model.MAX_TICK,
		max(int),
	}

	for bar in invalid_bars {
		testing.expect_value(t, model.position(bar, 1, 0), -1)
	}
	for beat in invalid_beats {
		testing.expect_value(t, model.position(1, beat, 0), -1)
	}
	for sub in invalid_subs {
		testing.expect_value(t, model.position(1, 1, sub), -1)
	}

	// Extreme combinations must not overflow before rejecting, and frame propagates -1.
	bad := model.position(max(int), 4, model.PPQ - 1)
	testing.expect_value(t, bad, -1)
	testing.expect_value(t, model.frame(bad, 120_000, 48_000), -1)
}

// The display and remote controller must enter a tick on the exact frame
// used by the audio scheduler. At 120 BPM and 44100 Hz many ties are exact.
@(test)
tick_starts_on_rounded_frame :: proc(t: ^testing.T) {
	for rate in ([5]int{8000, 44100, 48000, 96000, 192000}) {
		for tempo in ([6]int{20000, 106000, 120000, 137531, 202240, 400000}) {
			for tick in ([10]int{1, 2, 16, 31, 32, 960, 3840, 724321, model.MAX_TICK - 1, model.MAX_TICK}) {
				f := model.frame(tick, tempo, rate)
				testing.expect_value(t, model.tick_at_frame(f - 1, tempo, rate), tick - 1)
				testing.expect_value(t, model.tick_at_frame(f, tempo, rate), tick)
			}
		}
	}
	testing.expect_value(t, model.tick_at_frame(-1, 120000, 48000), -1)
	testing.expect_value(t, model.tick_at_frame(1, 100, 48000), -1)
	testing.expect_value(t, model.tick_at_frame(1, 120000, 0), -1)
	testing.expect_value(t, model.tick_at_frame(max(int), 120000, 44100), model.MAX_TICK)
}
