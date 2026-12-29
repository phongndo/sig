package core_tests

import "../../src/model"
import "../../src/session"
import "../../src/store"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

@(test)
clock_batch_owns_changes :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Pivot")
	c := []session.Command {
		session.Tempo_Set{1920, 130_000},
		session.Tempo_Set{960, 60_000},
		session.Tempo_Set{1920, 180_000},
		session.Tempo_Set{480, 160_000},
		session.Tempo_Remove{480},
	}
	if !testing.expect_value(t, session.apply(&s, {commands = c}), "") {return}
	prior := model.clock(&s.project)
	if !testing.expect(t, len(prior.points) == 2) {return}
	testing.expect_value(t, model.frame(2880, prior, 48000), 88000)
	testing.expect_value(t, len(s.undo), 1)

	invalid := []session.Command {
		session.Tempo_Set{0, 120_000},
		session.Tempo_Set{model.MAX_TICK, 100_000},
		session.Tempo_Set{3, 400_001},
		session.Tempo_Remove{0},
		session.Tempo_Remove{2000},
		session.Tempo_Import {
			120_000,
			{{tick = 2, tempo_milli = 120_000}, {tick = 1, tempo_milli = 150_000}},
		},
	}
	for cmd in invalid {
		why := session.apply(
			&s,
			{commands = {session.Tempo{80000}, session.Tempo_Remove{960}, cmd}},
		)
		testing.expect(t, why != "")
		testing.expect_value(t, s.revision, 1)
		testing.expect_value(t, model.frame(2880, model.clock(&s.project), 48000), 88000)
		testing.expect(t, model.valid_clock(prior))
	}
	changes := []session.Command{session.Tempo{60_000}, session.Tempo_Set{1920, 120_000}}
	testing.expect_value(t, session.apply(&s, {commands = changes, dry_run = true}), "")
	testing.expect_value(t, model.frame(2880, model.clock(&s.project), 48000), 88000)
	testing.expect_value(t, session.apply(&s, {commands = changes}), "")
	testing.expect_value(t, model.frame(2880, model.clock(&s.project), 48000), 120000)
	testing.expect_value(t, model.frame(2880, prior, 48000), 88000)
	testing.expect_value(t, session.travel(&s, false, nil, "editor"), "")
	testing.expect_value(t, model.frame(2880, model.clock(&s.project), 48000), 88000)
	testing.expect_value(t, session.travel(&s, true, nil, "editor"), "")
	testing.expect_value(t, model.frame(2880, model.clock(&s.project), 48000), 120000)
	// A decoder may drop or reuse its input immediately after adoption.
	points := []model.Tempo_Point{{tick = 960, tempo_milli = 100000, elapsed = -1}}
	testing.expect_value(
		t,
		session.apply(&s, {commands = {session.Tempo_Import{120000, points}}}),
		"",
	)
	points[0].tempo_milli = 1
	testing.expect_value(t, points[0].elapsed, i128(-1))
	testing.expect_value(t, model.frame(1920, model.clock(&s.project), 48000), 52800)
}

@(test)
tempo_manifest_history_and_detach :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	root, err := os.mkdir_temp("", "sig-tempo-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	path := fmt.aprintf("%s/project.json", root)
	s := session.create("Adagio")
	testing.expect_value(t, session.apply(&s, {commands = {session.Tempo_Set{960, 60_000}}}), "")
	testing.expect_value(t, session.travel(&s, false, nil, "piano"), "")
	data, ok := store.encode(store.compress(&s))
	if !testing.expect(t, ok && store.manifest(data)) {return}
	testing.expect(t, !strings.contains(string(data), "elapsed"))
	for pair in ([][2]string{{`"schema":18`, `"schema":16`}, {`"tick":960`, `"tick":0`}, {`"tick":960`, `"tick":960,"elapsed":1`}, {`"tick":960`, `"tick":960.0`}, {`"tick":960`, `"tick":960,"tick":1`}, {`"tempo_milli":60000`, `"tempo_milli":60000},{"tick":960,"tempo_milli":20000`}, {`"tempo_milli":60000`, `"tempo_milli":400001`}}) {
		bad, _ := strings.replace(string(data), pair[0], pair[1], 1)
		if !testing.expect(t, bad != string(data)) {return}
		if !testing.expect(t, os.write_entire_file(path, transmute([]byte)bad) == nil) {return}
		_, why := store.load(root)
		testing.expectf(t, why != "", "accepted malformed redo %v", pair)
	}
	if !testing.expect(t, os.write_entire_file(path, data) == nil) {return}
	cache: store.Validated
	fresh, why := store.load(root, keep = &cache)
	if !testing.expect_value(t, why, "") {return}
	matched: bool
	other, problem := store.load(root, previous = &cache, matches_previous = &matched)
	if !testing.expect(t, problem == "" && matched && len(other.redo) == 1) {return}
	a := fresh.redo[0].project.tempo_points
	b := other.redo[0].project.tempo_points
	testing.expect(t, len(a) == 1 && slice.equal(a, b) && raw_data(a) != raw_data(b))
	testing.expect_value(t, session.travel(other, true, nil, "check"), "")
	testing.expect_value(t, model.frame(1920, model.clock(&other.project), 48000), 72000)
}
