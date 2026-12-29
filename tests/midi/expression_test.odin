package midi_tests

import "../../src/midi"
import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:strings"
import "core:testing"

@(test)
expression_edges :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := base_project()
	pat := &p.patterns[0]
	pat.length = 480
	pat.notes[0].duration = 480
	pat.expression = []model.Expression_Event {
		{"wheel", "bend", "attack", 0, 16383},
		{"level", "pressure", "before", 0, 27},
		{"hold", "sustain", "after", 0, 127},
		{"late", "pressure", "after", 480, 9},
		{"early", "pressure", "attack", 480, 14},
		{"pedal", "sustain", "before", 480, 99},
	}
	first := p.clips[0]
	next := first
	next.tick, next.id, next.muted = 480, "next", true
	p.clips = []model.Clip{next, first}
	data, _, err := midi.encode(&p, 240)
	if !testing.expect_value(t, err, "") {return}
	// Old pedal and key release, trailing controllers, neutralization,
	// next controllers and attack. A two-byte pressure message must not
	// consume a third byte. 480 ticks = 83 60.
	head :: "\x00\xd0\x1b\x00\xe0\x7f\x7f\x00\x90\x3c\x64\x00\xb0\x40\x7f"
	tail ::
		"\x83\x60\xb0\x40\x63\x00\x80\x3c\x00\x00\xd0\x0e\x00\xd0\x09" +
		"\x00\xb0\x40\x00\x00\xe0\x00\x40\x00\xd0\x00"
	testing.expect(
		t,
		strings.has_suffix(string(data), head + tail + head + tail + "\x00\xff\x2f\x00"),
	)
	read, why := midi.decode(data, true)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, read.tracks[0].notes[1].duration, 480)
	// Simultaneous controller owners, even on different tracks, cannot
	// be collapsed or interleaved without altering channel semantics.
	p.clips[0].tick = 479
	bad, _, problem := midi.encode(&p, 240)
	testing.expect(t, bad == nil && problem != "")
	p.tracks = []model.Track{p.tracks[0], {id = "t2", name = "Other", midi_channel = 1}}
	p.clips[0].track = "t2"
	bad, _, problem = midi.encode(&p, 240)
	testing.expect(t, bad == nil && problem != "")
	p.tracks[1].midi_channel = 2
	_, _, problem = midi.encode(&p, 240)
	testing.expect_value(t, problem, "")
	p.samples = []model.Sample{p.samples[0], {id = "s2", name = "Pad"}}
	pat.notes = []model.Note{pat.notes[0], {"b", "s2", 0, 67, 90, 240, ""}}
	bad, _, problem = midi.encode(&p, 240)
	testing.expect(t, bad == nil && problem != "")
}

@(test)
expression_project_expansion_limit :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := base_project()
	events := make([]model.Expression_Event, model.MAX_EXPRESSION_EVENTS)
	for &e, i in events {e = {fmt.aprintf("e%d", i), "mod", "before", i / 2, 100}}
	p.patterns[0].expression = events
	p.patterns[0].length = max(p.patterns[0].length, model.MAX_EXPRESSION_EVENTS / 2 + 1)
	step := p.patterns[0].length
	p.clips = make([]model.Clip, 16)
	for &c, i in p.clips {c = {fmt.aprintf("c%d", i), "t1", "p1", i * step, false}}
	if !testing.expect_value(t, model.validate(&p), "") {return}
	over, _, why := midi.encode(&p, 240)
	testing.expect(t, over == nil && why != "")
	p.clips = p.clips[:15]
	_, _, why = midi.encode(&p, 240)
	testing.expect_value(t, why, "")
}
