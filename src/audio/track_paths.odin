package audio

// Split only after validating and timing the entire song. Preserve original
// track indices, mix order, compensation, and even unrelated end times.
@(private)
split_track_paths :: proc(s: ^Track_Stream) {
	source := s.plan
	mix: ^Plan
	other: [METER_TRACKS]bool
	if s.return_path != nil {
		mix = return_plan(s)
		s.return_path.plan = mix
		other = retain_path(mix, s.row, false)
		// Keep the return node for injection, without its original notes.
		other[s.row] = false
		mix.voices = 0
	}
	tap := retain_path(source, s.row, true)
	lanes := source.lanes[:source.voices]
	source.voices = 0
	for lane in lanes {
		// A lane can contain several tracks. Keep their existing assignment
		// and relative order so that rounding is identical at every sum.
		shared := retain_lane(source, lane, &tap, mix != nil)
		if mix != nil {retain_lane(mix, lane, &other, shared)}
	}
}

// The tap keeps all paths to the chosen fader. The return keeps all paths
// to Master that do not cross into that fader, including parallel sends.
// Native racks are local to a row. Never infer reachability from levels.
@(private = "file")
retain_path :: proc(p: ^Plan, row: int, tap: bool) -> (keep: [METER_TRACKS]bool) {
	if tap {keep[row] = true}
	rt := p.routing
	if rt == nil {return}
	for i := rt.track_count - 1; i >= 0; i -= 1 {
		u := rt.order[i]
		if tap {rt.to_master[u] = false} else {keep[u] = rt.to_master[u]}
		base := rt.edge_start[u]
		n := 0
		for edge in rt.links[base:base + rt.edge_len[u]] {
			dst := edge.destination
			if !keep[dst] || !tap && dst == row {continue}
			keep[u] = true
			rt.links[base + n] = edge
			n += 1
		}
		rt.edge_len[u] = n
	}
	n := 0
	for u in rt.order[:rt.track_count] {
		if keep[u] {
			rt.order[n] = u
			n += 1
			continue
		}
		rt.bus_active[u] = false
		p.source_audible[u] = false
		if fx := p.inserts; fx != nil {
			fx.tracks[u] = nil
			if a := fx.alignment; a != nil {a.active[u] = false}
		}
	}
	rt.track_count = n
	return
}

// Return true if this path still uses the original lane. At most one
// filtered copy per lane, even when both paths share some events.
@(private = "file")
retain_lane :: proc(p: ^Plan, lane: []Event, keep: ^[METER_TRACKS]bool, shared: bool) -> bool {
	n := 0
	for &e in lane {if keep[e.track] {n += 1}}
	if n == 0 {return false}
	dst := lane[:n]
	if n < len(lane) {
		if shared {dst = make([]Event, n)}
		write := 0
		for &e in lane {
			if !keep[e.track] {continue}
			dst[write] = e
			write += 1
		}
	}
	p.lanes[p.voices] = dst
	p.voices += 1
	return n == len(lane)
}
