package fixture_entry

// Native clock oracle for the 66.1 BPM worker test. One 7/8 bar lasts
// 100800000 / 661 frames. Bar 661 thus starts on an exact sample.
motion :: proc "contextless" (
	steady, project: i64,
	n: int,
	beat, bar, first, last: f64,
	playing, loop: bool,
) -> bool {
	BAR :: 100800000
	start, end, at := 0, 0, 0
	i := int(steady)
	switch {
	case i < 256:
		start, end = BAR, BAR + 128
		at = start + (80 + i) % 128
	case i < 384:
		at = BAR + 217
	case i < 512:
		start, end = BAR + 200, BAR + 273
		at = start + (57 + 256 + i - 384) % 73
	case i < 556:
		at = BAR - (556 - i)
		if n > BAR - at {return false}
	case:
		at = BAR
	}
	if project != i64(at) ||
	   loop != (end > 0) ||
	   playing != (loop || i >= 512 && i < 556) {return false}
	if loop && at + n > end {return false}
	want := f64(at * 661) / 28_800_000
	return(
		abs(beat - want) < 1e-9 &&
		bar == f64(i64(want / 3.5)) * 3.5 &&
		abs(first - f64(start * 661) / 28_800_000) < 1e-9 &&
		abs(last - f64(end * 661) / 28_800_000) < 1e-9 \
	)
}
