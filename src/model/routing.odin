// Directed mixer routing validation and topological scheduling.
// Pure, deterministic, allocation-free; no DSP or UI dependencies.
package model

import "core:math"

MAX_ROUTES :: 1024
MAX_PATH_GAIN_DB :: 48.0 // Caps coherent single-track-to-master DAG amplification (~251x).

Route :: struct {
	source, destination: string,
	gain_db:             f64,
	send:                bool,
}

Route_Edge :: struct {
	source, destination: int,
	gain_db:             f64,
	send:                bool,
}

Topology :: struct {
	track_count: int,
	order:       [MAX_ITEMS]int, // Sources-first topological track indices (0..<track_count).
	edge_count:  int,
	edges:       [MAX_ROUTES]Route_Edge, // Active links grouped by source in topological order.
	edge_start:  [MAX_ITEMS]int, // First index in edges[] for each track index.
	edge_len:    [MAX_ITEMS]int, // Number of active outgoing edges for each track index.
	to_master:   [MAX_ITEMS]bool, // Active track -> master main output.
	audible:     [MAX_ITEMS]bool, // Tracks whose own clips/sources contribute to master.
	bus_active:  [MAX_ITEMS]bool, // Tracks that must process audio (own clips or upstream bus).
	max_path_db: f64, // Worst-case coherent single-track-to-master gain (full graph).
}

// Optional preview limits apply to one absolute fader override at a time.
// Only a live plan needs them. Project/history validation omits this work.
compile_routing :: proc(
	tracks: []Track,
	routes: []Route,
	automation: []Automation_Lane = nil,
	preview_max_db: ^[MAX_ITEMS]f64 = nil,
) -> (
	Topology,
	string,
) {
	topo: Topology
	n := len(tracks)
	if n > MAX_ITEMS {return {}, "too many tracks"}
	if len(routes) > MAX_ROUTES {return {}, "too many routes"}
	gains: [MAX_ITEMS]f64
	for t, i in tracks {
		gains[i] = t.gain_db
		if !valid_id(t.id) {return {}, "invalid track ID"}
		for j in 0 ..< i {
			if tracks[j].id == t.id {return {}, "duplicate track ID"}
		}
		if !(t.output_gain_db >= -120 &&
			   t.output_gain_db <= 0) {return {}, "output gain must be -120..0 dB"}
		if !(t.gain_db >= -120 && t.gain_db <= 12) {return {}, "invalid track gain (-120..12 dB)"}
	}

	if len(automation) > 0 {
		if err := automation_bounds(tracks, automation, &gains); err != "" {return {}, err}
	}

	// Validate routes and build adjacency before applying mute/solo.
	all_edges: [MAX_ROUTES]Route_Edge
	seen: [MAX_ITEMS][MAX_ITEMS / 64]u64
	has_main: [MAX_ITEMS]bool
	indegree: [MAX_ITEMS]int
	for r, ri in routes {
		src := index(tracks, r.source)
		if src < 0 {return {}, "route refers to missing source track"}
		dst := index(tracks, r.destination)
		if dst < 0 {return {}, "route refers to missing destination track"}
		if src == dst {return {}, "route cannot target its own track"}
		word, bit := dst >> 6, u64(1) << uint(dst & 63)
		if seen[src][word] & bit != 0 {return {}, "duplicate route between tracks"}
		seen[src][word] |= bit

		gain := r.gain_db
		if r.send {
			if !(gain >= -120 && gain <= 0) {return {}, "send gain must be -120..0 dB"}
			if gain == 0 {gain = 0}
		} else {
			if has_main[src] {return {}, "track has multiple main outputs"}
			if !(gain == 0) {return {}, "main output route must be 0 dB"}
			has_main[src] = true
			gain = tracks[src].output_gain_db
		}
		all_edges[ri] = {src, dst, gain, r.send}
		indegree[dst] += 1
	}

	// Deterministic sources-first topological sort (lowest track index breaks ties).
	placed: [MAX_ITEMS]bool
	for step in 0 ..< n {
		pick := -1
		for i in 0 ..< n {
			if !placed[i] && indegree[i] == 0 {pick = i; break}
		}
		if pick < 0 {return {}, "routing cycle detected"}
		placed[pick] = true
		topo.order[step] = pick
		for ri in 0 ..< len(routes) {
			if all_edges[ri].source == pick {indegree[all_edges[ri].destination] -= 1}
		}
	}
	topo.track_count = n

	// Bound worst-case coherent single-track-to-master gain across all DAG paths
	// on the full graph (before mute/solo) so dense DAGs cannot explode gain.
	preview_edges: [MAX_ROUTES]Preview_Edge
	preview_count := 0
	path_gain: [MAX_ITEMS]f64
	peak_linear := 0.0
	for step := n - 1; step >= 0; step -= 1 {
		u := topo.order[step]
		fader := math.pow(10.0, gains[u] / 20.0)
		sum := math.pow(10.0, tracks[u].output_gain_db / 20.0) if !has_main[u] else 0.0
		for ri in 0 ..< len(routes) {
			e := all_edges[ri]
			if e.source == u {
				link := math.pow(10.0, e.gain_db / 20.0)
				sum += link * path_gain[e.destination]
				if preview_max_db != nil {
					preview_edges[preview_count] = {u, e.destination, fader * link}
					preview_count += 1
				}
			}
		}
		g := fader * sum
		if math.is_nan(g) || math.is_inf(g, 0) || g > MAX_PATH_LINEAR {
			return {}, "routing path gain exceeds 48 dB limit"
		}
		path_gain[u] = g
		peak_linear = max(peak_linear, g)
	}
	topo.max_path_db = 20.0 * math.log10(peak_linear) if peak_linear > 0 else -120.0

	if preview_max_db != nil {
		preview_limits(
			preview_max_db[:n],
			gains[:n],
			path_gain[:n],
			preview_edges[:preview_count],
			topo.max_path_db,
		)
	}

	// Compute unmuted reachability to master (reverse topological order).
	can_reach_master: [MAX_ITEMS]bool
	for step := n - 1; step >= 0; step -= 1 {
		u := topo.order[step]
		if tracks[u].muted {continue}
		if !has_main[u] {
			can_reach_master[u] = true
			continue
		}
		for ri in 0 ..< len(routes) {
			e := all_edges[ri]
			if e.source == u && can_reach_master[e.destination] {
				can_reach_master[u] = true
				break
			}
		}
	}

	any_solo := false
	for t in tracks {
		if t.solo {any_solo = true; break}
	}

	// Exact path-through-solo reachability: an edge or master feed is active iff
	// it lies on an unmuted path to master passing through a live soloed track.
	to_solo: [MAX_ITEMS]bool
	from_solo: [MAX_ITEMS]bool
	if any_solo {
		live_solo: [MAX_ITEMS]bool
		for i in 0 ..< n {
			live_solo[i] = tracks[i].solo && !tracks[i].muted && can_reach_master[i]
		}
		for step := n - 1; step >= 0; step -= 1 {
			u := topo.order[step]
			if tracks[u].muted {continue}
			if live_solo[u] {
				to_solo[u] = true
				continue
			}
			for ri in 0 ..< len(routes) {
				e := all_edges[ri]
				if e.source == u && to_solo[e.destination] {
					to_solo[u] = true
					break
				}
			}
		}
		for step in 0 ..< n {
			u := topo.order[step]
			if tracks[u].muted {continue}
			if live_solo[u] {
				from_solo[u] = true
				continue
			}
			for ri in 0 ..< len(routes) {
				e := all_edges[ri]
				if e.destination == u && from_solo[e.source] {
					from_solo[u] = true
					break
				}
			}
		}
	}

	// Emit audibility masks, master flags and deterministic contiguous active edges.
	for step in 0 ..< n {
		u := topo.order[step]
		if any_solo {
			topo.audible[u] = to_solo[u]
			topo.bus_active[u] = to_solo[u] || (from_solo[u] && can_reach_master[u])
			topo.to_master[u] = !has_main[u] && !tracks[u].muted && from_solo[u]
		} else {
			topo.audible[u] = can_reach_master[u]
			topo.bus_active[u] = can_reach_master[u]
			topo.to_master[u] = !has_main[u] && !tracks[u].muted
		}

		topo.edge_start[u] = topo.edge_count
		if tracks[u].muted {continue}
		// Order outgoing edges by destination project index for determinism independent of routes[].
		for dst in 0 ..< n {
			word, bit := dst >> 6, u64(1) << uint(dst & 63)
			if seen[u][word] & bit == 0 {continue}
			if tracks[dst].muted || !can_reach_master[dst] {continue}
			if any_solo && !(to_solo[dst] || from_solo[u]) {continue}
			for ri in 0 ..< len(routes) {
				e := all_edges[ri]
				if e.source == u && e.destination == dst {
					topo.edges[topo.edge_count] = e
					topo.edge_count += 1
					break
				}
			}
		}
		topo.edge_len[u] = topo.edge_count - topo.edge_start[u]
	}

	return topo, ""
}

@(private = "file")
MAX_PATH_LINEAR :: 251.188643150958 // 10^(48 / 20)

@(private = "file")
Preview_Edge :: struct {
	source, destination: int,
	weight:              f64,
}

// via[u] is the part of u's master gain that passes through the target.
// Scaling just that fader by k changes the total at u by (k-1)*via[u].
// Accumulate all paths, including split sends that meet again downstream,
// in reverse topological edge order. No allocation, O(n * (n + edges)).
@(private = "file")
preview_limits :: proc(out, gains, path_gain: []f64, edges: []Preview_Edge, peak_db: f64) {
	for gain, target in gains {
		out[target] = 12
		// Even raising every path by the entire override would be safe.
		if len(edges) == 0 || peak_db + (12 - gain) <= MAX_PATH_GAIN_DB {continue}
		via: [MAX_ITEMS]f64
		via[target] = path_gain[target]
		for e in edges {
			via[e.source] += e.weight * via[e.destination]
		}
		room := math.inf_f64(1)
		for g, u in path_gain {
			if via[u] > 0 {room = min(room, (MAX_PATH_LINEAR - g) / via[u])}
		}
		limit := gain + 20 * math.log10(1 + room)
		if limit < 12 {
			// Allow for rounding when converting this bound back to linear.
			out[target] = max(gain, limit - 1e-10)
		}
	}
}
