package model

MAX_TEMPO_POINTS :: 4096

Tempo_Point :: struct {
	tick, tempo_milli: int,
	elapsed:           i128 `json:"-"`, // derived absolute seconds in Q64
}

// Borrow immutable points from the same snapshot as the project. Prepare
// an owned slice once, before publication. Hot lookups assume a valid clock.
Clock :: struct {
	base_milli: int,
	points:     []Tempo_Point,
}

clock :: proc "contextless" (p: ^Project) -> Clock {
	if p == nil {return {}}
	return {p.tempo_milli, p.tempo_points}
}

@(private)
as_clock :: proc "contextless" (tempo: $T) -> Clock {
	when T == Clock {return tempo} else {return {base_milli = tempo}}
}

@(private)
Q64 :: i128(1) << 64

@(private)
valid_tempo :: proc "contextless" (milli: int) -> bool {
	return milli >= 20_000 && milli <= 400_000
}

// Keep fractional frames across change points, including exact half ties.
// Ceiling each nonnegative interval biases by less than a single Q64 unit.
// The numerator fits in 110 bits for the entire supported timeline.
@(private)
segment_time :: proc "contextless" (ticks, milli: int) -> i128 {
	denom := i128(milli) * PPQ
	return (i128(ticks) * 60_000 * Q64 + denom - 1) / denom
}

@(private)
check_tempos :: proc "contextless" (c: Clock, indexed: bool) -> bool {
	if !valid_tempo(c.base_milli) || len(c.points) > MAX_TEMPO_POINTS {return false}
	prior := Tempo_Point {
		tempo_milli = c.base_milli,
	}
	for point in c.points {
		if point.tick <= prior.tick || point.tick >= MAX_TICK || !valid_tempo(point.tempo_milli) {
			return false
		}
		if indexed &&
		   point.elapsed !=
			   prior.elapsed + segment_time(point.tick - prior.tick, prior.tempo_milli) {
			return false
		}
		prior = point
	}
	return true
}

// A rejected edit must not even leave a partially updated prefix behind.
index_tempos :: proc "contextless" (c: Clock) -> bool {
	if !check_tempos(c, false) {return false}
	prior := Tempo_Point {
		tempo_milli = c.base_milli,
	}
	for &point in c.points {
		point.elapsed = prior.elapsed + segment_time(point.tick - prior.tick, prior.tempo_milli)
		prior = point
	}
	return true
}

valid_clock :: proc "contextless" (c: Clock) -> bool {
	return check_tempos(c, true)
}

// Upper bound minus one. Index -1 represents the base segment at tick zero.
tempo_index :: proc "contextless" (c: Clock, tick: int) -> int {
	lo, hi := 0, len(c.points)
	for lo < hi {
		mid := (lo + hi) / 2
		if c.points[mid].tick <= tick {lo = mid + 1} else {hi = mid}
	}
	return lo - 1
}

@(private)
segment :: proc "contextless" (c: Clock, index: int) -> Tempo_Point {
	if index < 0 {return {tempo_milli = c.base_milli}}
	return c.points[index]
}

tempo_at :: proc "contextless" (c: Clock, tick: int) -> int {
	if tick < 0 || tick > MAX_TICK || !valid_tempo(c.base_milli) {return -1}
	return segment(c, tempo_index(c, tick)).tempo_milli
}

elapsed_at :: proc "contextless" (c: Clock, tick: int) -> i128 {
	if tick < 0 || tick > MAX_TICK || !valid_tempo(c.base_milli) {return -1}
	start := segment(c, tempo_index(c, tick))
	if !valid_tempo(start.tempo_milli) {return -1}
	return start.elapsed + segment_time(tick - start.tick, start.tempo_milli)
}

@(private)
frame_clock :: proc "contextless" (tick: int, c: Clock, rate: int) -> int {
	if len(c.points) == 0 {return frame_constant(tick, c.base_milli, rate)}
	if rate < 8000 || rate > 192000 {return -1}
	at := elapsed_at(c, tick)
	if at < 0 {return -1}
	return int((at * i128(rate) + Q64 / 2) >> 64)
}

// The largest fixed-point time rounding into this frame or earlier.
// Cap before shifting: at 20 BPM and 192 kHz even MAX_TICK is only
// 600 billion frames. The inverse product below then fits in 120 bits.
@(private)
time_limit :: proc "contextless" (sample_frame, rate: int) -> i128 {
	return (i128(min(sample_frame, MAX_TICK * 600)) * Q64 + Q64 / 2 - 1) / i128(rate)
}

@(private)
index_at_time :: proc "contextless" (c: Clock, limit: i128) -> int {
	lo, hi := 0, len(c.points)
	for lo < hi {
		mid := (lo + hi) / 2
		if c.points[mid].elapsed <= limit {lo = mid + 1} else {hi = mid}
	}
	return lo - 1
}

tempo_index_at_frame :: proc "contextless" (c: Clock, sample_frame, rate: int) -> int {
	if sample_frame < 0 || rate < 8000 || rate > 192000 || len(c.points) == 0 {return -1}
	return index_at_time(c, time_limit(sample_frame, rate))
}

@(private)
tick_at_frame_clock :: proc "contextless" (sample_frame: int, c: Clock, rate: int) -> int {
	if len(c.points) == 0 {return tick_at_frame_constant(sample_frame, c.base_milli, rate)}
	if sample_frame < 0 || rate < 8000 || rate > 192000 || !valid_tempo(c.base_milli) {return -1}
	return tick_at_limit(c, time_limit(sample_frame, rate))
}

@(private)
tick_at_limit :: proc "contextless" (c: Clock, limit: i128) -> int {
	start := segment(c, index_at_time(c, limit))
	// ceil(duration) <= integer budget iff duration <= that budget.
	ticks := (limit - start.elapsed) * i128(start.tempo_milli) * PPQ / (60_000 * Q64)
	return min(start.tick + int(ticks), MAX_TICK)
}
