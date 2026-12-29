package model

// A quarter always has PPQ ticks. The meter determines only the grid and
// downbeats. A project with a different signature retains absolute ticks.
Meter :: struct {
	numerator, denominator: int,
}

MAX_BAR_STEPS :: 64

valid_meter :: proc "contextless" (m: Meter) -> bool {
	if m.numerator < 1 || m.numerator > 16 {return false}
	switch m.denominator {
	case 2, 4, 8, 16:
		return m.numerator * 16 / m.denominator <= MAX_BAR_STEPS
	}
	return false
}

// Zero-initialized projects and legacy snapshots have common time.
// Commands and v10 disk manifests must supply a valid explicit signature.
resolved_meter :: proc "contextless" (m: Meter) -> Meter {
	return Meter{4, 4} if m == {} else m
}

beat_ticks :: proc "contextless" (m: Meter) -> int {
	meter := resolved_meter(m)
	if !valid_meter(meter) {return -1}
	return PPQ * 4 / meter.denominator
}

bar_ticks :: proc "contextless" (m: Meter) -> int {
	meter := resolved_meter(m)
	if !valid_meter(meter) {return -1}
	return PPQ * 4 / meter.denominator * meter.numerator
}
