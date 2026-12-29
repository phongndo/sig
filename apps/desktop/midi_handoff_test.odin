package main

import "../../src/audio"
import bridge "../../src/monitor"
import "../../src/plugins"
import "core:testing"
import s "vendor:sdl3"

// Run the actual UI attachment, MIDI sink and instrument note queues in a
// fixed interleaving. No audio device, hardware port or plug-in is opened.
@(test)
midi_monitor_handoff :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	midi_init(e)
	defer midi_close(e)
	e.device = true
	e.current = &e.slots[0]
	catalog, source: Plugin_Job
	items: [1]plugins.Descriptor
	catalog.catalog.items = items[:]
	matches: [1]int
	e.plugin.active = true
	e.plugin.catalog, e.plugin.page = &catalog, &source
	e.plugin.files = {
		matches = matches[:],
		count   = 1,
	}
	job := Monitor_Job {
		base  = e.current,
		armed = &e.slots[1],
	}
	p := bridge.Page {
		phase = .Playing,
	}
	job.region.page = &p
	e.monitor = {
		job    = &job,
		source = &source,
	}

	c := e.rt.controller
	old := audio.controller_route(c)
	midi_sink(&e.rt, 0x7f40b2) // CC64 before the transfer
	audio.controller_mix(c, nil, 0, false)
	testing.expect(t, c.sustain[2])
	if !testing.expect(t, monitor_update(e) && e.monitor.ready) {return}
	defer monitor_stop(e)
	testing.expect(t, audio.controller_route(c) != old)

	keys: bridge.Keys
	events: [bridge.MAX_NOTES]bridge.Note
	midi_sink(&e.rt, 0x7f40b3)
	midi_sink(&e.rt, 0x7f3c93)
	midi_sink(&e.rt, 0x003c83)
	testing.expect_value(t, bridge.notes(&keys, &p, &events), 1)
	testing.expect(t, keys.pedal[3] && p.held == 256 + 60)
	// The instrument clears the sustained note on overflow before the UI
	// sees the notification. Both a typing and hardware note then arrive.
	for _ in 0 ..< bridge.EVENTS + 1 {midi_sink(&e.rt, 0x7f3d93)}
	testing.expect_value(t, p.dropped, 1)
	testing.expect_value(t, bridge.notes(&keys, &p, &events), 1)
	testing.expect(t, !keys.pedal[3] && p.held == 0)
	testing.expect(t, monitor_key(e, s.K_Z, 64, true))
	midi_sink(&e.rt, 0x7f3e93)
	testing.expect_value(t, bridge.notes(&keys, &p, &events), 2)
	testing.expect(t, monitor_update(e))
	testing.expect(t, monitor_key(e, s.K_Z, 0, false))
	testing.expect_value(t, bridge.notes(&keys, &p, &events), 1)
	testing.expect(t, events[0].pitch == 64 && events[0].velocity == 0 && p.held == 256 + 62)
	midi_sink(&e.rt, 0x003e83)
	testing.expect_value(t, bridge.notes(&keys, &p, &events), 1)
	testing.expect_value(t, p.held, 0)

	// Stop before another sampler callback. A fresh pedal must survive the
	// transfer while stale state and instrument queue overflow stay isolated.
	// A deferred physical release remains private to this instrument.
	midi_sink(&e.rt, 0x7f3d93, 1000)
	midi_sink(&e.rt, 0x003d83, 1007)
	testing.expect_value(t, bridge.notes(&keys, &p, &events), 1)
	testing.expect(t, p.midi.read != p.midi.write && p.held >> 8 == 1)
	monitor_stop(e)
	midi_sink(&e.rt, 0x7f40b4, 1009)
	audio.controller_mix(c, nil, 0, false)
	testing.expect(t, !c.sustain[2] && c.sustain[4])
	testing.expect_value(t, c.active_voices, 0)
}
