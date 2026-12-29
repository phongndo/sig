package test_monitor

import m "../../src/monitor"
import "core:mem"
import "core:testing"

@(test)
expression_clock_and_reset :: proc(t: ^testing.T) {
	p: m.Page
	k: m.Keys
	out: [m.MAX_NOTES]m.Note
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		p.midi.read, p.midi.write = max(u32) - 2, max(u32) - 2
		m.push(&p, &p.midi, 0x7f40bf, max(u32) - 1) // pedal
		m.push(&p, &p.midi, 0x7f01bf, max(u32) - 1)
		m.push(&p, &p.midi, 0x643c9f, max(u32) - 1)
		m.push(&p, &p.midi, 0x603cef, max(u32))
		m.push(&p, &p.midi, 0x0045df, max(u32))
		m.push(&p, &p.midi, 0x003c8f, 0) // sustained
		m.push(&p, &p.midi, 0x7f419f, 0) // physically held
		m.push(&p, &p.midi, 0x3f01b1, 1) // another channel
		m.push(&p, &p.midi, 0x0079bf, 2)
	}
	testing.expect_value(t, m.notes(&k, &p, &out), 2)
	testing.expect_value(t, out[0].offset, 0)
	testing.expect_value(t, out[1].offset, 96)
	expected := [?]m.Gesture{{0, 0, 0x7f01bf}, {1, 48, 0x603cef}, {1, 48, 0x0045df}}
	if !testing.expect_value(t, len(m.gestures(&k)), len(expected)) {return}
	for g, i in m.gestures(&k) {testing.expect_value(t, g, expected[i])}
	testing.expect_value(t, m.notes(&k, &p, &out), 1)
	testing.expect(t, out[0].pitch == 60 && out[0].offset == 64 && p.held >> 8 == 1)
	reset := [?]m.Gesture {
		{0, 16, 0x3f01b1},
		{0, 64, 0x0001bf},
		{0, 64, 0x0000df},
		{0, 64, 0x4000ef},
	}
	if !testing.expect_value(t, len(m.gestures(&k)), len(reset)) {return}
	for g, i in m.gestures(&k) {testing.expect_value(t, g, reset[i])}
	// Stale expression must be discarded. Panic releases the physical key
	// and only the remaining non-neutral controller, before the fresh key.
	m.push(&p, &p.midi, 0x0000e2)
	m.request_panic(&p)
	m.push(&p, &p.midi, 0x7f4391)
	testing.expect_value(t, m.notes(&k, &p, &out), 2)
	testing.expect(t, out[0].pitch == 65 && out[1].pitch == 67)
	if !testing.expect_value(t, len(m.gestures(&k)), 1) {return}
	testing.expect_value(t, m.gestures(&k)[0], m.Gesture{1, 0, 0x0001b1})
}

@(test)
expression_pressure_preserves_notes :: proc(t: ^testing.T) {
	p: m.Page
	k: m.Keys
	port: m.Port
	out: [m.MAX_NOTES]m.Note
	m.connect(&port, &p)
	// A reset itself needs no queue slot, even in a completely full
	// snapshot consisting of 64 simultaneous attacks and releases.
	for key in 0 ..< m.MAX_VOICES {m.midi(&port, 0x7f0090 | (u32(key) << 8))}
	for _ in 0 ..< 4096 {m.midi(&port, 0x7f7fe0)}
	for key in 0 ..< m.MAX_VOICES {m.midi(&port, 0x80 | (u32(key) << 8))}
	testing.expect_value(t, m.notes(&k, &p, &out), 2 * m.MAX_VOICES)
	testing.expect(t, p.note_epoch == 0 && p.held == 0 && len(m.gestures(&k)) == 0)
	for key in 0 ..< m.MAX_VOICES {m.midi(&port, 0x7f0090 | (u32(key) << 8))}
	testing.expect_value(t, m.notes(&k, &p, &out), m.MAX_VOICES)
	m.midi(&port, 0x7f40b0)
	m.midi(&port, 0x7f7fe0)
	testing.expect_value(t, m.notes(&k, &p, &out), 0)
	for _ in 0 ..< 4096 {m.midi(&port, 0x7f7fe0)}
	for key in 0 ..< m.MAX_VOICES {m.midi(&port, 0x80 | (u32(key) << 8))}
	// Shedding resets the wheel, leaves the pedal active, and keeps all
	// note releases. A pedal-up after the burst must release all 64.
	testing.expect(t, p.dropped > 0 && p.note_epoch == 0)
	testing.expect_value(t, m.notes(&k, &p, &out), 0)
	g := m.gestures(&k)
	if !testing.expect_value(t, len(g), 1) {return}
	testing.expect_value(t, g[len(g) - 1], m.Gesture{0, 0, 0x4000e0})
	testing.expect(t, p.held >> 8 == m.MAX_VOICES)
	m.midi(&port, 0x0040b0)
	testing.expect_value(t, m.notes(&k, &p, &out), m.MAX_VOICES)
	testing.expect(t, p.held == 0 && p.note_epoch == 0 && len(m.gestures(&k)) == 0)
	m.midi(&port, 0x6001b0)
	m.midi(&port, 0x7f3c90)
	testing.expect_value(t, m.notes(&k, &p, &out), 1)
	for _ in 0 ..< 4096 {m.midi(&port, 0x7fd0)}
	m.midi(&port, 0)
	m.midi(&port, 0x7f3e90)
	testing.expect_value(t, m.notes(&k, &p, &out), 2)
	testing.expect(t, out[0].pitch == 60 && out[0].velocity == 0 && out[1].pitch == 62)
	if !testing.expect_value(t, len(m.gestures(&k)), 1) {return}
	testing.expect_value(t, m.gestures(&k)[0].msg, u32(0x0001b0))
}
