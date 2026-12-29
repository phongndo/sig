package test_monitor

import m "../../src/monitor"
import "core:math"
import "core:mem"
import "core:testing"

@(test)
queue_stress :: proc(t: ^testing.T) {
	p: m.Page
	keys: m.Keys
	scratch: [m.MAX_NOTES]m.Note
	// Start near wrap. Hardware channel 0 and laptop share pitch, not ID.
	p.midi.read, p.midi.write = max(u32) - 1, max(u32) - 1
	m.push(&p, &p.midi, 0x7f3c90)
	m.push(&p, &p.keyboard, 0x413c90)
	testing.expect_value(t, m.notes(&keys, &p, &scratch), 2)
	a, b := scratch[0], scratch[1]
	testing.expect(t, a.id != b.id && a.pitch == 60 && b.pitch == 60)
	testing.expect(t, a.velocity == 127 && b.velocity == 65 && p.held >> 8 == 2)
	m.push(&p, &p.midi, 0x7f40b0)
	m.push(&p, &p.midi, 0x003c90)
	m.push(&p, &p.keyboard, 0x003c80)
	testing.expect_value(t, m.notes(&keys, &p, &scratch), 1)
	testing.expect(t, scratch[0].id == b.id && scratch[0].velocity == 0)
	testing.expect_value(t, p.held >> 8, 1)
	m.push(&p, &p.midi, 0x0040b0)
	testing.expect_value(t, m.notes(&keys, &p, &scratch), 1)
	testing.expect(t, scratch[0].id == a.id && scratch[0].velocity == 0 && p.held == 0)

	// A burst uses the oldest slot first and releases before retrigger.
	for i in 0 ..< m.MAX_VOICES + 1 {m.push(&p, &p.midi, 0x7f0090 | u32(i) << 8)}
	n := m.notes(&keys, &p, &scratch)
	testing.expect_value(t, n, m.MAX_VOICES + 2)
	testing.expect(t, scratch[n - 2].pitch == 0 && scratch[n - 2].velocity == 0)
	testing.expect(
		t,
		scratch[n - 1].id == scratch[n - 2].id && scratch[n - 1].pitch == m.MAX_VOICES,
	)
	for i in 0 ..< m.EVENTS {testing.expect(t, m.push(&p, &p.keyboard, 0x7f0090 | u32(i) << 8))}
	testing.expect(t, !m.push(&p, &p.keyboard, 0x003c80))
	testing.expect(t, p.dropped == 1 && p.note_epoch == 1)
	n = m.notes(&keys, &p, &scratch)
	testing.expect(t, n == m.MAX_VOICES && p.held == 0 && keys.epoch == p.note_epoch)
	for e in scratch[:n] {testing.expect(t, e.velocity == 0)}
	testing.expect_value(t, m.notes(&keys, &p, &scratch), 0)
}

@(test)
reset_controllers :: proc(t: ^testing.T) {
	p: m.Page
	keys: m.Keys
	events: [m.MAX_NOTES]m.Note
	// Pedal holds C on two channels. D is still physically down on channel 3.
	sequence := [?]u32{0x7f40b2, 0x7f40b3, 0x603c92, 0x603c93, 0x603e92, 0x003c82, 0x003c83}
	for msg in sequence {
		m.push(&p, &p.midi, msg)
	}
	testing.expect_value(t, m.notes(&keys, &p, &events), 3)
	a, b, d := events[0].id, events[1].id, events[2].id

	m.push(&p, &p.midi, 0x0079b2) // Reset only channel 3.
	testing.expect_value(t, m.notes(&keys, &p, &events), 1)
	testing.expect(t, events[0].id == a && events[0].velocity == 0 && p.held >> 8 == 2)
	m.push(&p, &p.midi, 0x003e82)
	m.push(&p, &p.midi, 0x0040b3)
	testing.expect_value(t, m.notes(&keys, &p, &events), 2)
	testing.expect(t, events[0].id == d && events[1].id == b && p.held == 0)
}

@(test)
packet_boundaries :: proc(t: ^testing.T) {
	p: m.Page
	controls: [m.MAX_CHANGES]m.Control
	for i in 0 ..< m.MAX_PARAMS {
		testing.expect(t, m.send_control(&p, {u32(i), f64(i)}))
	}
	testing.expect(t, !m.send_control(&p, {1, 2}))
	for i in 0 ..< m.MAX_PARAMS / m.MAX_CHANGES {
		testing.expect_value(t, m.drain_controls(&p, &controls), m.MAX_CHANGES)
		for change, j in controls {
			testing.expect_value(t, change.id, u32(i * m.MAX_CHANGES + j))
		}
	}
	testing.expect(t, m.send_control(&p, {1, 2}))

	port: m.Port
	m.connect(&port, &p)
	p.read = max(u32) - 63
	p.write = 64
	for &v in p.samples {v = {0.5, -0.25}}
	out: [80][2]f32
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		m.mix(&port, out[:], 1)
	}
	testing.expect(t, p.read == 16 && out[79] == [2]f32{0.5, -0.25})
	out = {}
	m.mix(&port, out[:], 1)
	testing.expect(t, p.read == p.write && p.underruns == 1)
	testing.expect(t, out[47].x == 0.5 && out[48].x < 0.5 && out[79].x == 0)

	p.write += 80
	p.samples[64 + 77] = {math.nan_f32(), math.inf_f32(1)}
	p.samples[64 + 78] = {1.6, -1.6}
	out = {}
	m.mix(&port, out[:], 0.5)
	testing.expect(t, out[77] == {} && out[78] == [2]f32{0.5, -0.5})
	m.connect(&port, nil)
	testing.expect(t, m.quiescent(&port) && !m.midi(&port, 0x7f0090))
	out = {}
	m.mix(&port, out[:], 1)
	testing.expect(t, out[0].x < 0.25 && out[0].x > 0 && out[31] == {} && !m.mix(&port, out[:], 1))
}

@(test)
bounded_messages :: proc(t: ^testing.T) {
	p: m.Page
	keys: m.Keys
	events: [m.MAX_NOTES]m.Note
	state := u32(360)
	for _ in 0 ..< 512 {
		for i in 0 ..< m.EVENTS {
			state = state * 1664525 + 1013904223
			code := u32(0x90) | (state & 15) | (state & 0x007f7f00)
			if i % 19 == 0 {code = 0x7bb0 | (state & 15)}
			m.push(&p, &p.midi, code)
			m.push(&p, &p.keyboard, code)
		}
		n := m.notes(&keys, &p, &events)
		testing.expect(t, n <= len(events))
		for e in events[:n] {
			if e.id < 0 || e.id >= m.MAX_VOICES || e.pitch < 0 || e.pitch > 127 {
				testing.expect(t, false)
				return
			}
		}
	}
	m.push(&p, &p.midi, 0)
	m.notes(&keys, &p, &events)
	testing.expect(t, p.held == 0)
}

@(test)
finite_stream :: proc(t: ^testing.T) {
	parent, ok := m.create(128, 120000, {}, audition = true)
	if !testing.expect(t, ok) {return}
	defer m.close(&parent)
	wrong, mixed := m.attach(m.name(&parent))
	if mixed {m.close(&wrong)}
	testing.expect(t, !mixed)
	child, attached := m.attach(m.name(&parent), audition = true)
	if !testing.expect(t, attached) {return}
	defer m.close(&child)
	m.unlink(&parent)
	m.unlink(&parent)
	late, reopened := m.attach(m.name(&parent), audition = true)
	if reopened {m.close(&late)}
	testing.expect(t, !reopened)
	p := child.page
	testing.expect(t, p.wet == 1000 && p.total == 0)
	p.total = 157
	for &v in p.samples[:p.total] {v = {0.25, -0.5}}
	p.write = 62
	port: m.Port
	m.connect(&port, parent.page)
	block: [128][2]f32
	// A real underrun before the end and an ordinary partial callback
	// must not be counted alike. Exercise both during the same audition.
	m.mix(&port, block[:], 1)
	testing.expect(t, p.underruns == 1 && p.read == 62)
	p.write = p.total
	block = {}
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		m.mix(&port, block[:], 0.5)
	}
	testing.expect(t, p.underruns == 1 && p.read == 157)
	testing.expect(t, block[94] == [2]f32{0.125, -0.25})
	testing.expect(t, block[95].x < block[94].x && block[95].x > 0 && block[126] == {})
	block = {}
	m.mix(&port, block[:], 1)
	testing.expect(t, p.underruns == 1 && block == {})
	m.connect(&port, nil)
	testing.expect(t, m.quiescent(&port))
}

@(test)
timestamped_gates :: proc(t: ^testing.T) {
	p: m.Page
	keys: m.Keys
	events: [m.MAX_NOTES]m.Note
	p.midi.read, p.midi.write = max(u32) - 3, max(u32) - 3
	// Repeated key under sustain. Both the queue head and the Device ms
	// counter wrap. Note-off at 7 ms waits for the reset at 10 ms.
	msgs := [?]u32{0x643c91, 0x7f40b1, 0x323d91, 0x003c81, 0x503d91, 0x003d81, 0x0079b1}
	ms := [?]u32{0, 1, 2, 3, 4, 7, 10}
	for msg, i in msgs {m.push(&p, &p.midi, msg, max(u32) - 2 + ms[i])}
	m.push(&p, &p.keyboard, 0x464090)
	// Fields are id, pitch, velocity, sample offset and source channel.
	want := [?]m.Note {
		{0, 60, 100, 0, 1},
		{1, 64, 70, 0, 16},
		{2, 61, 50, 96, 1},
		{1, 64, 0, 0, 16},
		{2, 61, 0, 64, 1},
		{2, 61, 80, 64, 1},
		{0, 60, 0, 96, 1},
		{2, 61, 0, 96, 1},
	}
	counts := [?]int{3, 3, 0, 2}
	at := 0
	for n, block in counts {
		if block == 1 {m.push(&p, &p.keyboard, 0x004080)}
		got: int
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			got = m.notes(&keys, &p, &events)
		}
		if !testing.expect_value(t, got, n) {return}
		for e in events[:n] {
			testing.expect_value(t, e, want[at])
			at += 1
		}
	}
	testing.expect(t, p.held == 0 && p.midi.read == p.midi.write)
}

@(test)
timed_voice_stealing :: proc(t: ^testing.T) {
	p: m.Page
	keys: m.Keys
	events: [m.MAX_NOTES]m.Note
	// The immediate laptop key must steal the oldest voice before the
	// second physical onset, even though physical input is polled first.
	for i in 0 ..< m.MAX_VOICES {m.push(&p, &p.midi, 0x7f0090 | u32(i) << 8, 100)}
	m.push(&p, &p.midi, 0x7f6491, 102)
	m.push(&p, &p.keyboard, 0x7f7f90)
	n := m.notes(&keys, &p, &events)
	if !testing.expect_value(t, n, m.MAX_VOICES + 4) {return}
	want := [?]m.Note {
		{0, 0, 0, 0, 0},
		{0, 127, 127, 0, 16},
		{1, 1, 0, 96, 0},
		{1, 100, 127, 96, 1},
	}
	for note, i in want {testing.expect_value(t, events[m.MAX_VOICES + i], note)}
}

@(test)
burst_recovery :: proc(t: ^testing.T) {
	p: m.Page
	keys: m.Keys
	events: [m.MAX_NOTES]m.Note
	m.push(&p, &p.midi, 0x7f3c90, 100)
	m.push(&p, &p.midi, 0x7f3d90, 103)
	testing.expect_value(t, m.notes(&keys, &p, &events), 1)
	// Neither a backward timestamp nor a corrupt gap before a new
	// arrival can reorder the pending 144-frame onset or extend its burst.
	stamps := [?]u32{102, 99, 111, 0xfffffff0, 105}
	for stamp in stamps {m.push(&p, &p.midi, 0x7f3e90, stamp)}
	n := m.notes(&keys, &p, &events)
	if !testing.expect_value(t, n, 10) {return}
	testing.expect(t, events[0].pitch == 61 && events[0].offset == 16)
	for e in events[1:8] {testing.expect_value(t, e.offset, 16)}
	testing.expect(t, events[8].offset == 112 && events[9].offset == 112)
	m.push(&p, &p.midi, 0x7f4890, 106)
	testing.expect_value(t, m.notes(&keys, &p, &events), 1)
	testing.expect_value(t, events[0].offset, 0)
}

@(test)
panic_epoch :: proc(t: ^testing.T) {
	p: m.Page
	keys: m.Keys
	events: [m.MAX_NOTES]m.Note
	keys.epoch, p.note_epoch = max(u32), max(u32)
	m.push(&p, &p.midi, 0x7f3c90, 100)
	m.push(&p, &p.midi, 0x7f3d90, 110)
	testing.expect_value(t, m.notes(&keys, &p, &events), 1)
	m.push(&p, &p.keyboard, 0x7f3990)
	m.push(&p, &p.midi, 0)
	m.push(&p, &p.midi, 0x7f4090, 109)
	m.push(&p, &p.keyboard, 0x7f4190)
	if !testing.expect_value(t, m.notes(&keys, &p, &events), 3) {return}
	testing.expect(t, keys.epoch == 0 && events[0].pitch == 60 && events[0].velocity == 0)
	testing.expect(t, events[1].pitch == 64 && events[2].pitch == 65 && p.held >> 8 == 2)
	for e in events[:3] {testing.expect_value(t, e.offset, 0)}
	for _ in 0 ..< m.EVENTS {m.push(&p, &p.midi, 0x7f4090)}
	testing.expect(t, !m.push(&p, &p.midi, 0x4090))
	m.push(&p, &p.keyboard, 0x7f4290)
	if !testing.expect_value(t, m.notes(&keys, &p, &events), 3) {return}
	testing.expect(t, events[2].pitch == 66 && events[2].channel == 16 && p.held >> 8 == 1)
	// Index corruption must be detected before consuming either queue.
	p.keyboard.write += m.EVENTS + 1
	m.push(&p, &p.midi, 0x7f4590)
	testing.expect_value(t, m.notes(&keys, &p, &events), 1)
	testing.expect(t, events[0].pitch == 66 && events[0].velocity == 0 && p.held == 0)
}

@(test)
instrument_page_layout :: proc(t: ^testing.T) {
	parent, ok := m.create(128, 120000, {})
	if !testing.expect(t, ok) {return}
	defer m.close(&parent)
	p := parent.page
	signature := p.signature
	p.signature = 0x5349474d_00000006
	old, attached := m.attach(m.name(&parent))
	if attached {m.close(&old)}
	testing.expect(t, !attached)
	p.signature = signature
	p.size -= 8
	old, attached = m.attach(m.name(&parent))
	if attached {m.close(&old)}
	testing.expect(t, !attached)
	p.size = size_of(m.Page)
	child, fresh := m.attach(m.name(&parent))
	if !testing.expect(t, fresh) {return}
	defer m.close(&child)
	m.push(p, &p.midi, 0x7f3c90, 731)
	m.push(p, &p.midi, 0x003c80, 732)
	keys: m.Keys
	events: [m.MAX_NOTES]m.Note
	testing.expect_value(t, m.notes(&keys, child.page, &events), 2)
	testing.expect(t, events[1].offset == 48 && p.midi.read == 2)
}

@(test)
project_clock :: proc(t: ^testing.T) {
	p: m.Page
	port: m.Port
	m.connect(&port, &p)
	p.read, p.write = max(u32) - 63, 64
	// A wrapped ring still has 128 genuine samples. A 77-frame read
	// crosses a 73-frame cycle. The producer is 51 samples ahead.
	song := m.Motion{257, 200, 273, true, true}
	tile: [77][2]f32
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		m.mix(&port, tile[:], 1, motion = &song)
	}
	at, ok := m.motion_at(&p, p.write)
	testing.expect(t, ok && p.read == 13)
	testing.expect_value(t, at, m.Motion{239, 200, 273, true, true})
	// Pause while some material is still queued. A partial read, then
	// complete starvation, should advance song time by the full tile.
	song = {
		frame = 121,
	}
	m.mix(&port, tile[:7], 1, motion = &song)
	at, ok = m.motion_at(&p, p.write)
	testing.expect(t, ok && at == song)
	song = {
		frame   = 1234,
		end     = 1334,
		playing = true,
	}
	m.mix(&port, tile[:], 1, motion = &song)
	at, ok = m.motion_at(&p, p.write)
	testing.expect(t, ok && p.underruns == 1 && p.read == 64 && at.frame == 1311 && at.playing)
	m.mix(&port, tile[:], 1, motion = &at)
	at, ok = m.motion_at(&p, p.write)
	testing.expect(t, ok && p.underruns == 2 && p.read == 64 && at.frame == 1334 && !at.playing)
	_, ok = m.motion_at(&p, p.write - 1)
	testing.expect(t, !ok)
	m.publish_motion(&p, 64, {5, 7, 7, true, true})
	_, ok = m.motion_at(&p, p.write)
	testing.expect(t, !ok)
}
