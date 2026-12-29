package test_monitor

import m "../../src/monitor"
import "core:mem"
import "core:strings"
import "core:testing"

@(test)
played_partial_and_wrap :: proc(t: ^testing.T) {
	p := new(m.Page)
	defer free(p)
	head := u32(0xffffff00)
	keys: m.Played_Keys
	m.publish_played(p, &keys, head - m.BLOCK, []m.Note{{0, 48, 119, 13, 0}, {1, 49, 35, 16, 1}})
	m.publish_played(
		p,
		&keys,
		head,
		[]m.Note {
			{2, 60, 77, 0, 16},
			{1, 49, 0, 37, 1},
			{0, 48, 0, 57, 0},
			{2, 60, 0, 127, 16},
			{3, 65, 45, 127, 2},
		},
	)
	m.publish_played(
		p,
		&keys,
		head + m.BLOCK,
		[]m.Note{{3, 65, 0, 0, 2}, {3, 65, 66, 0, 3}, {3, 65, 0, 0, 3}, {3, 54, 33, 5, 2}},
	)
	m.publish_played(p, &keys, 0, []m.Note{{3, 54, 0, 20, 2}, {1, 77, 44, 23, 5}})
	p.write, p.latency = m.BLOCK, 512
	// Stop short of the last callback. Keep same-frame retriggers,
	// exclude carried notes ending exactly on the punch-in boundary.
	want := []m.Played_Note {
		{0, 20, 48, 119, 0, true, false},
		{0, 90, 60, 77, 16, true, false},
		{90, 1, 65, 45, 2, false, false},
		{91, 0, 65, 66, 3, false, false},
		{96, 115, 54, 33, 2, false, true},
	}
	for size in ([?]int{1, 17, 127, 128, 257, 1024}) {
		tr := new(m.Transcript)
		defer free(tr)
		p.read = head + 37
		port := m.Port {
			current = p,
		}
		out: [1024][2]f32
		for p.read != p.write {
			n := min(size, int(p.write - p.read))
			frame_count: int
			{
				context.allocator, context.temp_allocator =
					mem.panic_allocator(), mem.panic_allocator()
				m.mix(&port, out[:n], 1, &frame_count, tr)
			}
			if !testing.expect_value(t, frame_count, n) {return}
		}
		m.finish_performance(tr, 321, 211)
		take, why := m.performance(tr)
		if !testing.expect_value(t, why, "") ||
		   !testing.expect_value(t, len(take.notes), len(want)) {return}
		testing.expect(t, take.frames == 211 && take.start_frame == 321 && take.latency == 512)
		for v, i in want {testing.expect_value(t, take.notes[i], v)}
	}
}

@(test)
played_resolved_gates :: proc(t: ^testing.T) {
	p := new(m.Page)
	defer free(p)
	keys: m.Keys
	mirror: m.Played_Keys
	tr := new(m.Transcript)
	defer free(tr)
	port := m.Port {
		current = p,
	}
	events: [m.MAX_NOTES]m.Note
	out: [m.BLOCK][2]f32
	for i in 0 ..< 3 {
		if i == 0 {
			m.push(p, &p.midi, 0x643c94, 100) // hardware ch 4, velocity 100
			m.push(p, &p.midi, 0x7f40b4, 100) // sustain
			m.push(p, &p.midi, 0x003c84, 101)
			m.push(p, &p.midi, 0x603c95, 102) // same pitch ch 5
			m.push(p, &p.keyboard, 0x203c90)
		} else if i == 1 {
			m.push(p, &p.midi, 0x003c85, 200)
			m.push(p, &p.midi, 0x0079b4, 201) // CC121 releases only pedal-held keys
		} else {m.request_panic(p)}
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			n := m.notes(&keys, p, &events)
			m.publish_played(p, &mirror, p.write, events[:n])
			p.write += m.BLOCK
			m.mix(&port, out[:], 1, nil, tr)
		}
	}
	m.finish_performance(tr, 0, 3 * m.BLOCK)
	p^ = {}
	take, why := m.performance(tr)
	if !testing.expect_value(t, why, "") || !testing.expect_value(t, len(take.notes), 3) {return}
	testing.expect_value(t, take.notes[0], m.Played_Note{0, 176, 60, 100, 4, false, false})
	testing.expect_value(t, take.notes[1], m.Played_Note{0, 256, 60, 32, 16, false, false})
	testing.expect_value(t, take.notes[2], m.Played_Note{96, 32, 60, 96, 5, false, false})
}

@(test)
played_invalid_metadata :: proc(t: ^testing.T) {
	p := new(m.Page)
	defer free(p)
	for bad in 0 ..< 15 {
		tr := new(m.Transcript)
		defer free(tr)
		p^ = {}
		keys: m.Played_Keys
		m.publish_played(p, &keys, 0, []m.Note{{0, 60, 90, 10, 0}, {0, 60, 0, 40, 0}})
		m.publish_played(p, &keys, m.BLOCK, nil)
		b := &p.played[0]
		switch bad {
		case 0:
			b.stamp = 0
		case 1:
			b.count = m.MAX_NOTES + 1
		case 2:
			b.events[0].offset = 128
		case 3:
			b.events[1].offset = 9
		case 4:
			b.events[0].id = 255
		case 5:
			b.events[0].key.pitch = 128
		case 6:
			b.events[0].key.velocity = 128
		case 7:
			b.events[0].key.channel = 17
		case 8:
			b.events[1].key.velocity = 100
		case 9:
			b.events[1].key.pitch = 61
		case 10:
			b.before[63].velocity = 255
		case 11:
			p.played[1].before[0].velocity = 1
		case 12:
			p.latency = 10 * m.RATE + 1
		case 13:
			b.before[0], b.before[1] = {72, 80, 0}, {72, 40, 0}
		case 14:
			b.before[63] = {60, 90, 0}
		}
		out: [2 * m.BLOCK][2]f32
		p.write = len(out)
		p.samples[len(out) - 1] = {0.5, -0.75}
		port := m.Port {
			current = p,
		}
		m.mix(&port, out[:], 1, nil, tr)
		m.finish_performance(tr, 0, len(out))
		take, why := m.performance(tr)
		testing.expectf(t, why != "" && len(take.notes) == 0, "accepted invalid metadata %d", bad)
		testing.expect(
			t,
			p.read == p.write && p.underruns == 0 && out[len(out) - 1] == {0.5, -0.75},
		)
	}
}

@(test)
played_capacity :: proc(t: ^testing.T) {
	p := new(m.Page)
	defer free(p)
	keys: m.Played_Keys
	port := m.Port {
		current = p,
	}
	out: [m.BLOCK][2]f32
	events: [m.MAX_NOTES]m.Note
	for i in 0 ..< len(events) / 2 {
		events[2 * i] = {0, 60, 50, i, 0}
		events[2 * i + 1] = {0, 60, 0, i, 0}
	}
	for extra in 0 ..= 2 {
		tr := new(m.Transcript)
		defer free(tr)
		count := m.MAX_PLAYED_NOTES / (len(events) / 2) + extra
		for _ in 0 ..< count {
			m.publish_played(p, &keys, p.write, events[:])
			p.write += m.BLOCK
			m.mix(&port, out[:], 1, nil, tr)
		}
		frames := count * m.BLOCK
		if extra == 2 {frames -= 2 * m.BLOCK}
		m.finish_performance(tr, 100, frames)
		take, why := m.performance(tr)
		if extra != 1 {
			testing.expect(t, why == "" && len(take.notes) == m.MAX_PLAYED_NOTES)
		} else {
			testing.expect(t, strings.contains(why, "32,768") && len(take.notes) == 0)
		}
		testing.expect(t, p.read == p.write && p.underruns == 0)
	}
}

// A worker can rewrite its mapping at any point. Once a block's first
// sample was consumed, only the editor's private snapshot is authoritative.
@(test)
played_mapping_lifetime :: proc(t: ^testing.T) {
	owner, ok := m.create(128, 120000, {})
	if !testing.expect(t, ok) {return}
	tr := new(m.Transcript)
	defer free(tr)
	{
		defer m.close(&owner)
		worker, attached := m.attach(m.name(&owner))
		if !testing.expect(t, attached) {return}
		defer m.close(&worker)
		p := worker.page
		keys: m.Played_Keys
		m.publish_played(p, &keys, 0, []m.Note{{7, 99, 81, 17, 15}, {7, 99, 0, 75, 15}})
		p.write = m.BLOCK
		port: m.Port
		m.connect(&port, owner.page)
		out: [m.BLOCK][2]f32
		m.mix(&port, out[:1], 1, nil, tr)
		p.played = {}
		m.mix(&port, out[1:], 1, nil, tr)
		m.connect(&port, nil)
	}
	_, pending := m.performance(tr)
	testing.expect(t, pending != "")
	m.finish_performance(tr, 0, m.BLOCK)
	take, why := m.performance(tr)
	if !testing.expect_value(t, why, "") || !testing.expect_value(t, len(take.notes), 1) {return}
	testing.expect_value(t, take.notes[0], m.Played_Note{17, 58, 99, 81, 15, false, false})
}
