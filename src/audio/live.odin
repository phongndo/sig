// One device-rate stereo input belongs to a compiled mixer graph. Only
// the caller owns the input slice. Neither plan nor cursor retains it.
package audio

import "../model"

compile_live :: proc(
	p: ^model.Project,
	root: string,
	rate: int,
	track_id: string,
	listen := Listen{},
	lease: ^Asset_Lease = nil,
	allow_stale := false, // Editor only: omit out-of-date frozen lanes.
) -> (
	^Plan,
	string,
) {
	if p == nil {return nil, "missing project"}
	track := -1
	if track_id != "" {
		track = model.index(p.tracks, track_id)
		if track < 0 {return nil, "unknown live input track"}
	}
	return compile_plan(p, root, rate, listen, track, lease, allow_stale = allow_stale)
}

// Even muted tracks retain their binding. Never reroute a muted input to
// the master or a different row when track order changes.
live_track :: proc "contextless" (plan: ^Plan) -> int {
	if plan == nil || plan.routing == nil {return -1}
	return plan.routing.live_row - 1
}

@(private)
Live_Feed :: struct {
	samples: [][2]f32,
	playing: bool,
}

// Supply disjoint output and finite stereo input at the plan rate. Nil
// input means silence, including after the instrument disconnects. Use a
// prepared cursor for every live plan, even with no effects or no song.
// A zero region is a single pass. A valid region loops the program only.
process_live :: proc "contextless" (
	plan: ^Plan,
	cursor: ^Cursor,
	out, input: [][2]f32,
	window: Region,
	playing: bool,
	levels: ^Levels,
) {
	if levels != nil {levels.peaks = {}}
	if len(out) == 0 {return}
	if plan == nil ||
	   cursor == nil ||
	   window != {} &&
		   (window.start < 0 || window.end <= window.start || window.end > plan.length) {
		for &s in out {s = {}}
		return
	}
	if live_track(plan) < 0 {
		if !playing {
			for &s in out {s = {}}
		} else if window != {} {
			process_region(plan, cursor, out, window, levels)
		} else if levels != nil {
			process_metered(plan, cursor, out, false, levels)
		} else {
			process(plan, cursor, out, false)
		}
		return
	}
	feed := Live_Feed {
		playing = playing,
	}
	if len(input) == len(out) && plan.routing.live_enabled {feed.samples = input}
	run_insert_core(plan, cursor, out, window if playing else Region{}, levels, true, feed)
}
