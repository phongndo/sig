package vst3host

// VST3 routes MIDI controllers through processor parameter queues. Ask
// IMidiMapping once on the host thread, never while processing a block.
IID_MIDI_MAPPING := uid(0xDF0FF9F7, 0x49B74669, 0xB63AB732, 0x7ADBF5E5)
Midi_Mapping :: struct {
	v: ^Midi_Mapping_VTable,
}
Midi_Mapping_VTable :: struct {
	base:       Unknown_VTable,
	assignment: proc "c" (self: ^Midi_Mapping, bus: i32, channel, number: i16, id: ^u32) -> i32,
}

MAX_MIDI_EVENTS :: 512

Midi_Event :: struct {
	offset: i32,
	msg:    u32,
}

@(private)
Point :: struct {
	offset: i32,
	value:  f64,
}

@(private)
Binding :: struct {
	id:     u32,
	steps:  i32,
	points: []Point,
}

@(private)
prepare_midi :: proc(inst: ^Instance, max_frames: int) -> int {
	if !inst.note_input || inst.controller == nil {return 0}
	obj := (^Midi_Mapping)(query_interface(inst.controller, &IID_MIDI_MAPPING))
	if obj == nil {return 0}
	defer release_interface(obj)
	if obj.v == nil || obj.v.assignment == nil {return 0}
	n := 0
	for ch in 0 ..< inst.note_channels {
		for number, kind in ([3]i16{1, 128, 129}) {
			id := max(u32)
			if obj.v.assignment(obj, 0, i16(ch), number, &id) != 0 || id == max(u32) {continue}
			for p in inst.parameters {
				if p.id != id || !p.writable {continue}
				// Even when several mappings name the same parameter, only
				// its first mapping in a block supplies queue storage.
				inst.midi[ch][kind] = {
					id,
					p.steps,
					make([]Point, min(max_frames, MAX_MIDI_EVENTS + 1)),
				}
				n += 1
				break
			}
		}
	}
	return n
}

// Scheduled expression must have a writable binding before the first block.
supports_midi :: proc(inst: ^Instance, msg: u32) -> bool {
	if inst == nil {return false}
	mapping := &inst.midi[msg & 15]
	switch msg & 0xf0 {
	case 0xb0:
		return (msg >> 8) & 127 == 1 && mapping[0].points != nil
	case 0xd0:
		return mapping[1].points != nil
	case 0xe0:
		return mapping[2].points != nil
	}
	return false
}

@(private)
queue_midi :: proc(inst: ^Instance, events: []Midi_Event, used: int) -> int {
	n := used
	for e in events {
		ch := int(e.msg & 15)
		lo, hi := (e.msg >> 8) & 127, (e.msg >> 16) & 127
		kind, value := 0, f64(hi) / 127
		switch e.msg & 0xf0 {
		case 0xb0:
			if lo != 1 {continue}
		case 0xd0:
			kind, value = 1, f64(lo) / 127
		case 0xe0:
			kind = 2
			// Both end stops and the detent map exactly to 0, 1 and 0.5.
			v := i32(lo | (hi << 7)) - 8192
			value = 0.5 + f64(v) / (16384.0 if v < 0 else 16382.0)
		case:
			continue
		}
		b := &inst.midi[ch][kind]
		if b.points == nil {continue}
		if b.steps > 0 {
			value = f64(i64(value * f64(b.steps) + 0.5)) / f64(b.steps)
		}
		i := 0
		for i < n && inst.queue_storage[i].id != b.id {i += 1}
		q := &inst.queue_storage[i]
		if i == n {
			n += 1
			q.id = b.id
			q.points, q.count = b.points, 0
		} else if q.count == 0 {
			// The prepared or edited sample-zero value comes first.
			b.points[0] = {0, q.value}
			q.points, q.count = b.points, 1
		}
		// One point per offset per ID, last event wins. All aliased
		// mappings continue in the first binding's storage.
		at := q.count
		if at > 0 && q.points[at - 1].offset == e.offset {at -= 1}
		q.count = at + 1
		q.points[at] = {e.offset, value}
	}
	return n
}
