// Resolved input gestures travel with the PCM the worker actually submitted.
// Keep the wire packet, validation and storage separate from note gates.
package monitor

MAX_PLAYED_GESTURES :: 64_000

// The MIDI queue reserves the remaining slots for notes and pedals.
// Each admitted gesture can be followed by one reset. Up to 48 more
// resets can come from controllers already held at the previous boundary.
PACKET_GESTURES :: 2 * MIDI_WHEEL_SLOTS + 16 * 3

@(private)
Wheels_State :: [16]struct {
	bend:                 i16, // -8192..8191, zero is the resting position
	modulation, pressure: u8,
}

@(private)
Wheel_Block :: struct {
	before: Wheels_State,
	count:  u16,
	events: [PACKET_GESTURES]struct {
		before:                        u16, // index among the block's 0..256 notes
		offset, status, first, second: u8,
	},
}

// In frame order, synthetic controls and held notes have ordinals
// 0 and 1. A gesture before note i gets 2+2i, and that note gets 3+2i.
// Preserve input order for multiple controllers in the same gap.
#assert(3 + 2 * MAX_NOTES <= max(u16))
Played_Gesture :: struct {
	frame:                 u32,
	order:                 u16,
	status, first, second: u8,
}

// Optional editor-private allocation. If it fails the gates still fit.
// Ordinals interleave controllers and both edges of a note at equal frames.
Expression_Take :: struct {
	events:        [MAX_PLAYED_GESTURES]Played_Gesture,
	edges:         [MAX_PLAYED_NOTES][2]u16,
	current:       Wheels_State,
	count:         int,
	overflow:      bool,
	first_dropped: int,
}

@(private)
wheel_value :: proc "contextless" (w: ^Wheels_State, status, first, second: u8) -> bool {
	if first > 127 || second > 127 {return false}
	s := &w[status & 15]
	switch status & 0xf0 {
	case 0xb0:
		if first != 1 {return false}
		s.modulation = second
	case 0xd0:
		if second != 0 {return false}
		s.pressure = first
	case 0xe0:
		s.bend = i16(first) + (i16(second) << 7) - 8192
	case:
		return false
	}
	return true
}

@(private)
publish_gestures :: proc "contextless" (b: ^Wheel_Block, state: ^Wheels_State, items: []Gesture) {
	b.before = state^
	b.count = u16(len(items))
	// Fail closed on a broken producer contract. Keep the note block valid.
	if len(items) > len(b.events) {b.count = len(b.events) + 1; return}
	for g, i in items {
		status, first, second := u8(g.msg), u8(g.msg >> 8), u8(g.msg >> 16)
		b.events[i] = {u16(g.before), u8(g.offset), status, first, second}
		_ = wheel_value(state, status, first, second)
	}
}

@(private)
store_gesture :: proc "contextless" (x: ^Expression_Take, event: Played_Gesture) {
	if x.count < len(x.events) {
		x.events[x.count] = event
		x.count += 1
	} else if !x.overflow {
		x.overflow, x.first_dropped = true, int(event.frame)
	}
}

// Seed held controls before synthetic held notes. Both precede the first
// retained frame's actual events. A neutral controller needs no seed.
@(private)
seed_gestures :: proc "contextless" (x: ^Expression_Take) {
	for v, i in x.current {
		ch := u8(i)
		if v.modulation != 0 {store_gesture(x, {0, 0, 0xb0 | ch, 1, v.modulation})}
		if v.pressure != 0 {store_gesture(x, {0, 0, 0xd0 | ch, v.pressure, 0})}
		if v.bend != 0 {
			value := u16(v.bend + 8192)
			store_gesture(x, {0, 0, 0xe0 | ch, u8(value & 127), u8(value >> 7)})
		}
	}
}

// Called once per private packet. Like a final PCM tile, a partially
// consumed block is trimmed to the exact committed prefix on the disk thread.
@(private)
read_gestures :: proc "contextless" (t: ^Transcript, inside: int) -> bool {
	b := &t.block.wheels
	x := t.expression
	if x == nil {return b.count == 0 && b.before == {}}
	if x.overflow {return true}
	if b.count > len(b.events) ||
	   int(b.count) + int(t.block.count) > MAX_LIVE_EVENTS {return false}
	seed := t.take.frames == 0
	if seed {
		for v in b.before {
			if v.modulation > 127 ||
			   v.pressure > 127 ||
			   v.bend < -8192 ||
			   v.bend > 8191 {return false}
		}
		x.current = b.before
	} else if b.before != x.current {return false}
	for v, i in b.events[:b.count] {
		if v.offset >= BLOCK ||
		   v.before > t.block.count ||
		   i > 0 && (v.offset < b.events[i - 1].offset || v.before < b.events[i - 1].before) ||
		   v.before > 0 && v.offset < t.block.events[v.before - 1].offset ||
		   v.before < t.block.count && v.offset > t.block.events[v.before].offset {return false}
		frame := t.take.frames + int(v.offset) - inside
		if seed && frame >= 0 {seed_gestures(x); seed = false}
		if !wheel_value(&x.current, v.status, v.first, v.second) {return false}
		if frame >= 0 {
			store_gesture(x, {u32(frame), 2 + 2 * v.before, v.status, v.first, v.second})
		}
	}
	if seed {seed_gestures(x)}
	return true
}

@(private)
finish_gestures :: proc(t: ^Transcript) {
	x := t.expression
	if x == nil || t.take.expression_lost {return}
	if x.overflow && x.first_dropped < t.take.frames {
		t.take.expression_lost = true
		return
	}
	count := x.count
	for count > 0 && int(x.events[count - 1].frame) >= t.take.frames {count -= 1}
	if count > 0 {
		t.take.gestures = x.events[:count]
		t.take.edges = x.edges[:len(t.take.notes)]
	}
}
