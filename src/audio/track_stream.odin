package audio

import "../model"
import "core:math"
import "core:slice"

// One offline cursor over a single mixer tap. The caller's request arena
// owns both the plan and this stream. Never share with the playback cursor.
Track_Stream :: struct {
	frames:      int,
	row:         int,
	plan:        ^Plan,
	cursor:      Cursor,
	levels:      Levels,
	return_path: ^Track_Return,
	source_mix:  ^Plan,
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

// A channel print replaces just the local voices before the first insert.
// A private unity mix keeps recording cuts, releases, Keys and current MIDI
// prints on the same grid as playback. Only this row's assets are decoded.
// A bus is ambiguous even if today's mute or solo hides its incoming links.
open_preinsert_stream :: proc(
	p: ^model.Project,
	root, track: string,
	rate: int,
	in_mix := false,
) -> (
	^Track_Stream,
	string,
) {
	if p == nil || !model.valid_id(track) {return nil, "invalid track ID"}
	if len(p.tracks) > model.MAX_ITEMS {return nil, "too many tracks"}
	row := model.index(p.tracks, track)
	if row < 0 {return nil, "unknown track"}
	for route in p.routes {
		if route.destination == track {return nil, "choose a source track without incoming routes"}
	}
	view := p^
	if in_mix {
		// Only the row being auditioned returns to its original voices.
		// Other printed channels, mixer automation and native FX stay in
		// the return path. Compile both sides against the same PCM budget.
		if i := model.print_index(p, track); i >= 0 {
			if len(p.prints) > model.MAX_PRINTS {return nil, "too many channel prints"}
			view.prints = slice.clone(p.prints)
			view.prints[i].bypassed = true
		}
		s := new(Track_Stream)
		s.plan = new(Plan)
		backing, why := compile_plan(&view, root, rate, {}, row, nil, source_tap = s.plan)
		if why != "" {return nil, why}
		if max(s.plan.frames, backing.frames) >
		   rate * MAX_STEM_SECONDS {return nil, "mix exceeds 10 minutes"}
		s.source_mix, s.row, s.frames = backing, row, s.plan.frames
		return s, ""
	}
	view.routes, view.effects, view.automation = nil, nil, nil
	view.prints = nil // Always feed the original sources to a replacement print.
	view.tracks = make([]model.Track, len(p.tracks))
	for t, i in p.tracks {
		view.tracks[i] = {
			id           = t.id,
			midi_channel = t.midi_channel,
			muted        = i != row,
		}
	}
	plan, why := compile(&view, root, rate)
	if why != "" {return nil, why}
	// End at the last local voice, independently of empty pattern space,
	// other tracks, and the native effects that will process the print.
	frames := 0
	for lane in plan.lanes[:plan.voices] {frames = max(frames, lane[len(lane) - 1].end)}
	if frames == 0 {return nil, "no unmuted audio on this source track"}
	if frames > rate * MAX_STEM_SECONDS {return nil, "source track exceeds 10 minutes"}
	plan.frames, plan.length = frames, frames
	s := new(Track_Stream)
	s.plan, s.row, s.frames = plan, row, frames
	return s, ""
}

// Copy each aligned tile before the next call reuses it. Both taps
// precede send and main output trims. Keep float headroom until the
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
