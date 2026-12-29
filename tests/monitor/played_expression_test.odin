package test_monitor

import m "../../src/monitor"
import "core:mem"
import "core:testing"

// Punch in 17 frames into a packet and trim to 132 retained frames.
// This crosses the u32 wrap and the first event of a third packet.
@(test)
played_gestures_at_punch :: proc(t: ^testing.T) {
	p := new(m.Page)
	defer free(p)
	head := u32(0xffffff80)
	keys: m.Played_Keys
	m.publish_played(p, &keys, head - m.BLOCK, {{0, 60, 77, 0, 2}}, {{1, 0, 0x0040d2}})
	m.publish_played(
		p,
		&keys,
		head,
		{{0, 60, 0, 25, 2}, {1, 61, 80, 25, 2}},
		{
			{0, 1, 0x5001b2},
			{0, 8, 0x522be2},
			{0, 17, 0x0001b2},
			{1, 25, 0x4000e2},
			{2, 25, 0x0007d2},
		},
	)
	m.publish_played(p, &keys, 0, {{1, 61, 0, 23, 2}}, {{0, 20, 0x0000d2}, {0, 21, 0x3801b2}})
	p.write = m.BLOCK
	want := [?]m.Played_Gesture {
		{0, 0, 0xb2, 1, 80},
		{0, 0, 0xd2, 64, 0},
		{0, 0, 0xe2, 43, 82},
		{0, 2, 0xb2, 1, 0},
		{8, 4, 0xe2, 0, 64},
		{8, 6, 0xd2, 7, 0},
		{131, 2, 0xd2, 0, 0},
	}
	for n in ([?]int{1, 13, 128, 251}) {
		x := new(m.Expression_Take)
		defer free(x)
		tr := new(m.Transcript)
		defer free(tr)
		tr.expression = x
		p.read = head + 17
		port := m.Port {
			current = p,
		}
		out: [251][2]f32
		for p.read != p.write {
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			m.mix(&port, out[:min(n, int(p.write - p.read))], 1, transcript = tr)
		}
		m.finish_performance(tr, 52, 132)
		take, problem := m.performance(tr)
		if !testing.expect(
			t,
			problem == "" &&
			!take.expression_lost &&
			len(take.gestures) == len(want) &&
			len(take.edges) == 2 &&
			len(take.notes) == 2,
		) {return}
		for g, i in take.gestures {testing.expect_value(t, g, want[i])}
		testing.expect_value(t, take.notes[0], m.Played_Note{0, 8, 60, 77, 2, true, false})
		testing.expect_value(t, take.notes[1], m.Played_Note{8, 124, 61, 80, 2, false, true})
		testing.expect_value(t, take.edges[0], [2]u16{1, 3})
		testing.expect_value(t, take.edges[1][0], u16(5))
	}
}

@(test)
played_gestures_queue_boundary :: proc(t: ^testing.T) {
	p := new(m.Page)
	defer free(p)
	tr := new(m.Transcript)
	defer free(tr)
	tr.expression = new(m.Expression_Take)
	defer free(tr.expression)
	k: m.Keys
	keys: m.Played_Keys
	notes: [m.MAX_NOTES]m.Note
	// Touch all 48 controls, hold a key and start the take at the next
	// packet. Panic resets all 48 before accepting 63 fresh gestures.
	wheels := [3]u32{0x5001b0, 0x0023d0, 0x7f7fe0}
	for ch in u32(0) ..< 16 {
		for msg in wheels {m.push(p, &p.midi, msg | ch)}
	}
	m.push(p, &p.midi, 0x5a3c90)
	n := m.notes(&k, p, &notes)
	m.publish_played(p, &keys, 0, notes[:n], m.gestures(&k))
	m.request_panic(p)
	for i in 0 ..< m.MIDI_WHEEL_SLOTS {
		msg := wheels[i % 3] | u32(i % 16)
		testing.expect(t, m.push(p, &p.midi, msg))
	}
	for ch in u32(0) ..< 16 {
		m.push(p, &p.midi, 0x0079b0 | ch)
		m.push(p, &p.midi, 0x0079b0 | ch)
	}
	m.push(p, &p.midi, 0x433d91)
	n = m.notes(&k, p, &notes)
	testing.expect(t, p.dropped == 0 && n == 2)
	testing.expect_value(t, len(m.gestures(&k)), 48 + 63 + 48)
	m.publish_played(p, &keys, m.BLOCK, notes[:n], m.gestures(&k))
	m.publish_played(p, &keys, 2 * m.BLOCK, nil)
	p.read, p.write = m.BLOCK, 3 * m.BLOCK
	port := m.Port {
		current = p,
	}
	out: [2 * m.BLOCK][2]f32
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		m.mix(&port, out[:], 1, transcript = tr)
	}
	m.finish_performance(tr, 0, len(out))
	take, why := m.performance(tr)
	if !testing.expect(
		t,
		why == "" && !take.expression_lost && len(take.notes) == 1 && len(take.edges) == 1,
	) {return}
	testing.expect_value(t, len(take.gestures), 48 + 48 + 63 + 48)
	// The carried key released at frame zero was removed during sealing.
	testing.expect_value(t, take.notes[0].pitch, u8(61))
	testing.expect_value(t, take.edges[0][0], u16(5))
}

@(test)
played_gestures_malformed :: proc(t: ^testing.T) {
	for mode in ([?]string{"allocation", "packet", "count", "index", "status", "pressure", "value", "offset", "order", "continuity", "state"}) {
		p := new(m.Page)
		defer free(p)
		k: m.Played_Keys
		m.publish_played(
			p,
			&k,
			0,
			{{1, 64, 72, 5, 4}, {1, 64, 0, 17, 4}},
			{{1, 7, 0x1234e4}, {1, 10, 0x0005d4}},
		)
		m.publish_played(p, &k, m.BLOCK, nil)
		b := &p.played[0].wheels
		switch mode {
		case "packet":
			many: [m.PACKET_GESTURES + 1]m.Gesture
			m.publish_played(p, &k, 0, {{1, 64, 72, 5, 4}, {1, 64, 0, 17, 4}}, many[:])
		case "count":
			b.count = len(b.events) + 1
		case "index":
			b.events[0].before = max(u16)
		case "status":
			b.events[0].status = 0x94
		case "pressure":
			b.events[1].second = 7
		case "value":
			b.events[0].first = 128
		case "offset":
			b.events[0].offset = 4
		case "order":
			b.events[1].offset = 6
		case "continuity":
			p.played[1].wheels.before[4].pressure = 1
		case "state":
			b.before[0].bend = 8192
		}
		tr := new(m.Transcript)
		defer free(tr)
		if mode != "allocation" {tr.expression = new(m.Expression_Take)}
		defer if tr.expression != nil {free(tr.expression)}
		p.write = 2 * m.BLOCK
		p.samples[0] = {0.5, -0.25}
		port := m.Port {
			current = p,
		}
		out: [2 * m.BLOCK][2]f32
		m.mix(&port, out[:], 1, transcript = tr)
		m.finish_performance(tr, 0, len(out))
		take, why := m.performance(tr)
		if !testing.expect(
			t,
			why == "" && take.expression_lost && len(take.notes) == 1,
			mode,
		) {return}
		testing.expect(
			t,
			out[0].x > 0 && out[0].y < 0 && len(take.gestures) == 0 && len(take.edges) == 0,
		)
		testing.expect_value(t, take.notes[0], m.Played_Note{5, 12, 64, 72, 4, false, false})
	}
}

@(test)
played_gesture_capacity :: proc(t: ^testing.T) {
	for extra in 0 ..= 1 {
		p := new(m.Page)
		defer free(p)
		tr := new(m.Transcript)
		defer free(tr)
		tr.expression = new(m.Expression_Take)
		defer free(tr.expression)
		port := m.Port {
			current = p,
		}
		k: m.Played_Keys
		out: [m.BLOCK][2]f32
		gestures: [m.BLOCK]m.Gesture
		for &v, i in gestures {v = {0, i, 0x4000e0}}
		for block in 0 ..= m.MAX_PLAYED_GESTURES / m.BLOCK {
			events: []m.Note
			if block == 0 {events = {{0, 60, 100, 127, 0}}}
			{
				context.allocator, context.temp_allocator =
					mem.panic_allocator(), mem.panic_allocator()
				m.publish_played(p, &k, p.write, events, gestures[:])
				p.write += m.BLOCK
				m.mix(&port, out[:], 1, transcript = tr)
			}
		}
		m.finish_performance(tr, 0, m.MAX_PLAYED_GESTURES + extra)
		take, why := m.performance(tr)
		if !testing.expect(t, why == "" && len(take.notes) == 1) {return}
		testing.expect_value(t, take.expression_lost, extra == 1)
		testing.expect_value(t, len(take.gestures), m.MAX_PLAYED_GESTURES if extra == 0 else 0)
		testing.expect_value(t, take.notes[0].duration_frames, u32(take.frames - 127))
	}
}
