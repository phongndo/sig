package routing_tests

import "../../src/model"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:testing"

@(private = "file")
track :: proc(id: string, gain_db := 0.0, muted := false, solo := false) -> model.Track {
	return {id = id, name = id, gain_db = gain_db, muted = muted, solo = solo}
}

@(private = "file")
has_active_edge :: proc(topo: ^model.Topology, src, dst: int, send: bool) -> bool {
	start := topo.edge_start[src]
	for e in topo.edges[start:start + topo.edge_len[src]] {
		if e.source == src && e.destination == dst && e.send == send {return true}
	}
	return false
}

@(test)
default_main_fan_in_and_deterministic_order :: proc(t: ^testing.T) {
	// 0: bus (placed first in tracks[] to verify sources-first overrides track index)
	// 1: kick, 2: snare, 3: pad (direct to master)
	tracks := []model.Track{track("bus"), track("kick"), track("snare"), track("pad")}
	routes_a := []model.Route {
		{source = "snare", destination = "bus", gain_db = 0, send = false},
		{source = "kick", destination = "bus", gain_db = 0, send = false},
	}
	routes_b := []model.Route {
		{source = "kick", destination = "bus", gain_db = 0, send = false},
		{source = "snare", destination = "bus", gain_db = 0, send = false},
	}

	topo_a, err_a := model.compile_routing(tracks, routes_a)
	topo_b, err_b := model.compile_routing(tracks, routes_b)
	testing.expect_value(t, err_a, "")
	testing.expect_value(t, err_b, "")
	testing.expect_value(t, topo_a, topo_b)

	// Sources kick(1), snare(2), pad(3) have indegree 0 -> stable project order 1, 2, 0 (bus), 3 (pad):
	// Wait: after 1 & 2, bus(0) becomes indegree 0 and has smaller index than pad(3), so order is [1, 2, 0, 3].
	testing.expect(t, slice.equal(topo_a.order[:4], []int{1, 2, 0, 3}))
	testing.expect_value(t, topo_a.edge_count, 2)
	testing.expect(t, has_active_edge(&topo_a, 1, 0, false))
	testing.expect(t, has_active_edge(&topo_a, 2, 0, false))
	testing.expect(
		t,
		topo_a.to_master[0] && !topo_a.to_master[1] && !topo_a.to_master[2] && topo_a.to_master[3],
	)
	for i in 0 ..< 4 {
		testing.expect(t, topo_a.audible[i] && topo_a.bus_active[i])
	}
}

@(test)
diamond_and_send_graph_determinism :: proc(t: ^testing.T) {
	// 0: src -> 1: bus_a (main), 0: src -> 2: bus_b (send -6dB), 1 & 2 -> 3: mix (main) -> master.
	tracks := []model.Track{track("src"), track("bus_a"), track("bus_b"), track("mix")}
	routes := []model.Route {
		{source = "bus_b", destination = "mix", gain_db = 0, send = false},
		{source = "src", destination = "bus_b", gain_db = -6, send = true},
		{source = "bus_a", destination = "mix", gain_db = 0, send = false},
		{source = "src", destination = "bus_a", gain_db = 0, send = false},
	}
	topo, err := model.compile_routing(tracks, routes)
	testing.expect_value(t, err, "")
	testing.expect(t, slice.equal(topo.order[:4], []int{0, 1, 2, 3}))
	testing.expect_value(t, topo.edge_count, 4)
	// Outgoing edges from src(0) ordered deterministically by destination index: bus_a(1) then bus_b(2).
	testing.expect_value(t, topo.edge_len[0], 2)
	testing.expect_value(t, topo.edges[topo.edge_start[0]].destination, 1)
	testing.expect_value(t, topo.edges[topo.edge_start[0] + 1].destination, 2)
	testing.expect(
		t,
		topo.to_master[3] && !topo.to_master[0] && !topo.to_master[1] && !topo.to_master[2],
	)
	// Coherent gain from src: 1.0 + 10^(-6/20) ≈ 1.5012 (~3.53 dB).
	testing.expect(t, topo.max_path_db > 3.5 && topo.max_path_db < 3.6)
}

@(test)
solo_bus_inputs_downstream_and_no_parallel_send_leaks :: proc(t: ^testing.T) {
	// Case A: soloed reverb return (R) fed by send from dry track (A -> M, A --send--> R -> M, A --send--> D -> M).
	// A's dry main and parallel send to Delay (D) must NOT leak around soloed R.
	{
		tracks := []model.Track{track("a"), track("reverb", solo = true), track("delay")}
		routes := []model.Route {
			{source = "a", destination = "reverb", gain_db = -3, send = true},
			{source = "a", destination = "delay", gain_db = -3, send = true},
		}
		topo, err := model.compile_routing(tracks, routes)
		testing.expect_value(t, err, "")
		testing.expect(t, topo.audible[0] && topo.audible[1] && !topo.audible[2])
		testing.expect(t, topo.bus_active[0] && topo.bus_active[1] && !topo.bus_active[2])
		testing.expect(t, !topo.to_master[0] && topo.to_master[1] && !topo.to_master[2])
		testing.expect_value(t, topo.edge_count, 1)
		testing.expect(t, has_active_edge(&topo, 0, 1, true))
		testing.expect(t, !has_active_edge(&topo, 0, 2, true))
	}

	// Case B: diamond bypass leak check.
	// A --main--> B(solo) -> M, B --send--> R -> M, A --send--> R -> M.
	// B's downstream send B->R is active, A->B is active, but A->R bypasses soloed B and must be blocked.
	{
		tracks := []model.Track{track("a"), track("b", solo = true), track("r")}
		routes := []model.Route {
			{source = "a", destination = "b", gain_db = 0, send = false},
			{source = "b", destination = "r", gain_db = -6, send = true},
			{source = "a", destination = "r", gain_db = -6, send = true},
		}
		topo, err := model.compile_routing(tracks, routes)
		testing.expect_value(t, err, "")
		testing.expect(t, topo.audible[0] && topo.audible[1] && !topo.audible[2])
		testing.expect(t, topo.bus_active[0] && topo.bus_active[1] && topo.bus_active[2])
		testing.expect(t, !topo.to_master[0] && topo.to_master[1] && topo.to_master[2])
		testing.expect(t, has_active_edge(&topo, 0, 1, false))
		testing.expect(t, has_active_edge(&topo, 1, 2, true))
		testing.expect(t, !has_active_edge(&topo, 0, 2, true))
	}

	// Case C: solo leaf track A feeding shared bus B -> M alongside unrelated X -> B -> M.
	// Only A's clips play; B passes A to master (bus_active[B] && to_master[B]), B's own clips & X are silent.
	{
		tracks := []model.Track{track("a", solo = true), track("x"), track("b")}
		routes := []model.Route {
			{source = "a", destination = "b", gain_db = 0, send = false},
			{source = "x", destination = "b", gain_db = 0, send = false},
		}
		topo, err := model.compile_routing(tracks, routes)
		testing.expect_value(t, err, "")
		testing.expect(t, topo.audible[0] && !topo.audible[1] && !topo.audible[2])
		testing.expect(t, topo.bus_active[0] && !topo.bus_active[1] && topo.bus_active[2])
		testing.expect(t, !topo.to_master[0] && !topo.to_master[1] && topo.to_master[2])
		testing.expect_value(t, topo.edge_count, 1)
		testing.expect(t, has_active_edge(&topo, 0, 2, false))
	}
}

@(test)
muted_bus_silences_upstream_unless_send_rescue :: proc(t: ^testing.T) {
	// A --main--> B(muted) -> M, no send -> both A and B silent.
	{
		tracks := []model.Track{track("a"), track("b", muted = true)}
		routes := []model.Route{{source = "a", destination = "b", gain_db = 0, send = false}}
		topo, err := model.compile_routing(tracks, routes)
		testing.expect_value(t, err, "")
		testing.expect(t, !topo.audible[0] && !topo.audible[1])
		testing.expect(t, !topo.bus_active[0] && !topo.bus_active[1])
		testing.expect_value(t, topo.edge_count, 0)
	}

	// A --main--> B(muted) -> M, PLUS A --send--> R -> M -> A survives via R, A->B dropped.
	{
		tracks := []model.Track{track("a"), track("b", muted = true), track("r")}
		routes := []model.Route {
			{source = "a", destination = "b", gain_db = 0, send = false},
			{source = "a", destination = "r", gain_db = -6, send = true},
		}
		topo, err := model.compile_routing(tracks, routes)
		testing.expect_value(t, err, "")
		testing.expect(t, topo.audible[0] && !topo.audible[1] && topo.audible[2])
		testing.expect(t, !topo.to_master[0] && !topo.to_master[1] && topo.to_master[2])
		testing.expect_value(t, topo.edge_count, 1)
		testing.expect(t, has_active_edge(&topo, 0, 2, true))
	}

	// Mute wins over solo: B(solo+muted) silences everything.
	{
		tracks := []model.Track{track("a"), track("b", muted = true, solo = true), track("c")}
		routes := []model.Route{{source = "a", destination = "b", gain_db = 0, send = false}}
		topo, err := model.compile_routing(tracks, routes)
		testing.expect_value(t, err, "")
		for i in 0 ..< 3 {
			testing.expect(t, !topo.audible[i] && !topo.bus_active[i] && !topo.to_master[i])
		}
		testing.expect_value(t, topo.edge_count, 0)
	}
}

@(test)
validation_cycles_duplicates_ranges_and_gain_bound :: proc(t: ^testing.T) {
	tracks := []model.Track{track("a", muted = true), track("b", muted = true), track("c")}

	// Cycle detected even when all tracks in the cycle are muted.
	_, cyc_err := model.compile_routing(
		tracks,
		[]model.Route {
			{source = "a", destination = "b", gain_db = 0, send = false},
			{source = "b", destination = "a", gain_db = -6, send = true},
		},
	)
	testing.expect(t, cyc_err != "")

	// Self-loop rejected.
	_, self_err := model.compile_routing(
		tracks,
		[]model.Route{{source = "a", destination = "a", gain_db = 0, send = false}},
	)
	testing.expect(t, self_err != "")

	// Missing endpoints rejected.
	_, miss_s := model.compile_routing(
		tracks,
		[]model.Route{{source = "missing", destination = "a", gain_db = 0, send = false}},
	)
	_, miss_d := model.compile_routing(
		tracks,
		[]model.Route{{source = "a", destination = "missing", gain_db = 0, send = false}},
	)
	testing.expect(t, miss_s != "" && miss_d != "")

	// Duplicate direct + send between same pair rejected.
	_, dup_err := model.compile_routing(
		tracks,
		[]model.Route {
			{source = "a", destination = "b", gain_db = 0, send = false},
			{source = "a", destination = "b", gain_db = -6, send = true},
		},
	)
	testing.expect(t, dup_err != "")

	// Multiple explicit main outputs from one track rejected.
	_, multi_main := model.compile_routing(
		tracks,
		[]model.Route {
			{source = "a", destination = "b", gain_db = 0, send = false},
			{source = "a", destination = "c", gain_db = 0, send = false},
		},
	)
	testing.expect(t, multi_main != "")

	// Main route must be 0 dB; send must be in [-120, 0] dB; NaN and Inf rejected.
	for bad_r in ([]model.Route{{source = "a", destination = "b", gain_db = -1, send = false}, {source = "a", destination = "b", gain_db = math.nan_f64(), send = false}, {source = "a", destination = "b", gain_db = 0.5, send = true}, {source = "a", destination = "b", gain_db = -120.5, send = true}, {source = "a", destination = "b", gain_db = math.nan_f64(), send = true}, {source = "a", destination = "b", gain_db = math.inf_f64(1), send = true}}) {
		_, err := model.compile_routing(tracks, []model.Route{bad_r})
		testing.expect(t, err != "")
	}

	// Exponential DAG gain blowup (Fibonacci 20-track DAG at 0 dB -> F_20 = 6765x > 48 dB) rejected.
	fib_tracks: [20]model.Track
	fib_routes: [37]model.Route
	for i in 0 ..< 20 {fib_tracks[i] = track(fmt.tprintf("t%d", i))}
	r := 0
	for i in 0 ..< 19 {
		fib_routes[r] = {fib_tracks[i].id, fib_tracks[i + 1].id, 0, false}
		r += 1
		if i + 2 < 20 {
			fib_routes[r] = {fib_tracks[i].id, fib_tracks[i + 2].id, 0, true}
			r += 1
		}
	}
	_, blowup_err := model.compile_routing(fib_tracks[:], fib_routes[:r])
	testing.expect(t, blowup_err != "")

	// 128-track flat fan-in into one bus at 0 dB stays well within 48 dB (0 dB single-track gain).
	fan_tracks: [128]model.Track
	fan_routes: [127]model.Route
	for i in 0 ..< 128 {fan_tracks[i] = track(fmt.tprintf("f%d", i))}
	for i in 0 ..< 127 {fan_routes[i] = {fan_tracks[i].id, fan_tracks[127].id, 0, false}}
	fan_topo, fan_err := model.compile_routing(fan_tracks[:], fan_routes[:])
	testing.expect_value(t, fan_err, "")
	testing.expect_value(t, fan_topo.edge_count, 127)
	testing.expect(t, abs(fan_topo.max_path_db) < 1e-9)
}

@(test)
independent_main_and_parallel_levels :: proc(t: ^testing.T) {
	tracks := []model.Track{track("a"), track("bus"), track("aux")}
	tracks[0].output_gain_db = -9
	tracks[1].output_gain_db = -12
	tracks[2].output_gain_db = -18
	routes := []model.Route{{"a", "bus", 0, false}, {"a", "aux", -3, true}}
	topo, why := model.compile_routing(tracks, routes)
	testing.expect_value(t, why, "")
	testing.expect_value(t, topo.edges[0].gain_db, -9)
	testing.expect_value(t, topo.edges[1].gain_db, -3)
	// Both parallel paths end at -21 dB, or -14.9794 dB combined.
	// The submix is still the loudest individual path at -12 dB.
	testing.expect(t, abs(topo.max_path_db + 12) < 1e-10)
	tracks[0].gain_db = 6
	topo, why = model.compile_routing(tracks, routes)
	testing.expect_value(t, why, "")
	testing.expect(t, abs(topo.max_path_db - (-15 + 20 * math.log10(f64(2)))) < 1e-10)
	for bad in ([]f64{-121.0, 0.01, math.inf_f64(1), math.nan_f64()}) {
		tracks[0].output_gain_db = bad
		_, err := model.compile_routing(tracks, nil)
		testing.expect(t, err != "")
	}
}
