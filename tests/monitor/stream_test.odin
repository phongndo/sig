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
	testing.expect(t, p.dropped == 1 && p.panic)
	n = m.notes(&keys, &p, &scratch)
	testing.expect(t, n == m.MAX_VOICES && p.held == 0 && !p.panic)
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
