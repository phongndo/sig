package core_tests

import "../../src/model"
import "../../src/session"
import "../../src/store"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
sound_identity_and_file_boundaries :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Score")
	edits := []session.Command {
		session.Sound_Create{"guide", "Guide", model.SOUND_MIDI},
		session.Sound_Create{"keys", "Keys", model.SOUND_KEYS},
		session.Track_Create{"lead", "Lead"},
		session.Pattern_Create{"p", "Theme", 1},
		session.Note_Insert{"p", "n", "guide", 0, 60, 100, nil},
		session.Clip_Insert{"c", "lead", "p", 0, nil},
	}
	if !testing.expect_value(t, session.apply(&s, {commands = edits}), "") {return}
	// Even a full-length one-shot and a same-name file must never turn a
	// virtual sound into a recording. Reject before consulting the lookup.
	probed := false
	lookup := session.Recording_Lookup {
		data = &probed,
		read = proc(data: rawptr, id: string) -> (int, int, string) {
			(^bool)(data)^ = true
			return 48000, 96000, ""
		},
	}
	invalid := []session.Command {
		session.Sound_Create{"bad", "Sound", ""},
		session.Sound_Create{"bad", "Sound", "keys-v2"},
		session.Sound_Create{"new", "", model.SOUND_KEYS},
		session.Sound_Create{"guide", "Duplicate", model.SOUND_KEYS},
		session.Import{"guide", "File"},
		session.Sample_Loop{"guide", 0, 0},
		session.Sample_Loop{"keys", 0, 64},
		session.Effect_Insert{"ir", "", "convolver", "guide"},
		session.Clip_Split{"c", "part", 24000},
	}
	for bad in invalid {
		ops := []session.Command{session.Tempo{130000}, bad}
		testing.expect(t, session.apply(&s, {commands = ops}, lookup) != "")
		testing.expect(t, s.revision == 1 && s.project.tempo_milli == 120000)
	}
	testing.expect(t, !probed)
	p := s.project
	clip, ok := model.initial_audio_clip(p.clips[0], p.patterns[0], p.tempo_milli, 48000, 96000)
	if !testing.expect(t, ok) {return}
	p.audio_clips = []model.Audio_Clip{clip}
	testing.expect(t, model.validate(&p) != "")
	p.audio_clips = nil
	p.samples = []model.Sample {
		{id = "guide", name = "Guide", kind = model.SOUND_MIDI, loop_end = 32},
	}
	testing.expect(t, model.validate(&p) != "")

	change := []session.Command{session.Note_Replace_Sample{"p", "guide", "keys"}}
	if !testing.expect_value(t, session.apply(&s, {commands = change}), "") {return}
	testing.expect_value(t, s.project.patterns[0].notes[0].sample, "keys")
	testing.expect_value(t, session.travel(&s, false, 2, "test"), "")
	testing.expect_value(t, s.project.patterns[0].notes[0].sample, "guide")
	testing.expect_value(t, session.travel(&s, true, 3, "test"), "")
	testing.expect_value(t, s.project.patterns[0].notes[0].sample, "keys")
}

@(test)
sound_schema_and_history :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	root, err := os.mkdir_temp("", "sig-sounds-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	path := fmt.aprintf("%s/project.json", root)
	s := session.create("Migration")
	s.project.samples = []model.Sample{{id = "a", name = "Wave", loop_end = 96}}
	s.revision = 2
	s.undo = []session.Snapshot{{project = s.project}}
	s.redo = []session.Snapshot{{project = s.project}}
	disk := store.compress(&s)
	disk.schema = 12
	legacy, ok := store.encode(disk)
	if !testing.expect(t, ok && !strings.contains(string(legacy), `"kind"`)) {return}
	if !testing.expect(t, os.write_entire_file(path, pre_freeze_fixture(legacy)) == nil) {return}
	loaded, why := store.load(root)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, loaded.schema, session.SCHEMA)
	for p in ([3]model.Project{loaded.project, loaded.undo[0].project, loaded.redo[0].project}) {
		testing.expect_value(t, p.samples[0], s.project.samples[0])
	}

	// Only redo has the newer sound. Neither unsupported kinds nor a
	// version downgrade can hide there, even with a WAV-only head.
	loaded.redo[0].project.samples = []model.Sample {
		{id = "a", name = "Keys", kind = model.SOUND_KEYS},
	}
	if !testing.expect_value(t, store.save(root, loaded), "") {return}
	reopened, problem := store.load(root)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect_value(t, session.travel(reopened, true, 2, "test"), "")
	testing.expect_value(t, reopened.project.samples[0].kind, model.SOUND_KEYS)
	fresh, read_err := os.read_entire_file(path, context.allocator)
	if !testing.expect(t, read_err == nil) {return}
	fresh = pre_freeze_fixture(fresh)
	if !testing.expect(t, store.manifest(fresh)) {return}
	invalid := [][2]string {
		{`"schema":14`, `"schema":12`},
		{`"kind":"keys-v1"`, `"kind":"future"`},
		{`"kind":"keys-v1"`, `"kind":null`},
		{`"kind":"keys-v1"`, `"kind":"midi","kind":"keys-v1"`},
		{`"loop_end":0,"kind"`, `"kind"`},
	}
	for pair in invalid {
		bad, changed := strings.replace(string(fresh), pair[0], pair[1], 1)
		if !testing.expect(t, changed && os.write_entire_file(path, bad) == nil) {return}
		_, reason := store.load(root)
		testing.expectf(t, reason != "", "accepted %s", pair[1])
	}
}
