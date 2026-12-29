package audio

import "../model"
import "core:math"
import "core:mem"
import "core:slice"

@(private = "file")
BEND_STRIDE :: 8

@(private)
KEYS_CENTER :: u64(1 << 32)

// Clock speed in Q32.32 frames per frame. The exact placement frame is
// clip origin + whole + a carry if the placement remainder reaches carry.
@(private)
Bend_Point :: struct {
	whole, carry: int,
	speed:        u64,
}

@(private)
Bend_Clip :: struct {
	points:            []Bend_Point,
	anchors:           []u64,
	origin, remainder: int,
}

// The event keeps the same single pointer for live and arranged Keys.
// Only notes crossing a non-neutral bend need a private start position.
@(private)
Keys_Voice :: struct {
	pitch: ^Keys_Pitch,
	bend:  ^Bend_Clip,
	zero:  u64,
}

// Shared by arranged bends and the live controller's immutable speed table.
@(private)
bend_speed :: proc(value: int) -> u64 {
	v := value - 8192
	semitones := 2 * f64(v) / (8192.0 if v < 0 else 8191.0)
	return u64(math.pow(2, semitones / 12) * f64(KEYS_CENTER) + 0.5)
}

// Same tick, same outgoing speed. The last controller in phase and
// insertion order wins. Ignoring the endpoint resets the next placement.
@(private)
compile_bends :: proc(pat: ^model.Pattern, tempo, rate: int, temp: mem.Allocator) -> []Bend_Point {
	count := 0
	moved := false
	for e in pat.expression {
		if e.kind != "bend" || e.tick == pat.length {continue}
		count += 1
		if e.value != 8192 {moved = true}
	}
	if !moved {return nil}
	Point :: struct {
		tick, phase, index, value: int,
	}
	sorted := make([dynamic]Point, 0, count, temp)
	for e, i in pat.expression {
		if e.kind != "bend" || e.tick == pat.length {continue}
		append(&sorted, Point{e.tick, model.expression_order(e.phase), i, e.value})
	}
	slice.sort_by(sorted[:], proc(a, b: Point) -> bool {
		if a.tick != b.tick {return a.tick < b.tick}
		if a.phase != b.phase {return a.phase < b.phase}
		return a.index < b.index
	})
	denom := tempo * model.PPQ
	points := make([dynamic]Bend_Point, 0, count + 1)
	if sorted[0].tick > 0 {append(&points, Bend_Point{0, denom, KEYS_CENTER})}
	for e, i in sorted {
		if i + 1 < count && sorted[i + 1].tick == e.tick {continue}
		speed := bend_speed(e.value)
		if len(points) > 0 && points[len(points) - 1].speed == speed {continue}
		n := u64(e.tick) * 60000 * u64(rate)
		append(&points, Bend_Point{int(n / u64(denom)), denom - int(n % u64(denom)), speed})
	}
	if len(points) == 1 && points[0].speed == KEYS_CENTER {return nil}
	return points[:]
}

@(private)
bend_frame :: #force_inline proc "contextless" (b: ^Bend_Clip, i: int) -> int {
	p := b.points[i]
	return b.origin + p.whole + int(b.remainder >= p.carry)
}

// Split model.frame's numerator before rounding, preserving every
// half-frame tie even for a linked clip at a fractional frame origin.
// The largest validated product, 10^9 * 60,000 * 192,000, fits u64.
@(private)
place_bends :: proc(points: []Bend_Point, tick, tempo, rate: int) -> ^Bend_Clip {
	denom := u64(tempo * model.PPQ)
	n := u64(tick) * 60000 * u64(rate) + denom / 2
	b := new(Bend_Clip)
	b.points, b.origin, b.remainder = points, int(n / denom), int(n % denom)
	b.anchors = make([]u64, (len(points) + BEND_STRIDE - 1) / BEND_STRIDE)
	sum := u64(0)
	prev := b.origin
	for i in 1 ..< len(points) {
		at := bend_frame(b, i)
		sum += u64(at - prev) * points[i - 1].speed
		if i % BEND_STRIDE == 0 {b.anchors[i / BEND_STRIDE] = sum}
		prev = at
	}
	return b
}

// Find the outgoing span and its integrated pitch clock. A seek needs a
// binary search of at most 4,097 points and at most seven local advances.
@(private)
bend_position :: proc "contextless" (b: ^Bend_Clip, frame: int) -> (int, u64) {
	lo, hi := 1, len(b.points)
	for lo < hi {
		mid := (lo + hi) / 2
		if bend_frame(b, mid) <= frame {lo = mid + 1} else {hi = mid}
	}
	i := lo - 1
	block := i / BEND_STRIDE
	sum := b.anchors[block]
	start := block * BEND_STRIDE
	prev := bend_frame(b, start)
	for j in start ..< i {
		at := bend_frame(b, j + 1)
		sum += u64(at - prev) * b.points[j].speed
		prev = at
	}
	return i, sum + u64(frame - prev) * b.points[i].speed
}

@(private)
bend_note :: proc(e: ^Event, b: ^Bend_Clip) {
	i, zero := bend_position(b, e.start)
	if b.points[i].speed == KEYS_CENTER &&
	   (i + 1 == len(b.points) || bend_frame(b, i + 1) >= e.end) {return}
	v := new(Keys_Voice)
	v^ = {e.keys.pitch, b, zero}
	e.keys = v
}
