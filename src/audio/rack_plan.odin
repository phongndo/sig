package audio

import "../dsp"
import "../model"

// Bound the longest serial lookahead path even when a project has hundreds
// of tracks and effects. Delay storage is shared across all sends on each row.
MAX_SERIAL_LIMITERS :: 16
MAX_COMPENSATION_FRAMES :: MAX_SERIAL_LIMITERS * (MAX_RATE * 5 / 1000 + dsp.LIM_TP_DELAY)

@(private)
Alignment :: struct {
	active, local: [METER_TRACKS]bool,
	input, output: [METER_TRACKS]int,
	master:        int,
}

@(private)
Inserts :: struct {
	tracks:    [METER_TRACKS]^Rack,
	master:    ^Rack,
	alignment: ^Alignment, // nil for dry and master-only lookahead
}

@(private)
Insert_State :: struct {
	plan:        ^Inserts,
	tracks:      [METER_TRACKS]^Rack_State,
	master:      ^Rack_State,
	scratch:     Levels, // unmetered FX processing uses the same tiles as live
	input_frame: int,
	holding:     bool,
	meter_delay: [][2]f32,
	meter_pos:   int,
	delay:       ^Delay_State,
	window:      Region,
	wrap_next:   [MAX_VOICES]int,
}

@(private)
compile_inserts :: proc(
	plan: ^Plan,
	p: ^model.Project,
	root: string,
	events: []Event,
	cache: ^Rack_Cache,
	feed: ^Track_Return,
) -> string {
	armed := live_track(plan) >= 0
	if len(p.effects) == 0 && !armed {return ""}
	ends: [METER_TRACKS]int
	for e in events {ends[e.track] = max(ends[e.track], e.end)}

	fx := new(Inserts)
	active := armed
	last := 0
	if rt := plan.routing; rt != nil {
		timing: Alignment
		// A live-only path still needs its racks preallocated, without
		// extending the arrangement or the offline program's decay.
		monitor: [METER_TRACKS]bool
		if rt.live_enabled {monitor[rt.live_row - 1] = true}
		for end, i in ends[:plan.tracks] {timing.local[i] = end > 0 || monitor[i]}
		// Include decay only along audible paths. A return with no clips of
		// its own can still receive a tail from any of its upstream sends.
		for u in rt.order[:rt.track_count] {
			if !rt.bus_active[u] || ends[u] == 0 && !monitor[u] {continue}
			timing.active[u] = true
			timing.output[u] = timing.input[u]
			r, err := compile_owner(p.effects, p.tracks[u].id, root, plan.rate, cache)
			if err != "" {return err}
			if r != nil {
				fx.tracks[u] = r
				active = true
				timing.output[u] += r.latency
				if ends[u] > 0 {ends[u] += r.tail - r.latency}
			}
			if rt.to_master[u] {
				last = max(last, ends[u])
				timing.master = max(timing.master, timing.output[u])
			}
			begin := rt.edge_start[u]
			for edge in rt.links[begin:begin + rt.edge_len[u]] {
				dst := edge.destination
				timing.input[dst] = max(timing.input[dst], timing.output[u])
				ends[dst] = max(ends[dst], ends[u])
				if monitor[u] {monitor[dst] = true}
			}
		}
		if timing.master > 0 {
			fx.alignment = new(Alignment)
			fx.alignment^ = timing
			plan.latency = timing.master
		}
	} else {
		for end in ends[:plan.tracks] {last = max(last, end)}
	}
	master, err := compile_owner(p.effects, "", root, plan.rate, cache)
	if err != "" {return err}
	// The tap and return share one compilation, including impulse samples.
	// Reserve Master for the return. The tap needs its own pre-master clock.
	if feed != nil {
		feed.master = master
		master = nil
	}
	if master != nil {
		fx.master = master
		plan.latency += master.latency
		if last > 0 {last += master.tail - master.latency}
		active = true
	}
	if plan.latency > MAX_COMPENSATION_FRAMES {return "mixer lookahead exceeds the delay limit"}
	if active {
		plan.inserts = fx
		plan.frames = max(plan.frames, last)
	}
	return ""
}

// Allocate once per stream, in the producer's arena. A seed cursor may be
// reused sequentially. Copies alias the same effects and must never run
// concurrently. Zero cursors remain sufficient on plans with no inserts.
prepare_cursor :: proc(plan: ^Plan, allocator := context.allocator) -> (Cursor, string) {
	if plan == nil {return {}, "missing audio plan"}
	if plan.inserts == nil {return {}, ""}
	state, err := new(Insert_State, allocator)
	if err != nil {return {}, "cannot allocate stream state"}
	state.plan = plan.inserts
	if a := plan.inserts.alignment; a != nil {
		// At most plan.latency stereo frames per active row. The rack
		// itself covers output - input of that interval.
		count := 0
		for u in 0 ..< plan.tracks {
			if !a.active[u] {continue}
			if a.local[u] {count += a.input[u]}
			count += plan.latency - a.output[u]
		}
		if count < 0 || count > METER_TRACKS * MAX_COMPENSATION_FRAMES {
			return {}, "mixer delay exceeds memory limit"
		}
		d, why := new(Delay_State, allocator)
		if why != nil {return {}, "cannot allocate mixer delay state"}
		history, issue := make([][2]f32, count, allocator)
		if issue != nil {return {}, "cannot allocate mixer delay history"}
		for u in 0 ..< plan.tracks {
			if !a.active[u] {continue}
			if a.local[u] {
				d.local[u] = history[:a.input[u]]
				history = history[a.input[u]:]
			}
			n := plan.latency - a.output[u]
			d.tap[u] = history[:n]
			history = history[n:]
		}
		state.delay = d
	} else if plan.latency > 0 {
		delay, alloc_err := make([][2]f32, plan.tracks * plan.latency, allocator)
		if alloc_err != nil {return {}, "cannot allocate meter delay"}
		state.meter_delay = delay
	}
	for rack, i in plan.inserts.tracks[:plan.tracks] {
		if rack == nil {continue}
		st, why := new_rack_state(rack, allocator)
		if why != "" {return {}, why}
		state.tracks[i] = st
	}
	if plan.inserts.master != nil {
		st, why := new_rack_state(plan.inserts.master, allocator)
		if why != "" {return {}, why}
		state.master = st
	}
	return Cursor{inserts = state, reset = true}, ""
}
