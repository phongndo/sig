package audio

MAX_ROUTE_EDGES :: 1024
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
	max_db:       [METER_TRACKS]f64,
	max_gain:     [METER_TRACKS]f32,
	automation:   []Fader_Curves,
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
	run_routed_core(plan, cursor, output, loop, &buses, &touched, .Dry, nil)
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
			.Preview,
			levels,
		)
	} else {
		run_routed_core(
			plan,
			cursor,
			output,
			loop,
			&levels.buses,
			&levels.touched,
			.Metered,
			levels,
		)
	}
}

// Compile separate loops for the common dry path, meters and fader previews.
// Live and aligned graphs keep processing queued audio beyond song EOF.
@(private)
Route_Mode :: enum {
	Dry,
	Metered,
	Preview,
	Live,
	Aligned,
}

@(private)
run_routed_core :: proc "contextless" (
	plan: ^Plan,
	cursor: ^Cursor,
	output: [][2]f32,
	loop: bool,
	buses: ^[METER_TRACKS][$TILE_CAP][2]f32,
	touched: ^[METER_TRACKS]bool,
	$mode: Route_Mode,
	levels: ^Levels,
	feed := Live_Feed{},
) {
	tap :: mode != .Dry
	aligned :: mode == .Aligned
	continuous :: aligned || mode == .Live
	live :: continuous || mode == .Preview
	#assert(!aligned || TILE_CAP == TILE)
	for &dst in output {
		dst = {}
	}
	if len(output) == 0 {return}
	limit := plan.length if loop else plan.frames
	if !continuous && limit == 0 {
		when live {advance_mix(&levels.mix, len(output))}
		return
	}
	if !continuous && plan.voices == 0 {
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
	when aligned {
		d := cursor.inserts.delay
		timing := plan.inserts.alignment
		scratch: [TILE][2]f32
	}
	when live {
		preview_track :=
			levels.mix.track if (levels.mix.active && levels.mix.track >= 0 && levels.mix.track < plan.tracks) else -1
	}

	voices := plan.voices
	when continuous {
		if !feed.playing {voices = 0}
	}
	at := 0
	for at < len(output) {
		if !continuous && cursor.frame >= limit {
			if !loop {break}
			reset_cursor(cursor, plan.voices)
		}
		n := min(len(output) - at, TILE_CAP)
		first_frame := cursor.frame
		when !continuous {n = min(n, limit - cursor.frame)}
		stop := cursor.frame + n
		when continuous {
			stop = min(stop, limit) if feed.playing else cursor.frame
		}

		// 1. Mix pre-fader voices into each source track's tile buffer.
		// For very short loops, fill a whole tile across several laps.
		// Only zero-latency stages need a split at their own loop seams.
		offset := 0
		for {
			when aligned {
				if d.span > 0 {stop = min(cursor.inserts.window.end, cursor.frame + n - offset)}
			}
			for lane, i in plan.lanes[:voices] {
				for cursor.next[i] < len(lane) {
					e := &lane[cursor.next[i]]
					if e.start >= stop {break}
					start := max(e.start, cursor.frame)
					from := offset + start - cursor.frame
					to := offset + min(e.end, stop) - cursor.frame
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
			when aligned {
				if d.span == 0 {break}
				offset += stop - cursor.frame
				if offset == n {break}
				cursor.frame = cursor.inserts.window.start
				cursor.next = cursor.inserts.wrap_next
			} else {break}
		}

		// Add once before the track inserts and fader, in the same
		// buffer as any scheduled notes on this track.
		when continuous {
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

		// Local voices must meet the latest incoming route *before* summing.
		when aligned {
			for line, u in d.local[:plan.tracks] {
				if len(line) == 0 {continue}
				buf := buses[u][:n]
				if !touched[u] {for &s in buf {s = {}}}
				queued := delay_read(line, buf, d.clock, len(line), &scratch)
				delay_write(line, buf, d.clock)
				copy(buf, queued)
				touched[u] = true
			}
		}

		// 2. Process tracks/buses in sources-first topological order.
		for step in 0 ..< rt.track_count {
			u := rt.order[step]
			rack: ^Rack_State
			if plan.inserts != nil {rack = cursor.inserts.tracks[u]}
			if !touched[u] {
				when aligned {
					if !timing.active[u] {continue}
				} else {
					if rack == nil || !rack.started {continue}
				}
				// Silence must still advance detector release and reverb tails.
				for &s in buses[u][:n] {s = {}}
			}
			touched[u] = false
			if !rt.bus_active[u] {continue}

			buf := buses[u][:n]
			if rack != nil {
				when aligned {
					aligned_rack(rack, d, timing.input[u], buf)
				} else {
					run_excited(rack, buf)
					if !rack.started {continue}
				}
			}

			// A row's first output is delayed by its own rack and any
			// incoming latency. Neither an envelope nor a preview ramp
			// should advance through this silent prefix.
			preview: ^Mix_Preview
			when live {if u == preview_track {preview = &levels.mix}}
			if len(rt.automation) > 0 && rt.automation[u].active {
				start, skip := first_frame, 0
				window: Region
				hold := false
				when continuous {hold = !feed.playing}
				when aligned {
					elapsed := d.clock - timing.output[u]
					skip = clamp(-elapsed, 0, n)
					if !hold {
						window = cursor.inserts.window
						// At reset first_wrap = window.end - audible,
						// including a negative offset on an unlooped seek.
						origin := window.end - d.first_wrap
						start = origin + max(0, elapsed)
					}
				}
				apply_curves(
					&rt.automation[u],
					buf[skip:],
					start,
					window,
					plan.frames,
					hold,
					preview,
				)
			} else if preview != nil && preview.pos < preview.total {
				skip := 0
				when aligned {skip = clamp(timing.output[u] - d.clock, 0, n)}
				for &s, j in buf[skip:] {s *= mix_eval(preview, preview.pos + j + 1)}
			} else {
				bal := preview.target if preview != nil else plan.balances[u]
				for &s in buf {s *= bal}
			}

			// Post-fader / post-bus level metering.
			when tap && !aligned {
				meter_tile(plan, cursor, levels, u, buf)
			}

			// Post-fader fan-out to submixes/sends.
			edge_begin := rt.edge_start[u]
			edge_end := edge_begin + rt.edge_len[u]
			for edge in rt.links[edge_begin:edge_end] {
				dst := edge.destination
				g := edge.gain
				send := buf
				when aligned {
					if d.clock + n <= timing.input[dst] {continue}
					send = delay_read(
						d.tap[u],
						buf,
						d.clock,
						timing.input[dst] - timing.output[u],
						&scratch,
					)
				}
				if !touched[dst] {
					touched[dst] = true
					for j in 0 ..< n {buses[dst][j] = send[j] * g}
				} else {
					for j in 0 ..< n {buses[dst][j] += send[j] * g}
				}
			}

			// Feed Master when this track/bus has no main submix override.
			to_master := rt.to_master[u]
			when aligned {to_master = to_master && d.clock + n > timing.master}
			if to_master {
				gain := rt.master_gain[u]
				main := buf
				when aligned {
					main = delay_read(
						d.tap[u],
						buf,
						d.clock,
						timing.master - timing.output[u],
						&scratch,
					)
				}
				for j in 0 ..< n {output[at + j] += main[j] * gain}
			}
			when aligned {
				// Keep the audible tile in the meter buffer for pre-master
				// stem export. Commit only after all readers have tapped it.
				line := d.tap[u]
				if !d.priming {
					audible := delay_read(line, buf, d.clock, len(line), &scratch)
					delay_write(line, buf, d.clock)
					if len(line) != 0 {copy(buf, audible)}
					accumulate_meter(levels, u, buf)
				} else {
					delay_write(line, buf, d.clock)
				}
			}
		}

		when live {
			if preview_track >= 0 {
				elapsed := n
				when aligned {elapsed -= clamp(timing.output[preview_track] - d.clock, 0, n)}
				advance_mix(&levels.mix, elapsed)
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
