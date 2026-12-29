package audio

import "../model"
import "core:math"

// One offline cursor over a saved post-fader path. The caller's request arena
// owns both the plan and this stream. Never share with the playback cursor.
Track_Stream :: struct {
	frames:      int,
	row:         int,
	plan:        ^Plan,
	cursor:      Cursor,
	levels:      Levels,
	return_path: ^Track_Return,
}

// A bus can carry other tracks' sends without having any events itself.
// Graph membership includes both silent tracks and active submixes.
open_track_stream :: proc(
	p: ^model.Project,
	root, track: string,
	rate: int,
	in_mix := false,
) -> (
	^Track_Stream,
	string,
) {
	if p == nil || !model.valid_id(track) {return nil, "invalid track ID"}
	row := model.index(p.tracks, track)
	if row < 0 {return nil, "unknown track"}
	if p.tracks[row].muted {return nil, "track is muted"}
	s := new(Track_Stream)
	plan: ^Plan
	err: string
	if in_mix {
		s.return_path = new(Track_Return)
		plan, err = compile_plan(p, root, rate, {}, row, nil, s.return_path)
	} else {
		view, why := pre_master_view(p)
		if why != "" {return nil, why}
		plan, err = compile(&view, root, rate)
	}
	if err != "" {return nil, err}
	active := plan.routing.bus_active[row] if plan.routing != nil else plan.source_audible[row]
	if !active {return nil, "track is excluded by solo or has no active path to master"}
	if plan.frames <= 0 {return nil, "empty arrangement"}
	if plan.frames > rate * MAX_STEM_SECONDS {return nil, "track render exceeds 10 minutes"}
	s.plan, s.row, s.frames = plan, row, plan.frames
	split_track_paths(s)
	cursor, issue := prepare_cursor(plan, context.allocator)
	if issue != "" {return nil, issue}
	seek(plan, &cursor, 0)
	s.cursor = cursor
	return s, ""
}

// Copy each aligned post-fader tile before the next call reuses it. This
// tap precedes send and main output trims. Keep float headroom until the
// final processor, and feed silence after EOF for latency and tail drain.
read_track_stream :: proc(s: ^Track_Stream, output: [2][]f32) -> bool {
	n := len(output[0])
	if s == nil || s.plan == nil || n <= 0 || n != len(output[1]) {return false}
	mix: [TILE][2]f32
	for at := 0; at < n; {
		size := min(TILE, n - at)
		s.levels.buses[s.row] = {}
		process_metered(s.plan, &s.cursor, mix[:size], false, &s.levels)
		for sample, i in s.levels.buses[s.row][:size] {
			for x, ch in sample {
				if math.is_nan(x) || math.is_inf(x) {return false}
				output[ch][at + i] = x
			}
		}
		at += size
	}
	return true
}
