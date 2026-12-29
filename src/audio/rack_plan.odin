package audio

import "../model"

// Schema 7 permits latency only in the final master limiter. Track and aux
// paths stay aligned without delaying intentional reverb pre-delay.
@(private)
Inserts :: struct {
	tracks: [METER_TRACKS]^Rack,
	master: ^Rack,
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
) -> string {
	armed := live_track(plan) >= 0
	if len(p.effects) == 0 && !armed {return ""}
	ends: [METER_TRACKS]int
	for e in events {ends[e.track] = max(ends[e.track], e.end)}

	fx := new(Inserts)
	active := armed
	last := 0
	if rt := plan.routing; rt != nil {
		// A live-only path still needs its racks preallocated, without
		// extending the arrangement or the offline program's decay.
		monitor: [METER_TRACKS]bool
		if rt.live_enabled {monitor[rt.live_row - 1] = true}
		// Include decay only along audible paths. A return with no clips of
		// its own can still receive a tail from any of its upstream sends.
		for u in rt.order[:rt.track_count] {
			if !rt.bus_active[u] || ends[u] == 0 && !monitor[u] {continue}
			r, err := compile_owner(p.effects, p.tracks[u].id, root, plan.rate, cache)
			if err != "" {return err}
			if r != nil {
				if r.latency != 0 {return "track insert requires unsupported delay compensation"}
				fx.tracks[u] = r
				active = true
				if ends[u] > 0 {ends[u] += r.tail}
			}
			if rt.to_master[u] {last = max(last, ends[u])}
			begin := rt.edge_start[u]
			for edge in rt.links[begin:begin + rt.edge_len[u]] {
				dst := edge.destination
				ends[dst] = max(ends[dst], ends[u])
				if monitor[u] {monitor[dst] = true}
			}
		}
	} else {
		for end in ends[:plan.tracks] {last = max(last, end)}
	}
	master, err := compile_owner(p.effects, "", root, plan.rate, cache)
	if err != "" {return err}
	if master != nil {
		fx.master = master
		plan.latency = master.latency
		if last > 0 {last += master.tail - master.latency}
		active = true
	}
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
	if plan.latency > 0 {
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
