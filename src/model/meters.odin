package model

// Each change starts a new bar. The previous bar may be shorter than its
// written signature. Absolute ticks stay fixed even after a prior edit.
MAX_METER_POINTS :: 4096

Meter_Point :: struct {
	tick, numerator, denominator: int,
	bar:                          int `json:"-"`, // derived one-based bar number, never trusted from disk
}

Meter_Map :: struct {
	base:   Meter,
	points: []Meter_Point,
}

// Half-open span. Number zero marks an invalid request. The last bar can
// extend past MAX_TICK, but grid_tick never returns a tick beyond it.
Bar :: struct {
	number, start, end, beat_ticks: int,
	meter:                          Meter,
}

meter_map :: proc "contextless" (p: ^Project) -> Meter_Map {
	if p == nil {return {}}
	return {resolved_meter(p.meter), p.meter_points}
}

@(private)
check_meters :: proc "contextless" (m: Meter_Map, indexed: bool) -> bool {
	length := bar_ticks(m.base)
	if length <= 0 || len(m.points) > MAX_METER_POINTS {return false}
	start, number := 0, 1
	for &pt in m.points {
		if pt.tick <= start || pt.tick >= MAX_TICK {return false}
		number += (pt.tick - start + length - 1) / length
		if indexed && pt.bar != number {return false}
		meter := Meter{pt.numerator, pt.denominator}
		if !valid_meter(meter) {return false}
		length = bar_ticks(meter)
		start = pt.tick
		if !indexed {pt.bar = number}
	}
	return true
}

// Only call on owned, unpublished points. Discard the draft on failure.
index_meters :: proc "contextless" (m: Meter_Map) -> bool {
	return check_meters(m, false)
}

valid_meters :: proc "contextless" (m: Meter_Map) -> bool {
	return check_meters(m, true)
}

// Upper bound minus one. The base segment at tick zero has index -1.
meter_index :: proc "contextless" (m: Meter_Map, tick: int) -> int {
	lo, hi := 0, len(m.points)
	for lo < hi {
		mid := (lo + hi) / 2
		if m.points[mid].tick <= tick {lo = mid + 1} else {hi = mid}
	}
	return lo - 1
}

@(private)
signature_at :: proc "contextless" (m: Meter_Map, i: int) -> Meter {
	if i < 0 {return resolved_meter(m.base)}
	return {m.points[i].numerator, m.points[i].denominator}
}

meter_at :: proc "contextless" (m: Meter_Map, tick: int) -> Meter {
	return signature_at(m, meter_index(m, tick))
}

@(private)
meter_bar :: proc "contextless" (m: Meter_Map, i, tick, number: int) -> Bar {
	meter := signature_at(m, i)
	length := bar_ticks(meter)
	if length <= 0 {return {}}
	first, pos := 0, 1
	if i >= 0 {first, pos = m.points[i].tick, m.points[i].bar}
	offset := number - pos if number > 0 else (tick - first) / length
	start := first + offset * length
	if start > MAX_TICK || offset < 0 {return {}}
	end := start + length
	if i + 1 < len(m.points) {end = min(end, m.points[i + 1].tick)}
	return {pos + offset, start, end, beat_ticks(meter), meter}
}

bar_at :: proc "contextless" (m: Meter_Map, tick: int) -> Bar {
	if tick < 0 || tick > MAX_TICK {return {}}
	return meter_bar(m, meter_index(m, tick), tick, 0)
}

bar_number :: proc "contextless" (m: Meter_Map, number: int) -> Bar {
	if number < 1 || number > MAX_TICK + 1 {return {}}
	lo, hi := 0, len(m.points)
	for lo < hi {
		mid := (lo + hi) / 2
		if m.points[mid].bar <= number {lo = mid + 1} else {hi = mid}
	}
	return meter_bar(m, lo - 1, 0, number)
}

// A truncated beat has no positions after the next downbeat.
grid_tick :: proc "contextless" (m: Meter_Map, number, beat, subtick: int) -> int {
	b := bar_number(m, number)
	if b.number == 0 ||
	   beat <= 0 ||
	   beat > b.meter.numerator ||
	   subtick < 0 ||
	   subtick >= b.beat_ticks {return -1}
	at := b.start + (beat - 1) * b.beat_ticks + subtick
	return at if at < b.end && at <= MAX_TICK else -1
}
