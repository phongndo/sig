package audio

@(private)
reset_inserts :: proc "contextless" (state: ^Insert_State, full: bool, tracks: int) {
	for rack in state.tracks[:tracks] {
		if rack != nil {rack_reset(rack)}
	}
	// A wrap cuts upstream tails, but queued samples from the end of the
	// previous lap are still in flight through the final master limiter.
	rack_reset_stages(state.master, full)
}

// Hold post-fader taps for the same duration as the master audio. Consume
// before overwriting, including tiles without active voices and the EOF drain.
// During priming every slot is overwritten exactly once without reading it.
@(private)
meter_delay_begin :: proc "contextless" (
	plan: ^Plan,
	state: ^Insert_State,
	levels: ^Levels,
	n: int,
	priming: bool,
) {
	for t in 0 ..< plan.tracks {
		i := t * plan.latency + state.meter_pos
		queued := state.meter_delay[i:i + n]
		if !priming {accumulate_meter(levels, t, queued)}
		for &s in queued {s = {}}
	}
}

// cursor.frame is the audible timeline position. Lane indices instead follow
// input_frame, ahead by exactly the longest path delay. Prime once per seek,
// even if the loop is much shorter than the lookahead window.
@(private)
run_inserts :: proc "contextless" (
	plan: ^Plan,
	cursor: ^Cursor,
	out: [][2]f32,
	loop: Region,
	meter: ^Levels,
) {
	if len(out) == 0 {return}
	run_insert_core(plan, cursor, out, loop, meter, false)
}

// Prime the same history as a playing process call, without advancing the
// audible frame or consuming any live input. Seek first, pass the effective
// loop (including {0, plan.length} for whole-song repeat) and transfer both
// the cursor and levels.mix to the consumer under exclusive ownership.
prime_cursor :: proc "contextless" (
	plan: ^Plan,
	cursor: ^Cursor,
	window: Region,
	levels: ^Levels,
) -> bool {
	if plan == nil ||
	   cursor == nil ||
	   plan.frames == 0 ||
	   cursor.inserts == nil ||
	   cursor.inserts.plan != plan.inserts ||
	   window != {} &&
		   (window.start < 0 || window.end <= window.start || window.end > plan.length) {
		return false
	}
	if live_track(plan) >= 0 {
		run_insert_core(plan, cursor, nil, window, levels, true, Live_Feed{playing = true})
	} else {
		run_insert_core(plan, cursor, nil, window, levels, false)
	}
	return true
}

@(private)
run_insert_core :: proc "contextless" (
	plan: ^Plan,
	cursor: ^Cursor,
	out: [][2]f32,
	loop: Region,
	meter: ^Levels,
	$armed: bool,
	feed := Live_Feed{},
) {
	state := cursor.inserts
	// An unprepared or stale cursor must never silently bypass a limiter.
	if state == nil || state.plan != plan.inserts || !armed && plan.frames == 0 {
		for &s in out {s = {}}
		return
	}
	levels := meter if meter != nil else &state.scratch
	looping := loop.end > loop.start
	if looping && (cursor.frame < loop.start || cursor.frame >= loop.end) {
		seek(plan, cursor, loop.start)
	}
	audible := cursor.frame
	n := len(out) if armed || looping else min(len(out), plan.frames - audible)
	prime := 0
	// Entering pause discards any song already queued in the master
	// lookahead. At natural EOF keep draining the live input instead.
	when armed {
		holding := !feed.playing || !looping && audible >= plan.frames
		if state.holding != holding {cursor.reset = true}
	}
	if cursor.reset || state.window != loop {
		reset_inserts(state, true, plan.tracks)
		state.window = loop
		if looping {
			seek(plan, cursor, loop.start)
			state.wrap_next = cursor.next
		}
		seek(plan, cursor, audible)
		cursor.reset = false
		state.input_frame = audible
		prime = plan.latency
		state.meter_pos = 0
		if d := state.delay; d != nil {
			d.clock = 0
			d.first_wrap = loop.end - audible
			d.span = loop.end - loop.start
			// Paused live monitoring has no future source to prime.
			// Cold queues already represent all the required silence.
			when armed {if !feed.playing || !looping && audible >= plan.frames {prime = 0}}
		}
	}
	cursor.frame = state.input_frame
	discard: [TILE][2]f32
	at := 0
	for prime > 0 || at < n {
		if looping && cursor.frame == loop.end {
			if state.delay == nil {reset_inserts(state, false, plan.tracks)}
			cursor.frame = loop.start
			cursor.next = state.wrap_next
		}
		count := min(prime, TILE) if prime > 0 else n - at
		if looping && state.delay == nil {count = min(count, loop.end - cursor.frame)}
		if state.delay != nil {
			count = min(count, TILE)
		} else if plan.latency > 0 {
			// One source tile at a time, never split inside a delay-ring write.
			count = min(count, TILE, plan.latency - state.meter_pos)
			meter_delay_begin(plan, state, levels, count, prime > 0)
		}
		buf := discard[:count] if prime > 0 else out[at:at + count]
		if armed || state.delay != nil {
			// Lookahead can read future song samples, never future live
			// input. Consume each real input frame once, after priming.
			part := Live_Feed {
				playing = !armed || feed.playing,
			}
			if prime == 0 && len(feed.samples) != 0 {part.samples = feed.samples[at:at + count]}
			if state.delay != nil {
				state.delay.priming = prime > 0
				// The continuous mixer also drains upstream lookahead after
				// the source cursor reaches EOF, without replaying voices.
				run_routed_core(
					plan,
					cursor,
					buf,
					false,
					&levels.buses,
					&levels.touched,
					.Aligned,
					levels,
					part,
				)
			} else {
				run_routed_core(
					plan,
					cursor,
					buf,
					false,
					&levels.buses,
					&levels.touched,
					.Live,
					levels,
					part,
				)
			}
		} else {
			// run_metered zero-fills after EOF, flushing queued limiter audio.
			run_metered(plan, cursor, buf, false, levels)
		}
		if d := state.delay; d != nil {
			if state.master !=
			   nil {aligned_rack(state.master, d, state.plan.alignment.master, buf)}
			d.clock += count
		} else if state.master != nil {rack_process(state.master, buf)}
		if state.delay == nil && plan.latency > 0 {
			state.meter_pos += count
			if state.meter_pos == plan.latency {state.meter_pos = 0}
		}
		if prime > 0 {
			prime -= count
		} else {
			at += count
		}
	}
	for &s in out[n:] {s = {}}
	if n < len(out) {advance_mix(&levels.mix, len(out) - n)}
	state.input_frame = cursor.frame
	cursor.frame = audible + n
	if looping {
		cursor.frame = loop.start + (cursor.frame - loop.start) % (loop.end - loop.start)
	}
	when armed {
		if !feed.playing {cursor.frame = audible}
		cursor.frame = min(cursor.frame, plan.frames)
		state.holding = !feed.playing || !looping && cursor.frame >= plan.frames
	}
}
