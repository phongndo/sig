package main

import "../../src/ipc"
import "core:os"
import "core:testing"

@(test)
remote_meter_position :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-meter-remote-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	e.device = false

	plain := transport_request(e, {op = .Status})
	testing.expect(t, plain.ok && plain.state.grid == nil && plain.state.bar == nil)
	if !testing.expect(
		t,
		edit(
			e,
			`{"op":"meter.set","tick":1,"numerator":7,"denominator":8},` +
			`{"op":"meter.set","tick":961,"numerator":4,"denominator":4},` +
			`{"op":"tempo.set","tick":480,"tempo_milli":60000}`,
		),
	) {return}
	revision := e.current.revision
	check :: proc(
		t: ^testing.T,
		st: ipc.Transport_State,
		tick: int,
		grid: ipc.Transport_Grid,
		bar: ipc.Transport_Bar,
	) {
		testing.expect_value(t, st.tick, tick)
		testing.expect_value(t, st.grid.? or_else ipc.Transport_Grid{}, grid)
		testing.expect_value(t, st.bar.? or_else ipc.Transport_Bar{}, bar)
	}
	// Even the initial 4/4 needs an explicit grid and a one-tick bar.
	check(t, transport_request(e, {op = .Status}).state, 0, ipc.LEGACY_GRID, {1, 0, 1})
	seek := transport_request(e, {op = .Seek, tick = 960})
	if !testing.expect(t, seek.ok && seek.state.frame == 36000) {return}
	check(t, seek.state, 960, {480, 3360}, {2, 1, 961})
	// A stale request must report the editor's position, never the requested one.
	stale := transport_request(e, {op = .Seek, tick = 961, expected_revision = revision - 1})
	testing.expect(t, !stale.ok && stale.has_state)
	check(t, stale.state, 960, {480, 3360}, {2, 1, 961})

	loop := transport_request(e, {op = .Loop, start_tick = 961, end_tick = 1920})
	if !testing.expect(t, loop.ok && loop.state.frame == 36050) {return}
	check(t, loop.state, 961, ipc.LEGACY_GRID, {3, 961, 4801})
	out: [64][2]f32
	process(&e.rt, out[:])
	check(t, transport_request(e, {op = .Click}).state, 961, ipc.LEGACY_GRID, {3, 961, 4801})
	testing.expect_value(t, e.current.revision, revision)
}
