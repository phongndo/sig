package audio

MAX_ROUTE_EDGES :: 256
ROUTE_STACK_TILE :: 8

@(private)
Route_Link :: struct {
	destination: int,
	gain:        f32,
	send:        bool,
}

// Compiled acyclic mixer routing table allocated in the Plan arena.
@(private)
Routing :: struct {
	track_count:  int,
	live_row:     int, // One-based, zero if no live input.
	live_enabled: bool,
	order:        [METER_TRACKS]int,
	edge_start:   [METER_TRACKS]int,
	edge_len:     [METER_TRACKS]int,
	to_master:    [METER_TRACKS]bool,
	master_gain:  [METER_TRACKS]f32,
	bus_active:   [METER_TRACKS]bool,
	links:        []Route_Link,
}

@(private)
run_routed_unmetered :: proc "contextless" (
	plan: ^Plan,
	cursor: ^Cursor,
	output: [][2]f32,
	loop: bool,
) {
	buses: [METER_TRACKS][ROUTE_STACK_TILE][2]f32
	touched: [METER_TRACKS]bool
	run_routed_core(plan, cursor, output, loop, &buses, &touched, false, nil, false, false)
}

@(private)
run_routed_metered :: proc "contextless" (
	plan: ^Plan,
	cursor: ^Cursor,
	output: [][2]f32,
	loop: bool,
	levels: ^Levels,
) {
	if levels.mix.active {
		run_routed_core(
			plan,
			cursor,
			output,
			loop,
			&levels.buses,
			&levels.touched,
			true,
			levels,
			true,
			false,
		)
	} else {
		run_routed_core(
			plan,
			cursor,
			output,
			loop,
			&levels.buses,
			&levels.touched,
			true,
			levels,
			false,
			false,
		)
	}
}

@(private)
run_routed_core :: proc "contextless" (
	plan: ^Plan,
	cursor: ^Cursor,
	output: [][2]f32,
	loop: bool,
	buses: ^[METER_TRACKS][$TILE_CAP][2]f32,
	touched: ^[METER_TRACKS]bool,
	$tap: bool,
	levels: ^Levels,
	$live: bool,
	$armed: bool,
	feed := Live_Feed{},
) {
	#assert(!live || tap)
	for &dst in output {
		dst = {}
	}
	if len(output) == 0 {return}
	limit := plan.length if loop else plan.frames
	if !armed && limit == 0 {
		when live {advance_mix(&levels.mix, len(output))}
		return
	}
	if !armed && plan.voices == 0 {
		if loop {
			if cursor.frame >= limit {cursor.frame = 0}
			cursor.frame = (cursor.frame + len(output)) % limit
		} else if cursor.frame < limit {
			cursor.frame = min(cursor.frame + len(output), limit)
		}
		when live {advance_mix(&levels.mix, len(output))}
		return
	}

	rt := plan.routing
	when live {
		preview_track :=
			levels.mix.track if (levels.mix.active && levels.mix.track >= 0 && levels.mix.track < plan.tracks) else -1
	}

	voices := plan.voices
	when armed {
		if !feed.playing {voices = 0}
	}
	at := 0
	for at < len(output) {
		if !armed && cursor.frame >= limit {
			if !loop {break}
			reset_cursor(cursor, plan.voices)
		}
		n := min(len(output) - at, TILE_CAP)
		when !armed {n = min(n, limit - cursor.frame)}
		stop := cursor.frame + n
		when armed {
			stop = min(stop, limit) if feed.playing else cursor.frame
		}

		// 1. Mix pre-fader voices into each source track's tile buffer.
		for lane, i in plan.lanes[:voices] {
			for cursor.next[i] < len(lane) {
				e := &lane[cursor.next[i]]
				if e.start >= stop {break}
				start := max(e.start, cursor.frame)
				from := start - cursor.frame
				to := min(e.end, stop) - cursor.frame
				tr := e.track
				if !touched[tr] {
					touched[tr] = true
					for &s in buses[tr][:n] {s = {}}
				}
				mix(e, start - e.start, buses[tr][from:to], e.gain, false, false, nil)
				if e.end > stop {break}
				cursor.next[i] += 1
			}
		}

		// Add once before the track inserts and fader, in the same
		// buffer as any scheduled notes on this track.
		when armed {
			if len(feed.samples) > 0 {
				tr := rt.live_row - 1
				tile := buses[tr][:n]
				if !touched[tr] {
					touched[tr] = true
					copy(tile, feed.samples[at:at + n])
				} else {
					for &s, j in tile {s += feed.samples[at + j]}
				}
			}
		}

		// 2. Process tracks/buses in sources-first topological order.
		for step in 0 ..< rt.track_count {
			u := rt.order[step]
			rack: ^Rack_State
			if plan.inserts != nil {rack = cursor.inserts.tracks[u]}
			if !touched[u] {
				if rack == nil || !rack.started {continue}
				// Silence must still advance detector release and reverb tails.
				for &s in buses[u][:n] {s = {}}
			}
			touched[u] = false
			if !rt.bus_active[u] {continue}

			buf := buses[u][:n]
			if rack != nil {
				// Stay dormant until the first excitation, including on stems
				// that never feed this return. Align the first FFT partition
				// to the signal independently of host block boundaries.
				start := 0
				if !rack.started {
					for start < n && buf[start] == {} {start += 1}
					if start == n {continue}
					rack.started = true
				}
				rack_process(rack, buf[start:])
			}

			// Apply track/bus fader & pan (or live ramping preview balance).
			when live {
				if u == preview_track {
					if levels.mix.pos < levels.mix.total {
						for &s, j in buf {
							s *= mix_eval(&levels.mix, levels.mix.pos + j + 1)
						}
					} else {
						bal := levels.mix.target
						for &s in buf {s *= bal}
					}
				} else {
					bal := plan.balances[u]
					for &s in buf {s *= bal}
				}
			} else {
				bal := plan.balances[u]
				for &s in buf {s *= bal}
			}

			// Post-fader / post-bus level metering.
			when tap {
				meter_tile(plan, cursor, levels, u, buf)
			}

			// Post-fader fan-out to submixes/sends.
			edge_begin := rt.edge_start[u]
			edge_end := edge_begin + rt.edge_len[u]
			for edge in rt.links[edge_begin:edge_end] {
				dst := edge.destination
				g := edge.gain
				if !touched[dst] {
					touched[dst] = true
					for j in 0 ..< n {buses[dst][j] = buf[j] * g}
				} else {
					for j in 0 ..< n {buses[dst][j] += buf[j] * g}
				}
			}

			// Feed Master when this track/bus has no main submix override.
			if rt.to_master[u] {
				gain := rt.master_gain[u]
				for j in 0 ..< n {output[at + j] += buf[j] * gain}
			}
		}

		when live {
			if preview_track >= 0 {
				advance_mix(&levels.mix, n)
				if !levels.mix.active {preview_track = -1}
			}
		}

		at += n
		cursor.frame = stop
		if loop && cursor.frame == limit {
			reset_cursor(cursor, plan.voices)
		}
	}

	when live {
		if preview_track >= 0 && at < len(output) {
			advance_mix(&levels.mix, len(output) - at)
		}
	}
}

// The mixer can read the plan's immutable audibility mask without rebuilding
// the routing DAG on every UI frame.
routed_bus_active :: proc(plan: ^Plan, track: int) -> bool {
	return(
		plan != nil &&
		plan.routing != nil &&
		track >= 0 &&
		track < plan.tracks &&
		plan.routing.bus_active[track] \
	)
}
