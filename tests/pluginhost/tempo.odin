package fixture_entry

// Reserved 11/8 test at 48 kHz. Check the actual host calls against
// hand-counted frames, including a change exactly on the second bar.
// This fixture deliberately shares no clock code with Sig.
tempo_map :: proc "contextless" (
	steady, project: i64,
	n: int,
	tempo, beat, bar, first, last: f64,
	playing, cycle: bool,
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
	want := (f64(tick) + f64(frame - start) / f64(width)) / 960
	if tempo != f64(bpm) ||
	   abs(beat - want) > 1e-9 ||
	   bar != f64(i64(want / 5.5)) * 5.5 ||
	   playing && n > next - frame {return false}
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
