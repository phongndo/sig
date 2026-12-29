package monitor

// CLAP has 512 event slots including 64 simultaneous parameter changes.
MAX_LIVE_EVENTS :: 512 - MAX_CHANGES
MIDI_WHEEL_SLOTS :: EVENTS - MAX_VOICES - 1

// The note transcript stays separate. "before" is the insertion index
// among notes and preserves the hardware order even at equal offsets.
Gesture :: struct {
	before, offset: int,
	msg:            u32,
}

@(private)
Wheels :: struct {
	touched:       [16][3]bool,
	dropped, skip: u32,
	// At most one gesture per packet plus a reset per gesture and per
	// non-neutral controller carried from a previous block.
	items:         [2 * EVENTS + 16 * 3]Gesture,
	count:         int,
}

@(private)
controller :: proc "contextless" (msg: u32) -> int {
	switch msg & 0xf0 {
	case 0xb0:
		if (msg >> 8) & 255 == 1 {return 0}
	case 0xd0:
		return 1
	case 0xe0:
		return 2
	}
	return -1
}

@(private)
NEUTRAL :: [3]u32{0x0001b0, 0x0000d0, 0x4000e0}

@(private)
gesture :: proc(w: ^Wheels, msg: u32, before, offset: int) {
	neutral := NEUTRAL
	channel := int(msg & 15)
	if kind := controller(msg); kind >= 0 {
		w.touched[channel][kind] = (msg &~ u32(15)) != neutral[kind]
		w.items[w.count] = {before, offset, msg}
		w.count += 1
	} else if msg & 0xfff0 == 0x79b0 {
		reset_wheels(w, channel, before, offset)
	}
}

@(private)
reset_wheels :: proc(w: ^Wheels, channel, before, offset: int) {
	neutral := NEUTRAL
	for &touched, i in w.touched[channel] {
		if !touched {continue}
		touched = false
		w.items[w.count] = {before, offset, neutral[i] | u32(channel)}
		w.count += 1
	}
}

gestures :: proc(keys: ^Keys) -> []Gesture {
	return keys.wheels.items[:keys.wheels.count]
}
