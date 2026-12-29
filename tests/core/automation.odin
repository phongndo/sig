package core_tests

import "../../src/model"
import "../../src/session"
import "../../src/store"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
curve :: proc(count: int) -> []model.Automation_Point {
	points := make([]model.Automation_Point, count)
	for &point, i in points {point = {i * 240, 0.25, "linear"}}
	return points
}

@(test)
automation_replacement_history_and_track_identity :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Song")
	points := []model.Automation_Point{{120, -120, "step"}, {model.MAX_TICK, 12, "linear"}}
	seed := session.Batch {
		origin            = "cli",
		request_id        = "start",
		expected_revision = 0,
		commands          = []session.Command {
			session.Track_Create{"b", "Bus"},
			session.Track_Create{"a", "Source"},
			session.Automation_Set{"b", "pan", curve(1), nil},
			session.Automation_Set{"a", "pan", curve(2), false},
			session.Automation_Set{"a", "gain_db", points, true},
		},
	}
	if !testing.expect_value(t, session.apply(&s, seed), "") {return}
	points[0].value = -9
	lane, ok := model.automation_lane(&s.project, "a", "gain_db")
	testing.expect(t, ok && lane.bypassed && lane.points[0].value == -120)
	testing.expect_value(t, s.project.automation[1].track, "a")
	testing.expect_value(t, s.project.automation[1].parameter, "pan")
	testing.expect_value(t, s.project.automation[2].track, "b")
	_, found := model.automation_lane(&s.project, "b", "gain_db")
	testing.expect(t, !found)
	before := automation_json(s)
	edit := session.Batch {
		expected_revision = 1,
		dry_run           = true,
		origin            = "desktop",
		request_id        = "replace",
		commands          = []session.Command {
			session.Track_Rename{"a", "Lead"},
			session.Automation_Set{"a", "gain_db", points, nil},
			session.Automation_Bypass{"a", "pan", true},
			session.Automation_Remove{"b", "pan"},
		},
	}
	testing.expect_value(t, session.apply(&s, edit), "")
	testing.expect_value(t, automation_json(s), before)
	edit.dry_run = false
	if !testing.expect_value(t, session.apply(&s, edit), "") {return}
	testing.expect_value(t, s.revision, 2)
	testing.expect_value(t, s.project.tracks[1].name, "Lead")
	testing.expect_value(t, len(s.project.automation), 2)
	testing.expect(t, s.project.automation[0].bypassed && s.project.automation[1].bypassed)
	testing.expect_value(t, s.project.automation[0].points[0].value, -9.0)
	testing.expect_value(t, s.undo[1].request_id, "start")
	testing.expect_value(t, s.undo[1].project.automation[0].points[0].value, -120.0)
	after := automation_json(s.project)
	testing.expect(t, session.apply(&s, edit) != "")
	testing.expect_value(t, session.travel(&s, false, 2, "undo"), "")
	testing.expect_value(t, len(s.project.automation), 3)
	testing.expect(t, !s.project.automation[1].bypassed)
	testing.expect_value(t, session.travel(&s, true, 3, "redo"), "")
	testing.expect_value(t, automation_json(s.project), after)

	// A dangling reference invalidates the whole transaction. Removing
	// both lanes in that transaction makes the same deletion legal.
	remove := []session.Command {
		session.Track_Remove{"a"},
		session.Automation_Remove{"a", "pan"},
		session.Automation_Remove{"a", "gain_db"},
	}
	testing.expect(t, session.apply(&s, {commands = remove[:2]}) != "")
	testing.expect_value(t, automation_json(s.project), after)
	testing.expect_value(t, session.apply(&s, {commands = remove}), "")
	testing.expect_value(t, len(s.project.automation), 0)
}

@(test)
automation_strict_points_and_atomic_failures :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Mix")
	s.project.tracks = []model.Track{{id = "t", name = "Track"}}
	prior := automation_json(s)
	good := curve(1)
	bad := []session.Command {
		session.Automation_Bypass{"t", "pan", true},
		session.Automation_Remove{"t", "gain_db"},
		session.Automation_Set{"unknown", "pan", good, nil},
		session.Automation_Set{"t", "output_gain_db", good, nil},
		session.Automation_Set{"t", "pan", nil, nil},
		session.Automation_Set{"t", "pan", curve(model.MAX_LANE_POINTS + 1), nil},
		session.Automation_Set{"t", "pan", {{0, 0, "step"}, {0, 1, "step"}}, nil},
		session.Automation_Set{"t", "pan", {{2, 0, "step"}, {1, 1, "step"}}, nil},
		session.Automation_Set{"t", "pan", {{0, 0, "curve"}}, nil},
		session.Automation_Set{"t", "pan", {{0, -1.01, "linear"}}, nil},
		session.Automation_Set{"t", "pan", {{0, 1.01, "linear"}}, nil},
		session.Automation_Set{"t", "pan", {{-1, 0, "step"}}, nil},
		session.Automation_Set{"t", "gain_db", {{model.MAX_TICK + 1, 0, "linear"}}, nil},
		session.Automation_Set{"t", "gain_db", {{0, 12.01, "step"}}, nil},
		session.Automation_Set{"t", "gain_db", {{0, -120.01, "step"}}, nil},
		session.Automation_Set{"t", "gain_db", {{0, math.nan_f64(), "step"}}, nil},
		session.Automation_Set{"t", "pan", {{0, math.inf_f64(1), "linear"}}, nil},
	}
	for cmd in bad {
		b := session.Batch {
			commands = []session.Command{session.Track_Rename{"t", "Changed"}, cmd},
		}
		testing.expect(t, session.apply(&s, b) != "")
		testing.expect_value(t, automation_json(s), prior)
	}
}

@(test)
automation_routing_envelope :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Returns")
	p := &s.project
	p.tracks = []model.Track {
		{id = "a", name = "A", gain_db = 12},
		{id = "b", name = "B", gain_db = 12},
		{id = "c", name = "C", gain_db = 12},
		{id = "d", name = "D", gain_db = -120, muted = true},
		{id = "e", name = "E"},
	}
	p.routes = []model.Route {
		{"a", "b", 0, false},
		{"b", "c", 0, false},
		{"c", "d", 0, false},
		{"d", "e", 0, false},
	}
	p.automation = []model.Automation_Lane {
		{"d", "gain_db", true, {{0, -120, "step"}, {40, 12, "linear"}}},
	}
	topo, err := model.compile_routing(p.tracks, p.routes, p.automation)
	if !testing.expect_value(t, err, "") {return}
	testing.expect(t, abs(topo.max_path_db - 48) < 1e-10)
	over := session.Automation_Set{"e", "gain_db", {{0, 0.01, "step"}}, true}
	testing.expect(t, session.apply(&s, {commands = []session.Command{over}}) != "")
	testing.expect_value(t, s.revision, 0)
	testing.expect(
		t,
		session.apply(&s, {commands = []session.Command{session.Mixer_Set{"e", 1, 0}}}) != "",
	)
	testing.expect_value(
		t,
		session.apply(
			&s,
			{commands = []session.Command{over, session.Mixer_Output_Gain{"d", -1}}},
		),
		"",
	)
}

@(private = "file")
automation_json :: proc(v: $T) -> string {
	b, e := json.marshal(v)
	assert(e == nil)
	return string(b)
}

@(test)
automation_draft_and_storage_limits :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Limits")
	// A malicious history must be rejected in the token walk before
	// allocating decoded arrays, or in preflight if supplied as structs.
	// Note: with MAX_AUTOMATION_POINTS = 16384 (8 * MAX_LANE_POINTS),
	// build 8 full lanes + 1 point to exceed the project budget cleanly.
	eight_tracks := make([]model.Track, 5)
	for &tr, i in eight_tracks {tr = {
			id   = fmt.aprintf("t%d", i),
			name = "T",
		}}
	s.project.tracks = eight_tracks
	full := curve(model.MAX_LANE_POINTS)
	fill_cmds := make([dynamic]session.Command, 0, 9)
	for i in 0 ..< 4 {
		append(&fill_cmds, session.Automation_Set{eight_tracks[i].id, "gain_db", full, nil})
		append(&fill_cmds, session.Automation_Set{eight_tracks[i].id, "pan", full, nil})
	}
	if !testing.expect_value(t, session.apply(&s, {commands = fill_cmds[:]}), "") {return}
	testing.expect_value(t, len(s.project.automation), 8)
	append(&fill_cmds, session.Automation_Set{eight_tracks[4].id, "pan", curve(1), nil})
	testing.expect(t, session.apply(&s, {commands = fill_cmds[:]}) != "")
	testing.expect(
		t,
		session.apply(
			&s,
			{
				commands = []session.Command {
					session.Automation_Set{eight_tracks[4].id, "pan", curve(1), nil},
				},
			},
		) !=
		"",
	)
	testing.expect_value(t, s.revision, 1)
	testing.expect_value(t, len(s.project.automation), 8)

	over_total := make([]model.Automation_Lane, 9)
	for i in 0 ..< 4 {
		over_total[2 * i] = {eight_tracks[i].id, "gain_db", false, full}
		over_total[2 * i + 1] = {eight_tracks[i].id, "pan", false, full}
	}
	over_total[8] = {eight_tracks[4].id, "pan", false, curve(1)}
	bad := [][]model.Automation_Lane {
		{{eight_tracks[0].id, "pan", true, curve(model.MAX_LANE_POINTS + 1)}},
		over_total,
		make([]model.Automation_Lane, model.MAX_AUTOMATION_LANES + 1),
	}
	for lanes in bad {
		disk := store.compress(&s)
		disk.undo[0].project = s.project
		disk.undo[0].project.automation = lanes
		testing.expect(t, !store.manifest(transmute([]byte)automation_json(disk)))
		_, why := store.expand(&disk)
		testing.expect(t, why != "")
		_, ok := store.encode(disk)
		testing.expect(t, !ok)
	}
}

@(test)
automation_manifest_schema_and_order :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Schema")
	s.project.tracks = []model.Track{{id = "a", name = "A"}}
	if !testing.expect_value(
		t,
		session.apply(
			&s,
			{
				commands = []session.Command {
					session.Automation_Set{"a", "gain_db", curve(1), nil},
					session.Automation_Set{"a", "pan", curve(1), true},
				},
			},
		),
		"",
	) {return}
	data, ok := store.encode(store.compress(&s))
	if !testing.expect(t, ok && store.manifest(data)) {return}
	bad := [][2]string {
		{`"tick":0`, `"tick":0.0`},
		{`"value":0.25`, `"value":"0.25"`},
		{`"shape":"linear"`, `"shape":"step","shape":"linear"`},
		{`"shape":"linear"`, `"mode":"linear"`},
		{`"bypassed":true,`, ``},
		{`,"automation":[]`, ``},
		{`"schema":19`, `"schema":10`},
	}
	for tc in bad {
		changed, replaced := strings.replace(string(data), tc[0], tc[1], 1)
		testing.expectf(
			t,
			replaced && !store.manifest(transmute([]byte)changed),
			"%s -> %s",
			tc[0],
			tc[1],
		)
	}
	a := s.project.automation
	a[0], a[1] = a[1], a[0]
	testing.expect(t, session.validate(&s) != "")
	a[0] = a[1]
	testing.expect(t, session.validate(&s) != "")
}

@(test)
automation_full_history_survives_reopen :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	tmp, err := os.mkdir_temp("", "sig-curves-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/mix.sigproj", tmp)
	if !testing.expect_value(t, store.create(root, "Mix"), "") {return}
	s := session.create("Mix")
	s.project.tracks = []model.Track{{id = "a", name = "A"}}
	full := curve(model.MAX_LANE_POINTS)
	if !testing.expect_value(
		t,
		session.apply(
			&s,
			{
				commands = []session.Command {
					session.Automation_Set{"a", "pan", full, nil},
					session.Automation_Set{"a", "gain_db", full, true},
				},
			},
		),
		"",
	) {return}
	for i in 1 ..= session.MAX_HISTORY + 2 {
		full[0].value = -f64(i)
		set := session.Automation_Set{"a", "gain_db", full, false}
		if !testing.expect_value(
			t,
			session.apply(&s, {commands = []session.Command{set}}),
			"",
		) {return}
	}
	if !testing.expect_value(t, session.travel(&s, false, nil, "undo"), "") {return}
	receipt: store.Validated
	if !testing.expect_value(t, store.save(root, &s, keep = &receipt), "") {return}
	for previous in ([2]^store.Validated{nil, &receipt}) {
		load, why := store.load(root, previous = previous)
		if !testing.expect_value(t, why, "") {return}
		testing.expect_value(t, len(load.undo), session.MAX_HISTORY - 1)
		testing.expect_value(t, len(load.redo), 1)
		testing.expect(t, !load.project.automation[0].bypassed)
		testing.expect_value(
			t,
			load.project.automation[0].points[0].value,
			-f64(session.MAX_HISTORY + 1),
		)
		testing.expect_value(t, load.project.automation[1].points[0].value, 0.25)
		testing.expect_value(t, session.travel(load, true, nil, "redo"), "")
		for i in 0 ..< session.MAX_HISTORY {
			if !testing.expect_value(t, session.travel(load, false, nil, "undo"), "") {return}
			testing.expect_value(
				t,
				load.project.automation[0].points[0].value,
				-f64(session.MAX_HISTORY + 1 - i),
			)
		}
		testing.expect(t, session.travel(load, false, nil, "undo") != "")
	}
}

@(test)
automation_preview_limits :: proc(t: ^testing.T) {
	// Deliberately shuffle tracks and edges. Both branches hit the same
	// return. The muted send and bypassed automation still reserve headroom.
	tracks := []model.Track {
		{id = "return", gain_db = 0},
		{id = "send", gain_db = 12, muted = true},
		{id = "main", gain_db = 12},
		{id = "master", gain_db = 12},
		{id = "source"},
		{id = "direct"},
	}
	routes := []model.Route {
		{"main", "return", 0, false},
		{"source", "send", 0, true},
		{"return", "master", 0, false},
		{"source", "main", 0, false},
		{"send", "return", 0, false},
	}
	lanes := []model.Automation_Lane{{"source", "gain_db", true, {{1, 12, "linear"}}}}
	limits: [model.MAX_ITEMS]f64
	topo, why := model.compile_routing(tracks, routes, lanes, &limits)
	if !testing.expect_value(t, why, "") {return}
	testing.expect(t, abs(limits[0] - (12 - 20 * math.log10(2.0))) < 1e-8)
	for i in 1 ..< len(tracks) {testing.expect_value(t, limits[i], 12.0)}
	without, _ := model.compile_routing(tracks, routes, lanes)
	testing.expect_value(t, without, topo)
	tracks[0].gain_db = limits[0]
	_, why = model.compile_routing(tracks, routes, lanes)
	testing.expect_value(t, why, "")
	tracks[0].gain_db += 0.00001
	_, why = model.compile_routing(tracks, routes, lanes)
	testing.expect(t, why != "")

	// Raising just one branch scales only its contribution to the sum.
	tracks[0].gain_db = 12
	tracks[1].gain_db = 0
	tracks[2].gain_db = 0
	_, why = model.compile_routing(tracks, routes, lanes, &limits)
	if !testing.expect_value(t, why, "") {return}
	branch := 20 * math.log10(math.pow(10.0, 12.0 / 20.0) - 1)
	testing.expect(t, abs(limits[1] - branch) < 1e-8 && limits[2] == limits[1])
	tracks[1].gain_db = limits[1]
	_, why = model.compile_routing(tracks, routes, lanes)
	testing.expect_value(t, why, "")
	tracks[1].gain_db += 0.00001
	_, why = model.compile_routing(tracks, routes, lanes)
	testing.expect(t, why != "")
	_, why = model.compile_routing(tracks, nil, nil, &limits)
	testing.expect_value(t, why, "")
	for maximum in limits[:len(tracks)] {testing.expect_value(t, maximum, 12.0)}
}

@(test)
automation_splice_copy_on_write :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Dense")
	// A curve in an older revision remains live throughout a large drag batch.
	seed := session.Batch {
		origin   = "cli",
		commands = []session.Command {
			session.Track_Create{"a", "A"},
			session.Automation_Set {
				"a",
				"pan",
				[]model.Automation_Point{{model.MAX_TICK, 1, "linear"}},
				true,
			},
		},
	}
	if !testing.expect_value(t, session.apply(&s, seed), "") {return}
	previous := s.project
	// Insert in a fixed permutation so the tail must shift in both directions.
	// This exercises the in-place path repeatedly between buffer growths.
	all := make([]session.Command, 2048)
	entries := make([]model.Automation_Point, len(all))
	for &cmd, i in all {
		tick := (i * 97) % 2048
		entries[i] = {tick, f64(tick) / 2048, "step"}
		cmd = session.Automation_Splice{"a", "pan", tick, tick + 1, entries[i:i + 1]}
	}
	large := session.Batch {
		origin   = "mcp",
		commands = all,
	}
	testing.expect(t, session.apply(&s, large) != "")
	testing.expect(t, s.revision == 1 && len(s.project.automation[0].points) == 1)
	large.commands = all[:2047]
	if !testing.expect_value(t, session.apply(&s, large), "") {return}
	testing.expect(t, s.project.automation[0].bypassed)
	full := s.project.automation[0].points
	testing.expect_value(t, len(full), model.MAX_LANE_POINTS)
	for p, i in full[:2047] {
		expected := i if i < 2048 - 97 else i + 1
		if !testing.expect(t, p.tick == expected && p.value == f64(expected) / 2048) {return}
	}
	testing.expect(
		t,
		full[2047].tick == model.MAX_TICK &&
		previous.automation[0].points[0].tick == model.MAX_TICK,
	)
	patch := session.Batch {
		origin   = "desktop",
		commands = []session.Command {
			session.Automation_Splice{"a", "pan", 10, 20, nil},
			session.Automation_Splice {
				"a",
				"pan",
				19,
				20,
				[]model.Automation_Point{{19, -1, "step"}},
			},
			session.Automation_Splice{"a", "pan", 2, 4, nil},
			session.Automation_Splice{"a", "pan", model.MAX_TICK, model.MAX_TICK + 1, nil},
		},
	}
	if !testing.expect_value(t, session.apply(&s, patch), "") {return}
	clipped := s.project.automation[0].points
	testing.expect(
		t,
		len(clipped) == 2036 &&
		clipped[2].tick == 4 &&
		clipped[8].tick == 19 &&
		clipped[8].value == -1 &&
		clipped[9].tick == 20,
	)
	testing.expect(t, full[2].tick == 2 && full[10].tick == 10)
	testing.expect_value(t, session.travel(&s, false, nil, "undo"), "")
	testing.expect_value(t, len(s.project.automation[0].points), 2048)
	testing.expect_value(t, session.travel(&s, true, nil, "redo"), "")
	testing.expect_value(t, len(s.project.automation[0].points), 2036)
}

@(test)
automation_splice_create_erase_reinsert :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Write")
	set := session.Automation_Splice {
		"a",
		"gain_db",
		0,
		240,
		[]model.Automation_Point{{3, -12, "linear"}},
	}
	batch := session.Batch {
		origin   = "cli",
		commands = []session.Command {
			session.Track_Create{"a", "A"},
			set,
			session.Automation_Splice{"a", "gain_db", 3, 4, nil},
			session.Automation_Set{"a", "gain_db", curve(3), true},
			set,
			session.Automation_Splice{"a", "gain_db", 240, 241, nil},
		},
	}
	if !testing.expect_value(t, session.apply(&s, batch), "") {return}
	set.points[0].value = 10
	lane := s.project.automation[0]
	testing.expect(
		t,
		lane.bypassed &&
		len(lane.points) == 2 &&
		lane.points[0].value == -12 &&
		lane.points[1].tick == 480,
	)
	for invalid in ([]session.Automation_Splice{{"a", "gain_db", 0, 3, set.points}, {"a", "gain_db", 4, 8, set.points}, {"a", "gain_db", -1, 4, set.points}, {"a", "gain_db", 0, model.MAX_TICK + 2, set.points}, {"a", "gain_db", 4, 8, nil}, {"a", "gain_db", 8, 8, nil}, {"b", "gain_db", 0, 4, set.points}, {"a", "pan", 0, 4, nil}}) {
		testing.expect(
			t,
			session.apply(
				&s,
				session.Batch{origin = "cli", commands = []session.Command{set, invalid}},
			) !=
			"",
		)
		testing.expect(t, s.revision == 1 && s.project.automation[0].points[0].value == -12)
	}
	testing.expect_value(
		t,
		session.apply(
			&s,
			session.Batch {
				origin = "cli",
				commands = []session.Command {
					session.Automation_Splice{"a", "gain_db", 0, 481, nil},
				},
			},
		),
		"",
	)
	testing.expect_value(t, len(s.project.automation), 0)
}
