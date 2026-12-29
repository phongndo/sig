package claphost_tests

import "../../src/model"
import m "../../src/monitor"
import h "../../src/pluginhost"
import "../../src/session"
import "../../src/store"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(test)
rehearsal_expression :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	tmp, err := os.mkdir_temp("", "sig-rehearsal-expression-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/Expression.sigproj", tmp)
	if !testing.expect_value(t, store.create(root, "Expression"), "") {return}
	state := session.create("Expression")
	// Deliberately shuffled controls and reverse-ordered, adjacent clips.
	// Both fixtures map channel 16 modulation, pressure and pitch bend to
	// the same level, so any missing point or wrong tie winner changes PCM.
	state.project = {
		name        = "Expression",
		tempo_milli = 100000,
		meter       = {5, 8},
		tracks      = {{id = "lead", name = "Lead", midi_channel = 16}},
		samples     = {{id = "lane", name = "Synth", kind = model.SOUND_MIDI}},
		patterns    = {
			{
				"p",
				"Pedal",
				20,
				{
					{"a", "lane", 0, 116, 127, 2, ""},
					{"b", "lane", 6, 116, 127, 1, ""},
					{"c", "lane", 10, 61, 127, 2, ""},
					{"d", "lane", 14, 63, 127, 1, ""},
				},
				{
					{"r", "pressure", "after", 20, 0},
					{"a", "mod", "after", 1, 127},
					{"p", "sustain", "before", 2, 64},
					{"b", "pressure", "after", 3, 0},
					{"e", "pressure", "attack", 7, 0},
					{"c", "bend", "attack", 4, 8192},
					{"d", "bend", "attack", 5, 16383},
					{"f", "pressure", "attack", 7, 127},
					{"q", "sustain", "after", 9, 63},
					{"s", "sustain", "attack", 12, 127},
				},
			},
			{
				"q",
				"Wheel",
				6,
				{{"n", "lane", 0, 60, 127, 6, ""}},
				{
					{"a", "mod", "before", 0, 127},
					{"b", "bend", "after", 2, 8192},
					{"c", "bend", "after", 4, 16383},
				},
			},
			{"z", "Plain", 4, {{"n", "lane", 0, 60, 127, 2, ""}}, nil},
		},
		clips       = {
			{"z", "lead", "z", 26, false},
			{"b", "lead", "q", 20, false},
			{"a", "lead", "p", 0, false},
			{"dup", "lead", "p", 0, true},
		},
	}
	keep: store.Validated
	if !testing.expect_value(t, store.save(root, &state, keep = &keep), "") {return}
	expected := fmt.aprintf("%s/exact manifest", tmp)
	if !testing.expect(t, os.write_entire_file(expected, keep.manifest) == nil) {return}

	// 30 samples per tick. Sustain carries the first key through its
	// retrigger. An attack-phase pedal down cannot catch tick 12's off.
	// The new placement wins at 20. The plain note hears centered bend.
	want := make([][2]f32, 30 * 30 + 3)
	for &sample, i in want {
		x: f32
		switch i / 30 {
		case 0, 30:
			x = 0.0625
		case 1, 2, 5 ..< 9, 22, 23, 26, 27:
			x = 0.5
		case 4:
			x = 0.25
		case 10, 11, 14 ..< 22, 24, 25:
			x = 1
		}
		sample = {x, -x / 2}
	}
	cli, child := os.lookup_env("SIG_LISTEN_TEST_CLI", context.allocator)
	for kind in ([2]string{"clap", "vst3"}) {
		fh, ok := acquire_fixture(t, kind)
		if !ok {return}
		defer release_fixture(&fh)
		id := "dev.sig.test.tone" if kind == "clap" else "BA43010274724D0EA6ED32719D412F71"
		rehearsal_direct(t, &state.project, root, kind, fh.path, id, want, 1000)
		if kind ==
		   "clap" {rehearsal_direct(t, &state.project, root, kind, fh.path, "dev.sig.test.midi", want, 1000)}
		if child {rehearsal_child(t, cli, root, expected, kind, fh.path, id, want, .Play, print_mix = false)}
	}
}

@(test)
rehearsal_controller_limits :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	events := make([]model.Expression_Event, 449)
	for &e, i in events {e = {fmt.aprintf("e%d", i), "mod", "before", 0, 127}}
	p := model.Project {
		tempo_milli = 120000,
		meter       = {5, 8},
		tracks      = {{id = "lead", midi_channel = 16}},
		samples     = {
			{id = "lane", kind = model.SOUND_MIDI},
			{id = "other", kind = model.SOUND_MIDI},
		},
		patterns    = {{"p", "Part", 8, {{"x", "lane", 0, 60, 127, 1, ""}}, events[:447]}},
		clips       = {{"a", "lead", "p", 0, false}, {"b", "lead", "p", 8, true}},
	}
	pat := &p.patterns[0]
	check :: proc(t: ^testing.T, p: ^model.Project, want: string) {
		_, why := h.plan_rehearsal(p, "", "lead", "lane", m.RATE)
		testing.expect_value(t, why, want)
	}
	check(t, &p, "")
	pat.expression = events[:448]
	check(t, &p, "More than 448 MIDI events at one frame")
	pat.expression = events[:447]
	p.clips[1].muted = false
	// The reset from the earlier clip and the attack also consume slots.
	check(t, &p, "More than 448 MIDI events at one frame")
	p.clips[1].tick = 7
	check(t, &p, "Separate overlapping clips with MIDI expression")
	p.clips[1].muted = true
	pat.notes = {{"x", "lane", 0, 60, 127, 1, ""}, {"y", "other", 1, 60, 127, 1, ""}}
	check(t, &p, "Use one sound per expressive pattern")
	pat.notes = pat.notes[:1]
	p.clips = make([]model.Clip, 147)
	for &clip, i in p.clips {clip = {fmt.aprintf("c%d", i), "lead", "p", 8 * i, false}}
	check(t, &p, "MIDI lane exceeds 65536 controller events including repeats")
	p.clips = p.clips[:1]

	// All releases coincide only after the pedal is applied.
	pat.expression = {{"ped", "sustain", "before", 0, 127}}
	pat.length = 451
	pat.notes = make([]model.Note, 449)
	for &note, i in pat.notes {note = {fmt.aprintf("n%d", i), "lane", i % 2, i % 128, 127, 4, ""}}
	check(t, &p, "More than 448 MIDI events at one frame")
	pat.notes = pat.notes[:448]
	check(t, &p, "")
}

@(test)
rehearsal_controller_support :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := model.Project {
		tempo_milli = 120000,
		meter       = {5, 8},
		tracks      = {{id = "lead", midi_channel = 15}},
		samples     = {{id = "lane", kind = model.SOUND_MIDI}},
		patterns    = {
			{
				"p",
				"Part",
				12,
				{{"x", "lane", 0, 60, 127, 1, ""}},
				{{"c", "bend", "after", 10, 125}},
			},
		},
		clips       = {{"a", "lead", "p", 0, false}},
	}
	for kind in ([2]string{"clap", "vst3"}) {
		fh, ok := acquire_fixture(t, kind)
		if !ok {return}
		defer release_fixture(&fh)
		id := "dev.sig.test.tone" if kind == "clap" else "BA43010274724D0EA6ED32719D412F71"
		// Simulate a native CLAP note-only port. On channel 15 VST3
		// advertises a parameter ID absent from its writable controls.
		errors := [3]string {
			"VST3 has no modulation mapping on this channel",
			"VST3 has no pressure mapping on this channel",
			"VST3 has no pitch bend mapping on this channel",
		}
		for controller, i in ([4]string{"mod", "pressure", "bend", "sustain"}) {
			p.patterns[0].expression[0].kind = controller
			s, why := h.plan_rehearsal(&p, "", "lead", "lane", m.RATE)
			if !testing.expect_value(t, why, "") {return}
			inst, err := h.open(kind, fh.path, id, live = true)
			if !testing.expect_value(t, err, "") {return}
			defer h.close(inst)
			if kind == "clap" {inst.clap_instance.ports.supports_midi = false}
			problem := h.prepare_listener(s, inst, m.BLOCK, nil, 1000)
			if controller == "sustain" {
				testing.expect_value(t, problem, "")
				testing.expect_value(t, h.release_rehearsal(s), "")
			} else {
				want :=
					"CLAP instrument needs MIDI input for expression" if kind == "clap" else errors[i]
				testing.expect_value(t, problem, want)
				testing.expect_value(t, inst.next_frame, -1)
			}
		}
	}
}

@(test)
rehearsal_controller_stop :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := model.Project {
		tempo_milli = 120000,
		meter       = {5, 8},
		tracks      = {{id = "lead", midi_channel = 16}},
		samples     = {{id = "lane", kind = model.SOUND_MIDI}},
		patterns    = {
			{
				"p",
				"Part",
				16,
				{{"x", "lane", 0, 60, 127, 1, ""}},
				{
					{"ped", "sustain", "before", 0, 127},
					{"wheel", "bend", "attack", 5, 16383},
					{"future", "bend", "after", 6, 8192},
				},
			},
		},
		clips       = {{"a", "lead", "p", 0, false}},
	}
	for kind in ([2]string{"clap", "vst3"}) {
		fh, ok := acquire_fixture(t, kind)
		if !ok {return}
		defer release_fixture(&fh)
		id := "dev.sig.test.tone" if kind == "clap" else "BA43010274724D0EA6ED32719D412F71"
		s, why := h.plan_rehearsal(&p, "", "lead", "lane", m.RATE)
		if !testing.expect_value(t, why, "") {return}
		inst, err := h.open(kind, fh.path, id, live = true)
		if !testing.expect_value(t, err, "") {return}
		defer h.close(inst)
		if !testing.expect_value(
			t,
			h.prepare_listener(s, inst, m.BLOCK, {{10, 0.125}}, 1000),
			"",
		) {return}
		block, problem := h.listen_block(s, nil, 1000)
		if !testing.expect_value(t, problem, "") ||
		   !testing.expect_value(t, len(block[0]), 128) {return}
		testing.expect_value(t, block[0][124], f32(0.125))
		testing.expect_value(t, block[0][125], f32(1))
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			problem = h.release_rehearsal(s)
		}
		if !testing.expect_value(t, problem, "") {return}
		// A fresh key after explicit stop must hear the neutral pitch wheel
		// and silence before the key, even though the previous off was held.
		buf: [2][4]f32
		ok = h.process_live(
			inst,
			{},
			{buf[0][:], buf[1][:]},
			{{offset = 2, key = 61, channel = 15, note_id = 1, velocity = 127}},
			nil,
			inst.next_frame,
			120,
		)
		testing.expect(t, ok)
		testing.expect_value(t, buf[0], [4]f32{0, 0, 0.5, 0.5})
	}
}
