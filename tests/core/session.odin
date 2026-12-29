package core_tests

import "../../src/api"
import "../../src/files"
import "../../src/session"
import "../../src/store"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(test)
replace_entire_pattern_sound :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	s := session.create("Try a different sound")
	commands := []session.Command {
		session.Import{"old", "Old"},
		session.Import{"new", "New"},
		session.Pattern_Create{"p", "P", 1},
		session.Note_Insert{"p", "a", "old", 13, 67, 57, 31},
		session.Note_Insert{"p", "b", "old", 13, 76, 79, nil},
		session.Note_Insert{"p", "c", "new", 13, 76, 79, nil},
		session.Pattern_Clone{"q", "Q", "p"},
	}
	testing.expect_value(t, session.apply(&s, {commands = commands, origin = "test"}), "")
	original := s.project.patterns[0].notes
	change := session.Note_Replace_Sample{"p", "old", "new"}
	for bad in ([]session.Note_Replace_Sample{{"p", "old", "old"}, {"q", "old", "absent"}, {"x", "old", "new"}, change}) {
		testing.expect(
			t,
			session.apply(&s, {commands = []session.Command{change, bad}, origin = "test"}) != "",
		)
		testing.expect_value(t, s.revision, 1)
		testing.expect_value(t, s.project.patterns[0].notes[0].sample, "old")
	}
	testing.expect_value(
		t,
		session.apply(&s, {commands = []session.Command{change}, origin = "test"}),
		"",
	)
	testing.expect_value(t, len(s.project.patterns[0].notes), 3)
	for n, i in original {
		expected := n
		expected.sample = "new"
		testing.expect_value(t, s.project.patterns[0].notes[i], expected)
		testing.expect_value(t, s.project.patterns[1].notes[i], n)
	}
	testing.expect_value(t, session.travel(&s, false, 2, "test"), "")
	testing.expect_value(t, s.project.patterns[0].notes[0].sample, "old")
}

@(test)
transactions :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	s := session.create("Fixture")
	edits := make([]session.Command, 1004)
	edits[0] = session.Track_Create{"a", "A"}
	edits[1] = session.Pattern_Create{"p", "Beat", 1}
	edits[2] = session.Import{"kick", "Pulse"}
	edits[3] = session.Clip_Insert{"one", "a", "p", 0, nil}
	for i in 0 ..< 1000 {
		edits[i + 4] = session.Note_Insert{"p", fmt.aprintf("n%d", i), "kick", i, 60, 127, nil}
	}
	batch := session.Batch {
		commands          = edits,
		origin            = "test",
		expected_revision = 0,
		dry_run           = true,
	}
	testing.expect_value(t, session.apply(&s, batch), "")
	testing.expect_value(t, s.revision, 0)
	batch.dry_run = false
	testing.expect_value(t, session.apply(&s, batch), "")
	testing.expect_value(t, len(s.project.patterns[0].notes), 1000)
	testing.expect(t, session.apply(&s, batch) != "")
	fail := session.Batch {
		commands = []session.Command{session.Note_Remove{"p", "n1"}, session.Track_Remove{"a"}},
	}
	testing.expect(t, session.apply(&s, fail) != "")
	testing.expect_value(t, s.project.patterns[0].notes[1].id, "n1")
	testing.expect_value(t, len(s.undo), 1)
	testing.expect_value(t, session.travel(&s, false, 1, "test"), "")
	testing.expect_value(t, len(s.project.patterns), 0)
	testing.expect_value(t, session.travel(&s, true, 2, "test"), "")
	testing.expect_value(t, len(s.project.patterns[0].notes), 1000)
	testing.expect_value(
		t,
		session.apply(
			&s,
			{
				commands = []session.Command {
					session.Pattern_Clone{"q", "Variation", "p"},
					session.Note_Remove{"q", "n1"},
				},
			},
		),
		"",
	)
	testing.expect_value(t, len(s.project.patterns[0].notes), 1000)
	testing.expect_value(t, len(s.project.patterns[1].notes), 999)
	testing.expect_value(t, s.project.patterns[1].notes[1].id, "n2")
}

@(test)
persistence :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	tmp, e := os.mkdir_temp("", "sig-core-*", context.allocator)
	testing.expect(t, e == nil)
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/demo.sigproj", tmp)
	testing.expect_value(t, store.create(root, "Demo"), "")
	lock, _ := files.acquire(root)
	testing.expect(t, lock >= 0)
	defer files.close(lock)
	second, lock_err := files.acquire(root)
	testing.expect(t, second < 0 && lock_err == "busy")
	s, why := store.load(root)
	testing.expect_value(t, why, "")
	if s == nil {return}
	testing.expect_value(
		t,
		session.apply(s, {commands = []session.Command{session.Track_Create{"a", "Room 🎚"}}}),
		"",
	)
	testing.expect_value(t, store.save(root, s), "")
	before, _ := json.marshal(s^)
	loaded, err := store.load(root)
	testing.expect_value(t, err, "")
	if loaded == nil {return}
	after, _ := json.marshal(loaded^)
	testing.expect_value(t, string(before), string(after))
	for bad in ([]string{"{", `{"schema":2}`, `{"schema":1,"project":{"name":"X","tempo_milli":120000,"tracks":[{"id":"../","name":"A"}]}}`}) {
		testing.expect(t, os.write_entire_file(fmt.aprintf("%s/project.json", root), bad) == nil)
		_, problem := store.load(root)
		testing.expect(t, problem != "")
	}
}

@(test)
clone_after_deletion :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	s := session.create("Draft")
	ops := make([]session.Command, 4096)
	ops[0] = session.Pattern_Create{"p", "Empty", 1}
	for i in 0 ..< 2000 {
		id := fmt.aprintf("n%d", i)
		ops[1 + i] = session.Note_Insert{"p", id, "s", i, 60, 127, nil}
		ops[2001 + i] = session.Note_Remove{"p", id}
	}
	for i in 4001 ..< len(ops) {
		ops[i] = session.Pattern_Clone{fmt.aprintf("copy%d", i), "Copy", "p"}
	}
	testing.expect_value(t, session.apply(&s, {commands = ops}), "")
	testing.expect_value(t, len(s.project.patterns), 96)
	for p in s.project.patterns {testing.expect_value(t, len(p.notes), 0)}
}

@(test)
require_manifest_types :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	// The general decoder accepts integral numbers in strings.
	data := transmute([]byte)string(
		`{"schema":1,"revision":0,"origin":"cli","request_id":"","undo":[],"redo":[],"project":{"name":"A","tracks":[],"patterns":[],"clips":[],"samples":[],"tempo_milli":"120000"}}`,
	)
	state: session.State
	testing.expect(t, json.unmarshal(data, &state, .JSON) == nil)
	testing.expect_value(t, state.project.tempo_milli, 120000)
	testing.expect(t, !store.manifest(data))
	state.origin = "bad\x00origin"
	testing.expect(t, session.validate(&state) != "")
}

@(test)
mute_solo_commands_and_roundtrip :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, e := os.mkdir_temp("", "sig-mixer-*", context.allocator)
	testing.expect(t, e == nil)
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/mixer.sigproj", tmp)
	testing.expect_value(t, store.create(root, "Mixer"), "")

	s, err := store.load(root)
	testing.expect_value(t, err, "")
	if s == nil {return}
	testing.expect_value(t, s.schema, session.SCHEMA)

	testing.expect_value(
		t,
		session.apply(
			s,
			{
				origin = "test",
				commands = []session.Command {
					session.Track_Create{"drums", "Drums"},
					session.Track_Create{"bass", "Bass"},
				},
			},
		),
		"",
	)
	testing.expect_value(t, s.project.tracks[0].muted, false)
	testing.expect_value(t, s.project.tracks[0].solo, false)
	testing.expect_value(t, s.project.tracks[1].muted, false)
	testing.expect_value(t, s.project.tracks[1].solo, false)

	testing.expect_value(
		t,
		session.apply(
			s,
			{
				origin = "test",
				commands = []session.Command {
					session.Mixer_Mute{"drums", true},
					session.Mixer_Solo{"bass", true},
				},
			},
		),
		"",
	)
	testing.expect_value(t, s.project.tracks[0].muted, true)
	testing.expect_value(t, s.project.tracks[0].solo, false)
	testing.expect_value(t, s.project.tracks[1].muted, false)
	testing.expect_value(t, s.project.tracks[1].solo, true)

	// Mixer_Set preserves mute and solo; unknown tracks fail atomically.
	testing.expect_value(
		t,
		session.apply(
			s,
			{origin = "test", commands = []session.Command{session.Mixer_Set{"drums", -6, 0.5}}},
		),
		"",
	)
	testing.expect_value(t, s.project.tracks[0].gain_db, -6.0)
	testing.expect_value(t, s.project.tracks[0].pan, 0.5)
	testing.expect_value(t, s.project.tracks[0].muted, true)
	testing.expect_value(t, s.project.tracks[0].solo, false)

	testing.expect(
		t,
		session.apply(
			s,
			{
				origin = "test",
				commands = []session.Command {
					session.Mixer_Mute{"drums", false},
					session.Mixer_Mute{"missing", true},
				},
			},
		) !=
		"",
	)
	testing.expect(
		t,
		session.apply(
			s,
			{origin = "test", commands = []session.Command{session.Mixer_Solo{"missing", true}}},
		) !=
		"",
	)
	testing.expect_value(t, s.project.tracks[0].muted, true)

	// Undo/redo preserve mute and solo cleanly.
	testing.expect_value(t, session.travel(s, false, nil, "test"), "")
	testing.expect_value(t, s.project.tracks[0].gain_db, 0.0)
	testing.expect_value(t, s.project.tracks[0].muted, true)
	testing.expect_value(t, session.travel(s, false, nil, "test"), "")
	testing.expect_value(t, s.project.tracks[0].muted, false)
	testing.expect_value(t, s.project.tracks[1].solo, false)
	testing.expect_value(t, session.travel(s, true, nil, "test"), "")
	testing.expect_value(t, s.project.tracks[0].muted, true)
	testing.expect_value(t, s.project.tracks[1].solo, true)

	// Persist as current schema (including undo/redo history) and roundtrip.
	testing.expect_value(t, store.save(root, s), "")
	raw, io_err := os.read_entire_file(fmt.aprintf("%s/project.json", root), context.allocator)
	testing.expect(t, io_err == nil)
	testing.expect(t, store.manifest(raw))

	reloaded, load_err := store.load(root)
	testing.expect_value(t, load_err, "")
	if reloaded == nil {return}
	testing.expect_value(t, reloaded.schema, session.SCHEMA)
	testing.expect_value(t, reloaded.project.tracks[0].muted, true)
	testing.expect_value(t, reloaded.project.tracks[1].solo, true)
	testing.expect_value(t, len(reloaded.undo), len(s.undo))
	testing.expect_value(t, len(reloaded.redo), len(s.redo))
	before, _ := json.marshal(s^)
	after, _ := json.marshal(reloaded^)
	testing.expect_value(t, string(before), string(after))
}

@(test)
schema_v1_migration_and_strict_manifest :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, e := os.mkdir_temp("", "sig-migrate-*", context.allocator)
	testing.expect(t, e == nil)
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/legacy.sigproj", tmp)
	testing.expect_value(t, store.create(root, "Legacy"), "")
	manifest_path := fmt.aprintf("%s/project.json", root)

	// Golden schema 1 manifest with tracks in project, undo, and redo.
	v1_golden := `{"schema":1,"revision":2,"project":{"name":"Legacy","tempo_milli":120000,"tracks":[{"id":"drums","name":"Drums","gain_db":-3.5,"pan":-0.25}],"patterns":[],"clips":[],"samples":[]},"undo":[{"project":{"name":"Legacy","tempo_milli":120000,"tracks":[{"id":"drums","name":"Drums","gain_db":0,"pan":0}],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":"r1"}],"redo":[{"project":{"name":"Legacy","tempo_milli":120000,"tracks":[{"id":"drums","name":"Drums","gain_db":-6,"pan":0.5}],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":"r2"}],"origin":"cli","request_id":"r3"}`
	testing.expect(t, store.manifest(transmute([]byte)v1_golden))
	testing.expect(t, os.write_entire_file(manifest_path, v1_golden) == nil)

	// Loading migrates in memory without modifying project.json on disk.
	s, err := store.load(root)
	testing.expect_value(t, err, "")
	if s == nil {return}
	testing.expect_value(t, s.schema, session.SCHEMA)
	testing.expect_value(t, s.revision, 2)
	testing.expect_value(t, len(s.project.tracks), 1)
	testing.expect_value(t, s.project.tracks[0].gain_db, -3.5)
	testing.expect_value(t, s.project.tracks[0].pan, -0.25)
	testing.expect_value(t, s.project.tracks[0].muted, false)
	testing.expect_value(t, s.project.tracks[0].solo, false)
	testing.expect_value(t, len(s.undo), 1)
	testing.expect_value(t, s.undo[0].project.tracks[0].muted, false)
	testing.expect_value(t, s.undo[0].project.tracks[0].solo, false)
	testing.expect_value(t, len(s.redo), 1)
	testing.expect_value(t, s.redo[0].project.tracks[0].gain_db, -6.0)
	testing.expect_value(t, s.redo[0].project.tracks[0].muted, false)
	testing.expect_value(t, s.redo[0].project.tracks[0].solo, false)

	on_disk, io_err := os.read_entire_file(manifest_path, context.allocator)
	testing.expect(t, io_err == nil)
	testing.expect_value(t, string(on_disk), v1_golden)

	// Out-of-order top-level keys (project before schema: 1) also migrate cleanly.
	v1_reordered := `{"project":{"name":"Legacy","tempo_milli":120000,"tracks":[{"id":"drums","name":"Drums","gain_db":0,"pan":0}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":"","revision":0,"schema":1}`
	testing.expect(t, store.manifest(transmute([]byte)v1_reordered))

	// Explicit save writes current schema and preserves history.
	testing.expect_value(
		t,
		session.apply(
			s,
			{origin = "test", commands = []session.Command{session.Mixer_Solo{"drums", true}}},
		),
		"",
	)
	testing.expect_value(t, store.save(root, s), "")
	saved_bytes, save_io_err := os.read_entire_file(manifest_path, context.allocator)
	testing.expect(t, save_io_err == nil)
	testing.expect(t, store.manifest(saved_bytes))
	reloaded, reload_err := store.load(root)
	testing.expect_value(t, reload_err, "")
	if reloaded == nil {return}
	testing.expect_value(t, reloaded.schema, session.SCHEMA)
	testing.expect_value(t, reloaded.project.tracks[0].solo, true)
	testing.expect_value(t, len(reloaded.undo), 2)
	testing.expect_value(t, reloaded.undo[1].project.tracks[0].gain_db, -3.5)
	testing.expect_value(t, reloaded.undo[1].project.tracks[0].solo, false)

	// Invalid manifests: mixed-field, missing required, wrong types, duplicates, unsupported schema.
	invalid := []string {
		// Schema 1 mixed-field: 4 fields replacing required pan with muted.
		`{"schema":1,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"muted":false}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 1 mixed-field: 4 fields replacing gain_db and pan with muted and solo.
		`{"schema":1,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","muted":false,"solo":false}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 1 mixed-field: v1 fields plus only muted.
		`{"schema":1,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0,"muted":false}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 1 mixed-field: schema 1 header with v2 track fields.
		`{"schema":1,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 1 mixed across project and undo history.
		`{"schema":1,"revision":1,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0}],"patterns":[],"clips":[],"samples":[]},"undo":[{"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":""}],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 1 missing required pan.
		`{"schema":1,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 1 missing required top-level request_id.
		`{"schema":1,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli"}`,
		// Schema 1 duplicate gain_db in place of pan.
		`{"schema":1,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"gain_db":0}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 2 missing required muted and solo.
		`{"schema":2,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 2 missing required solo.
		`{"schema":2,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0,"muted":false}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 2 missing required muted.
		`{"schema":2,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0,"solo":true}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 2 mixed with v1 track in undo history.
		`{"schema":2,"revision":1,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[],"clips":[],"samples":[]},"undo":[{"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0}],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":""}],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 2 duplicate muted in place of solo.
		`{"schema":2,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0,"muted":false,"muted":true}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 2 wrong type for muted (string, integer, null).
		`{"schema":2,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0,"muted":"false","solo":false}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":2,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0,"muted":0,"solo":false}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":2,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0,"muted":false,"solo":null}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Unknown extra field.
		`{"schema":2,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"t","name":"T","gain_db":0,"pan":0,"muted":false,"solo":false,"extra":true}],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Unsupported schemas.
		`{"schema":0,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":6,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":7,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
	}
	for bad, i in invalid {
		testing.expectf(
			t,
			!store.manifest(transmute([]byte)bad),
			"invalid manifest #%d accepted",
			i,
		)
		testing.expect(t, os.write_entire_file(manifest_path, bad) == nil)
		_, problem := store.load(root)
		testing.expectf(t, problem != "", "invalid manifest #%d loaded", i)
	}
}

@(test)
api_mixer_mute_solo_commands :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	s := api.schemas()
	mute_schema, has_mute := s["mixer.mute"]
	solo_schema, has_solo := s["mixer.solo"]
	testing.expect(t, has_mute)
	testing.expect(t, has_solo)
	testing.expect_value(t, mute_schema["track"], "string")
	testing.expect_value(t, mute_schema["value"], "boolean")
	testing.expect_value(t, solo_schema["track"], "string")
	testing.expect_value(t, solo_schema["value"], "boolean")

	valid_json := `{"version":1,"commands":[{"op":"mixer.mute","track":"drums","value":true},{"op":"mixer.solo","track":"bass","value":false}]}`
	parsed, parse_err := json.parse(transmute([]byte)valid_json, .JSON, true)
	testing.expect(t, parse_err == nil)
	b, batch_err := api.batch(parsed.(json.Object), "test", false)
	testing.expect_value(t, batch_err, "")
	if !testing.expect_value(t, len(b.commands), 2) {return}
	mute, ok_mute := b.commands[0].(session.Mixer_Mute)
	solo, ok_solo := b.commands[1].(session.Mixer_Solo)
	testing.expect(t, ok_mute && ok_solo)
	testing.expect_value(t, mute, session.Mixer_Mute{"drums", true})
	testing.expect_value(t, solo, session.Mixer_Solo{"bass", false})

	for bad in ([]string{`{"version":2,"commands":[{"op":"mixer.mute","track":"drums","value":true}]}`, `{"version":1,"commands":[{"op":"mixer.mute","track":"drums","value":"true"}]}`, `{"version":1,"commands":[{"op":"mixer.mute","track":"drums","value":1}]}`, `{"version":1,"commands":[{"op":"mixer.solo","track":"drums","value":null}]}`, `{"version":1,"commands":[{"op":"mixer.solo","track":"drums"}]}`, `{"version":1,"commands":[{"op":"mixer.mute","track":"drums","value":true,"extra":false}]}`}) {
		val, err := json.parse(transmute([]byte)bad, .JSON, true)
		testing.expect(t, err == nil)
		_, why := api.batch(val.(json.Object), "test", false)
		testing.expectf(t, why != "", "bad batch accepted: %s", bad)
	}
}
