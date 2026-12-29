package core_tests

import "../../src/api"
import "../../src/model"
import "../../src/session"
import "../../src/store"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(test)
api_mixer_route_and_send_commands :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	s := api.schemas()
	route_s, has_route := s["mixer.route"]
	send_s, has_send := s["mixer.send"]
	rm_s, has_rm := s["mixer.remove_send"]
	testing.expect(t, has_route && has_send && has_rm)
	testing.expect_value(t, route_s["track"], "string")
	testing.expect_value(t, route_s["output"], "string")
	testing.expect_value(t, send_s["track"], "string")
	testing.expect_value(t, send_s["output"], "string")
	testing.expect_value(t, send_s["gain_db"], "number")
	testing.expect_value(t, rm_s["track"], "string")
	testing.expect_value(t, rm_s["output"], "string")

	valid :=
		`{"version":1,"commands":[` +
		`{"op":"mixer.route","track":"drums","output":"bus"},` +
		`{"op":"mixer.route","track":"bus","output":""},` +
		`{"op":"mixer.send","track":"drums","output":"reverb","gain_db":-6.5},` +
		`{"op":"mixer.remove_send","track":"drums","output":"reverb"}` +
		`]}`
	parsed, p_err := json.parse(transmute([]byte)valid, .JSON, true)
	testing.expect(t, p_err == nil)
	b, b_err := api.batch(parsed.(json.Object), "test", false)
	testing.expect_value(t, b_err, "")
	if !testing.expect_value(t, len(b.commands), 4) {return}
	c0, ok0 := b.commands[0].(session.Mixer_Route)
	c1, ok1 := b.commands[1].(session.Mixer_Route)
	c2, ok2 := b.commands[2].(session.Mixer_Send)
	c3, ok3 := b.commands[3].(session.Mixer_Remove_Send)
	testing.expect(t, ok0 && ok1 && ok2 && ok3)
	testing.expect_value(t, c0, session.Mixer_Route{"drums", "bus"})
	testing.expect_value(t, c1, session.Mixer_Route{"bus", ""})
	testing.expect_value(t, c2, session.Mixer_Send{"drums", "reverb", -6.5})
	testing.expect_value(t, c3, session.Mixer_Remove_Send{"drums", "reverb"})

	for bad in ([]string{`{"version":1,"commands":[{"op":"mixer.route","track":"drums"}]}`, `{"version":1,"commands":[{"op":"mixer.route","track":"drums","output":"bus","gain_db":0}]}`, `{"version":1,"commands":[{"op":"mixer.send","track":"drums","output":"rev","gain_db":"-6"}]}`, `{"version":1,"commands":[{"op":"mixer.remove_send","track":"drums"}]}`}) {
		v, e := json.parse(transmute([]byte)bad, .JSON, true)
		testing.expect(t, e == nil)
		_, why := api.batch(v.(json.Object), "test", false)
		testing.expectf(t, why != "", "bad batch accepted: %s", bad)
	}
}

@(test)
session_mixer_routes_transactions_and_history :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	s := session.create("Routing")
	setup := []session.Command {
		session.Track_Create{"drums", "Drums"},
		session.Track_Create{"bus", "Drum Bus"},
		session.Track_Create{"sub", "Sub Bus"},
		session.Track_Create{"rev", "Reverb"},
		session.Mixer_Route{"drums", "bus"},
		session.Mixer_Send{"drums", "rev", -9.0},
	}
	testing.expect_value(t, session.apply(&s, {origin = "test", commands = setup}), "")
	testing.expect_value(t, len(s.project.routes), 2)
	testing.expect_value(t, s.project.routes[0], model.Route{"drums", "bus", 0, false})
	testing.expect_value(t, s.project.routes[1], model.Route{"drums", "rev", -9.0, true})

	// Main route replacement and send level update are independent of each other.
	testing.expect_value(
		t,
		session.apply(
			&s,
			{
				origin = "test",
				commands = []session.Command {
					session.Mixer_Route{"drums", "sub"},
					session.Mixer_Send{"drums", "rev", -3.5},
				},
			},
		),
		"",
	)
	testing.expect_value(t, len(s.project.routes), 2)
	testing.expect_value(t, s.project.routes[0], model.Route{"drums", "sub", 0, false})
	testing.expect_value(t, s.project.routes[1], model.Route{"drums", "rev", -3.5, true})

	// Unrelated edits preserve existing routes.
	testing.expect_value(
		t,
		session.apply(
			&s,
			{
				origin = "test",
				commands = []session.Command {
					session.Tempo{128000},
					session.Track_Rename{"sub", "Main Sub"},
					session.Mixer_Set{"sub", -2, 0},
				},
			},
		),
		"",
	)
	testing.expect_value(t, len(s.project.routes), 2)
	testing.expect_value(t, s.project.routes[0], model.Route{"drums", "sub", 0, false})

	// Strict final-transaction rejections leave project unchanged:
	// cycle, duplicate main+send, remove referenced track, remove main via remove_send, invalid send gain.
	for bad in ([][]session.Command{{session.Mixer_Route{"sub", "drums"}}, {session.Mixer_Send{"drums", "sub", -6}}, {session.Track_Remove{"sub"}}, {session.Track_Remove{"drums"}}, {session.Track_Remove{"rev"}}, {session.Mixer_Remove_Send{"drums", "sub"}}, {session.Mixer_Remove_Send{"drums", "bus"}}, {session.Mixer_Send{"drums", "bus", 1.0}}}) {
		testing.expect(t, session.apply(&s, {origin = "test", commands = bad}) != "")
		testing.expect_value(t, len(s.project.routes), 2)
	}

	// Clearing main route to master ("") keeps sends; removing send + track in one batch succeeds.
	testing.expect_value(
		t,
		session.apply(
			&s,
			{
				origin = "test",
				commands = []session.Command {
					session.Mixer_Route{"drums", ""},
					session.Track_Remove{"sub"},
				},
			},
		),
		"",
	)
	testing.expect_value(t, len(s.project.routes), 1)
	testing.expect_value(t, s.project.routes[0], model.Route{"drums", "rev", -3.5, true})

	// Undo restores the removed track and main route cleanly; redo reapplies.
	testing.expect_value(t, session.travel(&s, false, nil, "test"), "")
	testing.expect_value(t, len(s.project.routes), 2)
	testing.expect_value(t, s.project.routes[0], model.Route{"drums", "sub", 0, false})
	testing.expect_value(t, session.travel(&s, true, nil, "test"), "")
	testing.expect_value(t, len(s.project.routes), 1)

	// Removing the remaining send succeeds and leaves routes empty.
	testing.expect_value(
		t,
		session.apply(
			&s,
			{
				origin = "test",
				commands = []session.Command{session.Mixer_Remove_Send{"drums", "rev"}},
			},
		),
		"",
	)
	testing.expect_value(t, len(s.project.routes), 0)
}

@(test)
store_schema_v6_roundtrip_detach_and_legacy_migrations :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, e := os.mkdir_temp("", "sig-schema6-*", context.allocator)
	testing.expect(t, e == nil)
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/mix.sigproj", tmp)
	testing.expect_value(t, store.create(root, "Mix"), "")
	manifest_path := fmt.aprintf("%s/project.json", root)

	// Round-trip schema 6 routes across save, bit-identical encode, load, and Validated cache detach.
	s, l_err := store.load(root)
	testing.expect_value(t, l_err, "")
	if s == nil {return}
	testing.expect_value(t, s.schema, session.SCHEMA)
	testing.expect_value(
		t,
		session.apply(
			s,
			{
				origin = "test",
				commands = []session.Command {
					session.Track_Create{"a", "A"},
					session.Track_Create{"b", "B"},
					session.Mixer_Route{"a", "b"},
				},
			},
		),
		"",
	)
	testing.expect_value(
		t,
		session.apply(
			s,
			{origin = "test", commands = []session.Command{session.Mixer_Send{"b", "a", -6}}},
		) !=
		"",
		true,
	)
	testing.expect_value(
		t,
		session.apply(
			s,
			{
				origin = "test",
				commands = []session.Command {
					session.Track_Create{"r", "Rev"},
					session.Mixer_Send{"a", "r", -12},
				},
			},
		),
		"",
	)
	testing.expect_value(t, session.travel(s, false, nil, "test"), "")

	keep: store.Validated
	testing.expect_value(t, store.save(root, s, keep = &keep), "")
	raw, io_err := os.read_entire_file(manifest_path, context.allocator)
	testing.expect(t, io_err == nil)
	testing.expect(t, store.manifest(raw))

	// Bit-identical to json.marshal.
	ref_json, j_err := json.marshal(store.compress(s), {})
	testing.expect(t, j_err == nil)
	testing.expect_value(t, string(raw), string(ref_json))

	// Load via Validated cache into a fresh arena (verifies routes strings are detached cleanly).
	b_arena: vm.Arena
	defer vm.arena_destroy(&b_arena)
	reloaded: ^session.State
	r_err: string
	{
		context.allocator = vm.arena_allocator(&b_arena)
		reloaded, r_err = store.load(root, previous = &keep)
	}
	testing.expect_value(t, r_err, "")
	if reloaded == nil {return}
	testing.expect_value(t, reloaded.schema, session.SCHEMA)
	testing.expect_value(t, len(reloaded.project.routes), 1)
	testing.expect_value(t, reloaded.project.routes[0], model.Route{"a", "b", 0, false})
	testing.expect_value(t, len(reloaded.redo), 1)
	testing.expect_value(t, len(reloaded.redo[0].project.routes), 2)
	testing.expect_value(t, reloaded.redo[0].project.routes[1], model.Route{"a", "r", -12, true})

	// Migrate legacy schemas 1..5 (head + undo + redo without routes) -> schema 6 with empty routes.
	legacy_manifests := []string {
		`{"schema":1,"revision":2,"project":{"name":"L1","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0}],"patterns":[],"clips":[],"samples":[]},"undo":[{"project":{"name":"L1","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":""}],"redo":[{"project":{"name":"L1","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":-3,"pan":0}],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":""}],"origin":"cli","request_id":""}`,
		`{"schema":2,"revision":1,"project":{"name":"L2","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[],"clips":[],"samples":[]},"undo":[{"project":{"name":"L2","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":""}],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":3,"revision":1,"project":{"name":"L3","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[{"id":"p","name":"P","length":3840,"notes":[{"id":"n","sample":"k","tick":0,"key":60,"velocity":100,"duration":0}]}],"clips":[{"id":"c","track":"a","pattern":"p","tick":0}],"samples":[{"id":"k","name":"K","loop_start":0,"loop_end":0}]},"undo":[{"project":{"name":"L3","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":""}],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":4,"revision":1,"project":{"name":"L4","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[],"clips":[],"samples":[]},"undo":[{"project":{"name":"L4","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":"","reuse":[]}],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":5,"revision":2,"project":{"name":"L5","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[{"id":"p","name":"P","length":3840,"notes":[]}],"clips":[{"id":"c","track":"a","pattern":"p","tick":0,"muted":false}],"samples":[]},"undo":[{"project":{"name":"L5","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":"","reuse":[]}],"redo":[{"project":{"name":"L5","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":"","reuse":[]}],"origin":"cli","request_id":""}`,
	}
	for m, idx in legacy_manifests {
		testing.expectf(
			t,
			store.manifest(transmute([]byte)m),
			"legacy v%d manifest rejected",
			idx + 1,
		)
		testing.expect(t, os.write_entire_file(manifest_path, m) == nil)
		loaded, err := store.load(root)
		testing.expectf(t, err == "", "legacy v%d load failed: %s", idx + 1, err)
		if loaded == nil {continue}
		testing.expect_value(t, loaded.schema, session.SCHEMA)
		testing.expect_value(t, len(loaded.project.routes), 0)
		for u in loaded.undo {testing.expect_value(t, len(u.project.routes), 0)}
		for r in loaded.redo {testing.expect_value(t, len(r.project.routes), 0)}
	}

	// Reject mixed schema 5/6 manifests, schema 5 with routes, schema 6 missing routes, bad route fields.
	bad_manifests := []string {
		`{"schema":5,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":6,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":6,"revision":1,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[]},"undo":[{"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":"","reuse":[]}],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":6,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0,"muted":false,"solo":false},{"id":"b","name":"B","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[],"clips":[],"samples":[],"routes":[{"source":"a","destination":"b","gain_db":0}]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":7,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
	}
	for bad, i in bad_manifests {
		testing.expectf(t, !store.manifest(transmute([]byte)bad), "bad manifest #%d accepted", i)
		testing.expect(t, os.write_entire_file(manifest_path, bad) == nil)
		_, err := store.load(root)
		testing.expectf(t, err != "", "bad manifest #%d loaded", i)
	}
}
