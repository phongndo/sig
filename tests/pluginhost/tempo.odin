package fixture_entry

// Reserved 11/8 and mixed-meter tests at 48 kHz. Check native calls against
// hand-counted frames, including a change exactly on the second bar.
// This fixture deliberately shares no clock code with Sig.
tempo_map :: proc "contextless" (
	steady, project: i64,
	n: int,
	tempo, beat, bar, first, last: f64,
	playing, cycle: bool,
	numerator, denominator: int,
	number := -1,
) -> bool {
	tick, start, width, bpm, next := 0, 0, 25, 120, 75
	frame := int(project)
	switch {
	case frame >= 105735:
		tick, start, width, bpm, next = 5280, 105735, 25, 120, max(int)
	case frame >= 275:
		tick, start, width, bpm, next = 7, 275, 20, 150, 105735
	case frame >= 75:
		tick, start, width, bpm, next = 3, 75, 50, 60, 275
	}
	// A separate v4 score keeps the same meter points at 128 BPM
	// (375/16 frames per tick) with no tempo points.
	if tempo == 128 {
		tick, bpm, next = (16 * frame + 7) / 375, 128, max(int)
		start = (375 * tick + 8) / 16
		width = (375 * (tick + 1) + 8) / 16 - start
	}
	want := (f64(tick) + f64(frame - start) / f64(width)) / 960
	if tempo != f64(bpm) || abs(beat - want) > 1e-9 || playing && n > next - frame {return false}
	if numerator == 11 {
		if denominator != 8 ||
		   bar != f64(i64(want / 5.5)) * 5.5 ||
		   number >= 0 && number != int(want / 5.5) {return false}
	} else {
		// 13/8 pickup, a one-tick 9/16, a short 15/4, then two
		// differently sized 13/16 bars followed by regular 9/8.
		actual := int(want * 960 + 1e-8)
		b, left, end, top, bottom := 0, 0, 3, 13, 8
		switch {
		case actual >= 5280:
			k := (actual - 5280) / 4320
			b, left, end, top, bottom = 5 + k, 5280 + k * 4320, 9600 + k * 4320, 9, 8
		case actual >= 3127:
			b, left, end, top, bottom = 4, 3127, 5280, 13, 16
		case actual >= 7:
			b, left, end, top, bottom = 3, 7, 3127, 13, 16
		case actual >= 4:
			b, left, end, top, bottom = 2, 4, 7, 15, 4
		case actual >= 3:
			b, left, end, top, bottom = 1, 3, 4, 9, 16
		}
		if top != numerator ||
		   bottom != denominator ||
		   number >= 0 && number != b ||
		   abs(bar - f64(left) / 960) > 1e-9 {return false}
		cut := (end * 375 + 8) / 16 if tempo == 128 else start + (end - tick) * width
		if playing && frame + n > cut {return false}
	}
	if cycle {
		if last == 5.5 {
			// The bar-loop probe wraps after 48 samples. The native clock
			// continues through the jump while the project returns to tick 3.
			return(
				playing &&
				frame == 75 + (105612 + int(steady)) % 105660 &&
				n <= 105735 - frame &&
				abs(first - 3.0 / 960) < 1e-9 \
			)
		}
		// Live worker starts 48 frames before the first tempo change.
		return(
			playing &&
			frame == 25 + (2 + int(steady)) % 183 &&
			n <= 208 - frame &&
			abs(first - 1.0 / 960) < 1e-9 &&
			abs(last - 5.66 / 960) < 1e-9 \
		)
	}
	return true
}

// Reserved signatures only. Ordinary 4/4 and 7/8 probes keep their own checks.
mapped_signature :: proc "contextless" (numerator: int) -> bool {
	return numerator == 11 || numerator == 13 || numerator == 15 || numerator == 9
}
