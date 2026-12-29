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

// Count bars independently by walking one downbeat at a time.
@(test)
indexed_meter_grid :: proc(t: ^testing.T) {
	for base in ([4]model.Meter{{4, 4}, {7, 8}, {1, 16}, {8, 2}}) {
		m := model.Meter_Map {
			base,
			{{1, 3, 4, 0}, {4, 7, 8, 0}, {6724, 5, 4, 0}, {10_101, 1, 16, 0}, {10102, 1, 8, 0}},
		}
		if !testing.expect(t, model.index_meters(m) && model.valid_meters(m)) {return}
		number, first, next := 1, 0, 0
		meter := base
		for first < 50000 {
			unit := 3840 / meter.denominator
			end := first + unit * meter.numerator
			if next < len(m.points) {end = min(end, m.points[next].tick)}
			b := model.Bar{number, first, end, unit, meter}
			if !testing.expect_value(t, model.bar_number(m, number), b) {return}
			for tick in first ..< end {
				beat := 1 + (tick - first) / unit
				local := (tick - first) % unit
				if !testing.expect(
					t,
					model.bar_at(m, tick) == b &&
					model.meter_at(m, tick) == meter &&
					model.grid_tick(m, number, beat, local) == tick,
				) {return}
			}
			testing.expect_value(
				t,
				model.grid_tick(m, number, 1 + (end - first) / unit, (end - first) % unit),
				-1,
			)
			if next < len(m.points) && end == m.points[next].tick {
				testing.expect_value(t, m.points[next].bar, number + 1)
				meter = {m.points[next].numerator, m.points[next].denominator}
				next += 1
			}
			number += 1
			first = end
		}
	}
}

@(test)
meter_bar_horizon :: proc(t: ^testing.T) {
	m := model.Meter_Map{{4, 4}, make([]model.Meter_Point, model.MAX_METER_POINTS)}
	defer delete(m.points)
	for &pt, i in m.points {pt = {i * 240003 + 1, 3 + i % 8, 8, 0}}
	m.points[len(m.points) - 1] = {model.MAX_TICK - 1, 2, 4, 0}
	if !testing.expect(t, model.index_meters(m)) {return}
	for pt in m.points {
		for tick in pt.tick - 1 ..= pt.tick + 1 {
			b := model.bar_at(m, tick)
			if !testing.expect(
				t,
				b.start <= tick &&
				b.end > tick &&
				b.number > 0 &&
				model.bar_number(m, b.number) == b &&
				model.grid_tick(
					m,
					b.number,
					1 + (tick - b.start) / b.beat_ticks,
					(tick - b.start) % b.beat_ticks,
				) ==
					tick,
			) {return}
		}
	}
	last := model.bar_at(m, model.MAX_TICK)
	testing.expect_value(t, model.grid_tick(m, last.number, 1, 2), -1)
	for n in ([4]int{-1, 0, last.number + 1, max(int)}) {
		testing.expect_value(t, model.bar_number(m, n).number, 0)
		testing.expect_value(t, model.grid_tick(m, n, 1, 0), -1)
	}
	testing.expect_value(t, model.bar_at(m, -1).number, 0)
	testing.expect_value(t, model.bar_at(m, model.MAX_TICK + 1).number, 0)
	m.points[30].bar += 1
	testing.expect(t, !model.valid_meters(m) && model.index_meters(m) && model.valid_meters(m))
}

@(test)
meter_change_transactions :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Pickups")
	edits := []session.Command {
		session.Meter_Set{7200, 5, 4},
		session.Meter_Set{3840, 3, 4},
		session.Meter_Set{3840, 7, 8},
		session.Meter_Set{600, 8, 8},
		session.Meter_Remove{600},
	}
	if !testing.expect_value(t, session.apply(&s, {commands = edits}), "") {return}
	original := model.meter_map(&s.project)
	testing.expect_value(t, model.grid_tick(original, 3, 5, 0), 11040)
	testing.expect_value(t, model.grid_tick(original, 2, 7, 479), 7199)
	testing.expect_value(t, model.grid_tick(original, 2, 8, 0), -1)
	for bad in ([]session.Command{session.Meter_Set{0, 3, 4}, session.Meter_Set{-1, 3, 4}, session.Meter_Set{model.MAX_TICK, 3, 4}, session.Meter_Set{1, 0, 0}, session.Meter_Set{1, 3, 5}, session.Meter_Set{1, 9, 2}, session.Meter_Remove{0}, session.Meter_Remove{7300}, session.Meter_Import{{3, 4}, {{2, 4, 4, 0}, {1, 4, 4, 0}}}}) {
		why := session.apply(
			&s,
			{commands = {session.Meter{1, 16}, session.Meter_Remove{7200}, bad}},
		)
		testing.expect(t, why != "" && s.revision == 1 && model.valid_meters(original))
		testing.expect_value(t, model.grid_tick(original, 3, 5, 0), 11040)
	}
	update := []session.Command{session.Meter{3, 4}}
	testing.expect_value(t, session.apply(&s, {commands = update, dry_run = true}), "")
	testing.expect_value(t, model.grid_tick(model.meter_map(&s.project), 3, 5, 0), 11040)
	testing.expect_value(t, session.apply(&s, {commands = update}), "")
	testing.expect_value(t, s.project.meter_points[0].bar, 3)
	testing.expect_value(t, s.project.meter_points[1].bar, 4)
	testing.expect_value(t, original.points[0].bar, 2)
	testing.expect_value(t, session.travel(&s, false, nil, "editor"), "")
	testing.expect_value(t, model.grid_tick(model.meter_map(&s.project), 3, 5, 0), 11040)
	testing.expect_value(t, session.travel(&s, true, nil, "editor"), "")
	testing.expect_value(t, model.grid_tick(model.meter_map(&s.project), 4, 5, 0), 11040)
	points := []model.Meter_Point{{2880, 5, 4, -1}}
	testing.expect_value(
		t,
		session.apply(&s, {commands = {session.Meter_Import{{3, 4}, points}}}),
		"",
	)
	points[0].tick = 1
	testing.expect(
		t,
		s.project.meter_points[0] == model.Meter_Point{2880, 5, 4, 2} && points[0].bar == -1,
	)
}

@(test)
meter_map_history_on_disk :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	root, err := os.mkdir_temp("", "sig-bars-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	path := fmt.aprintf("%s/project.json", root)
	s := session.create("Round trip")
	testing.expect_value(t, session.apply(&s, {commands = {session.Meter_Set{960, 7, 8}}}), "")
	testing.expect_value(t, session.travel(&s, false, nil, "piano"), "")
	data, ok := store.encode(store.compress(&s))
	if !testing.expect(t, ok && store.manifest(data)) {return}
	testing.expect(t, !strings.contains(string(data), `"bar":`))
	for pair in ([][2]string{{`"schema":19`, `"schema":17`}, {`"tick":960`, `"tick":0`}, {`"tick":960`, `"tick":960,"bar":2`}, {`"tick":960`, `"tick":960.0`}, {`"tick":960`, `"tick":960,"tick":1`}, {`"denominator":8`, `"denominator":3`}, {`"denominator":8`, `"denominator":8},{"tick":960,"numerator":4,"denominator":4`}}) {
		bad, _ := strings.replace(string(data), pair[0], pair[1], 1)
		if !testing.expect(
			t,
			bad != string(data) && os.write_entire_file(path, transmute([]byte)bad) == nil,
		) {return}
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
	a := fresh.redo[0].project.meter_points
	b := other.redo[0].project.meter_points
	testing.expect(t, len(a) == 1 && slice.equal(a, b) && raw_data(a) != raw_data(b))
	testing.expect_value(t, session.travel(other, true, nil, "check"), "")
	testing.expect_value(t, model.grid_tick(model.meter_map(&other.project), 2, 7, 479), 4319)
}
