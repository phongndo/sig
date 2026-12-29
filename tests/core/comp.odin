package core_tests

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "../../src/session"
import le "core:encoding/endian"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"

@(private = "file")
take_source :: proc(data: rawptr, id: string) -> (rate, frames: int, err: string) {
	if id != "s" {return 0, 0, "missing take"}
	return 48000, 4800, ""
}

@(private = "file")
take_state :: proc(ids: []string) -> session.State {
	s := session.create("Takes")
	p := &s.project
	p.samples = make([]model.Sample, 1)
	p.samples[0] = {
		id   = "s",
		name = "Mic",
	}
	p.patterns = make([]model.Pattern, 1)
	p.patterns[0] = {
		id     = "p",
		name   = "Voice",
		length = 192,
		notes  = make([]model.Note, 1),
	}
	p.patterns[0].notes[0] = {"n", "s", 0, 60, 127, 0}
	p.tracks = make([]model.Track, len(ids))
	p.clips = make([]model.Clip, len(ids))
	p.audio_clips = make([]model.Audio_Clip, len(ids))
	for id, i in ids {
		p.tracks[i] = {
			id   = id,
			name = id,
		}
		p.clips[i] = {id, id, "p", 0, i != 0}
		p.audio_clips[i] = {
			id        = id,
			sample    = "s",
			rate      = 48000,
			frames    = 4800,
			end_frame = 4800,
			fade_in   = 1600,
			fade_out  = 1900,
			fade_end  = 4800,
		}
	}
	return s
}

@(test)
take_choice_preserves_source_clock_and_fades :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	root, err := os.mkdir_temp("", "sig-takes-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", root)) == nil)
	raw := make([]byte, 44 + 4800 * 4)
	h := audio.header(48000, 2, 4800)
	copy(raw, h[:])
	for i in 0 ..< 4800 {
		le.unchecked_put_u16le(raw[44 + 4 * i:], u16(1000 + i))
		le.unchecked_put_u16le(raw[46 + 4 * i:], u16(-10000 + i))
	}
	testing.expect_value(t, files.publish(fmt.aprintf("%s/assets/s.wav", root), raw), "")
	ids := []string{"a", "b"}
	before := take_state(ids)
	s := before
	// At 120 BPM both cuts cross ramps, at native frames 550 and 3975.
	choice := session.Clip_Comp{"b", ids, 22, 159}
	lookup := session.Recording_Lookup {
		read = take_source,
	}
	if !testing.expect_value(
		t,
		session.apply(&s, {commands = []session.Command{choice}}, lookup),
		"",
	) {return}
	if !testing.expect_value(t, len(s.project.clips), 6) {return}
	testing.expect_value(t, len(s.undo), 1)
	for id in ids {
		center, ok := model.audio_clip(&s.project, id)
		testing.expect(t, ok && center.start_frame == 550 && center.end_frame == 3975)
		testing.expect(t, center.fade_in == 1600 && center.fade_out == 1900)
	}
	for c in s.project.clips {
		if c.id == "a" || c.id == "b" {
			testing.expect(t, c.tick == 22 && c.muted == (c.id == "a"))
		} else {
			testing.expect(t, c.muted == (c.track == "b"))
		}
	}
	for rate in ([5]int{8000, 44100, 48000, 96000, 192000}) {
		original := linear_mix(t, &before.project, root, rate, 4096)
		cut := linear_mix(t, &s.project, root, rate, 37)
		testing.expectf(
			t,
			len(original) > 0 && slice.equal(original, cut),
			"take changed output at %d Hz",
			rate,
		)
		if rate == 48000 && len(cut) > 2300 {
			testing.expect(t, cut[2150].x > 0 && cut[2150].y < 0)
		}
	}
	cut := s.project
	testing.expect_value(t, session.travel(&s, false, 1, "cli"), "")
	testing.expect(t, slice.equal(s.project.audio_clips, before.project.audio_clips))
	testing.expect(t, slice.equal(s.project.clips, before.project.clips))
	testing.expect_value(t, session.travel(&s, true, 2, "cli"), "")
	testing.expect(t, slice.equal(s.project.clips, cut.clips))
	choice.id = "a"
	testing.expect_value(t, session.apply(&s, {commands = []session.Command{choice}}, lookup), "")
	testing.expect(t, slice.equal(s.project.audio_clips, cut.audio_clips))
	for c in s.project.clips {testing.expect_value(t, c.muted, c.track == "b")}
}

@(test)
take_selection_is_atomic :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	ids := []string{"a", "b"}
	before := take_state(ids)
	lookup := session.Recording_Lookup {
		read = take_source,
	}
	choice := session.Clip_Comp{"b", ids, 1, 191}
	bad := []session.Clip_Comp {
		{"a", ids[:1], 1, 191},
		{"a", []string{"a", "a"}, 1, 191},
		{"z", ids, 1, 191},
		{"a", []string{"a", "missing"}, 1, 191},
		{"b", ids, 1, 1},
		{"b", ids, -1, 10},
		{"b", ids, 1, 193},
		{"b", ids, 0, max(int)},
		{"b", make([]string, session.MAX_TAKES + 1), 1, 191},
	}
	s := before
	for op in bad {
		testing.expect(
			t,
			session.apply(
				&s,
				{commands = []session.Command{session.Clip_Mute{"a", true}, op}},
				lookup,
			) !=
			"",
		)
		testing.expect(t, s.revision == 0 && len(s.undo) == 0 && !s.project.clips[0].muted)
	}
	batch := session.Batch {
		commands = []session.Command{choice},
	}
	testing.expect(t, session.apply(&s, batch) != "")
	testing.expect(
		t,
		session.apply(
			&s,
			{commands = []session.Command{choice, session.Clip_Remove{"missing"}}},
			lookup,
		) !=
		"",
	)
	testing.expect(t, s.revision == 0 && len(s.undo) == 0 && !s.project.clips[0].muted)
	testing.expect_value(t, s.project.audio_clips[0].end_frame, 4800)
	s = take_state(ids)
	s.project.clips[1].track = "a"
	testing.expect(t, session.apply(&s, batch, lookup) != "")
	s = take_state(ids)
	s.project.audio_clips = s.project.audio_clips[:1]
	testing.expect(t, session.apply(&s, batch, lookup) != "")
	s = take_state(ids)
	s.project.audio_clips[1].frames += 1
	testing.expect(t, session.apply(&s, batch, lookup) != "")
	s = take_state(ids)
	// One source begins 24 frames late. Keep the one-frame handle on its original clock.
	s.project.audio_clips[1].origin_frame = -24
	s.project.clips[1].tick = model.tick_at_source(s.project.audio_clips[1], 120000, 0)
	if !testing.expect_value(t, session.apply(&s, batch, lookup), "") {return}
	center, ok := model.audio_clip(&s.project, "b")
	testing.expect(t, ok && center.start_frame == 1 && center.origin_frame == -24)
	testing.expect(
		t,
		session.apply(
			&s,
			{commands = []session.Command{session.Clip_Comp{"a", ids, 0, 191}}},
			lookup,
		) !=
		"",
	)
	testing.expect_value(t, s.revision, 1)
}

@(test)
take_selection_limits :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	ids := make([]string, session.MAX_TAKES)
	for &id, i in ids {id = fmt.aprintf("mic-%02d", i)}
	lookup := session.Recording_Lookup {
		read = take_source,
	}
	s := take_state(ids)
	choice := session.Clip_Comp{ids[len(ids) - 1], ids, 1, 191}
	batch := session.Batch {
		commands = []session.Command{choice},
	}
	if !testing.expect_value(t, session.apply(&s, batch, lookup), "") {return}
	testing.expect_value(t, len(s.project.clips), 3 * len(ids))
	testing.expect_value(t, len(s.project.audio_clips), 3 * len(ids))
	for id, i in ids {testing.expect_value(t, s.project.clips[i].muted, id != choice.id)}

	// Fill the available space with existing names, leaving one slot short.
	s = take_state(ids)
	capacity := make([]model.Clip, model.MAX_CLIPS - 2 * len(ids) + 1)
	copy(capacity, s.project.clips)
	for &c, i in capacity[len(ids):] {
		c = {fmt.aprintf("take-%d", i + 1), ids[0], "p", 0, true}
	}
	s.project.clips = capacity
	testing.expect(t, session.apply(&s, batch, lookup) != "")
	testing.expect(t, len(s.project.clips) == len(capacity) && s.revision == 0)
	s.project.clips = capacity[:len(capacity) - 1]
	if !testing.expect_value(t, session.apply(&s, batch, lookup), "") {return}
	testing.expect_value(t, len(s.project.clips), model.MAX_CLIPS)
	// At the cap, the original IDs still select a different take without re-cutting.
	choice.id = ids[0]
	testing.expect_value(t, session.apply(&s, {commands = []session.Command{choice}}, lookup), "")
	testing.expect_value(t, len(s.project.clips), model.MAX_CLIPS)
}
