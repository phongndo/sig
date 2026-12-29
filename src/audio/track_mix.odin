package audio

import "../model"
import "core:math"
import "core:slice"

// The control thread compiles a second path behind a single external
// post-fader processor. It shares immutable sources and native kernels
// with the tap. Each path owns independent filters, delays and voices.
@(private)
Track_Return :: struct {
	master: ^Rack,
	plan:   ^Plan,
}

Track_Mix :: struct {
	frames, latency, tail: int,
	plan:                  ^Plan,
	cursor:                Cursor,
}

// Separate the return routing and timings before filtering either path.
// The external signal already contains this row's inserts and fader.
@(private)
return_plan :: proc(s: ^Track_Stream) -> ^Plan {
	row := s.row
	p := new(Plan)
	p^ = s.plan^
	p.balances[row] = {1, 1}
	rt := new(Routing)
	rt^ = s.plan.routing^
	p.routing = rt
	if len(rt.automation) > 0 {
		rt.automation = slice.clone(rt.automation)
		rt.automation[row] = {}
	}
	rt.links = slice.clone(rt.links)

	fx := new(Inserts)
	fx^ = s.plan.inserts^
	p.inserts = fx
	fx.tracks[row] = nil
	fx.master = s.return_path.master
	if fx.master != nil {p.latency += fx.master.latency}
	if fx.alignment != nil {
		a := new(Alignment)
		a^ = fx.alignment^
		// The processor has already consumed the row's native effects.
		// Delay the new signal by their original output time so that all
		// downstream joins and tap delays stay exactly as compiled.
		a.local[row] = true
		a.input[row] = a.output[row]
		fx.alignment = a
	}
	return p
}

// Longest serial decay from the replaced row to Master. Use an exclusive
// end offset of one to distinguish a zero-tail route from an absent one.
@(private = "file")
return_tail :: proc(p: ^Plan, row: int) -> int {
	rt := p.routing
	end: [METER_TRACKS]int
	end[row] = 1
	last := 1
	for u in rt.order[:rt.track_count] {
		if end[u] == 0 || !rt.bus_active[u] {continue}
		if r := p.inserts.tracks[u]; r != nil {end[u] += r.tail - r.latency}
		if rt.to_master[u] {last = max(last, end[u])}
		first := rt.edge_start[u]
		for edge in rt.links[first:first + rt.edge_len[u]] {
			dst := edge.destination
			end[dst] = max(end[dst], end[u])
		}
	}
	if r := p.inserts.master; r != nil {last += r.tail - r.latency}
	return last - 1
}

// Only open after the processor has learned its tail length. No file
// access, re-decoding, or new snapshot is required at this point.
open_track_mix :: proc(s: ^Track_Stream, tail_frames: int) -> (^Track_Mix, string) {
	if s != nil && s.source_mix != nil {
		return open_local_mix(s.source_mix, s.frames, tail_frames)
	}
	if s == nil ||
	   s.return_path == nil ||
	   s.return_path.plan == nil ||
	   s.plan == nil ||
	   s.plan.routing == nil ||
	   s.plan.inserts == nil ||
	   s.row != live_track(s.plan) ||
	   !s.plan.routing.live_enabled {
		return nil, "track was not prepared for a return"
	}
	if tail_frames < 0 || tail_frames > 10 * s.plan.rate {return nil, "invalid processor tail"}
	p := new(Plan)
	p^ = s.return_path.plan^
	tail := return_tail(p, s.row)
	return prepare_mix(p, s.frames + tail_frames + tail, tail)
}

// A scheduled instrument is a local source. Preserve this row's native
// inserts, automation, fader, other clips and all incoming and outgoing sends.
plan_instrument_mix :: proc(
	project: ^model.Project,
	root, track: string,
	rate: int,
	source := "",
) -> (
	^Plan,
	string,
) {
	if project == nil {return nil, "Missing project"}
	row := model.index(project.tracks, track)
	if row < 0 {return nil, "Unknown MIDI track"}
	if project.tracks[row].muted {return nil, "MIDI track is muted"}
	// The injected performance replaces just this frozen lane. A mute
	// does not disable the live input or any other source on the row.
	listen: Listen
	mute := [1]Lane_ID{{track, source}}
	if model.freeze_index(project, track, source) >= 0 {listen.mute = mute[:]}
	p, why := compile_live(project, root, rate, track, listen)
	if why != "" {return nil, why}
	if p.routing == nil || !p.routing.live_enabled {
		// A soloed child can still feed this bus while excluding the
		// bus's own sources. Diagnose that separately from broken routing.
		tracks := slice.clone(project.tracks)
		for &t in tracks {t.solo = false}
		all, issue := model.compile_routing(tracks, project.routes, project.automation)
		if issue != "" {return nil, issue}
		if all.audible[row] {return nil, "Solo excludes this MIDI lane"}
		return nil, "MIDI track has no active route to Master"
	}
	if p.length <= 0 {return nil, "Empty arrangement"}
	if p.frames > rate * MAX_STEM_SECONDS {return nil, "Rehearsal exceeds 10 minutes"}
	return p, ""
}

open_instrument_mix :: proc(plan: ^Plan, tail_frames: int) -> (^Track_Mix, string) {
	if plan == nil {return nil, "Invalid rehearsal mixer"}
	return open_local_mix(plan, plan.length, tail_frames)
}

@(private)
open_local_mix :: proc(plan: ^Plan, frames_in, tail_frames: int) -> (^Track_Mix, string) {
	row := live_track(plan)
	if row < 0 ||
	   plan.inserts == nil ||
	   !plan.routing.live_enabled {return nil, "Invalid rehearsal mixer"}
	if tail_frames < 0 || tail_frames > 10 * plan.rate {return nil, "Invalid instrument tail"}
	p := new(Plan)
	p^ = plan^
	// Backing audio can already extend beyond the last clip. Its decay
	// runs in parallel with the plug-in and its route, never in series.
	end := frames_in + tail_frames
	frames := max(p.frames, end + return_tail(p, row))
	return prepare_mix(p, frames, frames - end)
}

@(private)
prepare_mix :: proc(p: ^Plan, frames, tail: int) -> (^Track_Mix, string) {
	if p.latency > MAX_COMPENSATION_FRAMES {return nil, "mixer lookahead exceeds the delay limit"}
	if frames > MAX_STEM_SECONDS * p.rate {return nil, "mix with tails exceeds 10 minutes"}
	// Feed every frame through the live mixer, including its initial
	// lookahead. The caller trims those output frames. A normal seek would
	// prime the graph with silence, misaligning a post-fader return.
	p.frames = frames + p.latency
	cursor, why := prepare_cursor(p, context.allocator)
	if why != "" {return nil, why}
	reset_inserts(cursor.inserts, true, p.tracks)
	cursor.reset = false
	m := new(Track_Mix)
	m.frames, m.latency, m.tail = frames, p.latency, tail
	m.plan, m.cursor = p, cursor
	return m, ""
}

// The external signal starts at song frame zero, already compensated for the
// external processor's latency. Input beyond the wet duration is silence.
// Supply frames + latency samples in total and discard the first latency
// samples of output. Abort the render on a false result.
process_track_mix :: proc(m: ^Track_Mix, input, output: [2][]f32) -> bool {
	n := len(input[0])
	if m == nil ||
	   m.plan == nil ||
	   n < 1 ||
	   n > m.plan.frames - m.cursor.frame ||
	   len(input[1]) != n ||
	   len(output[0]) != n ||
	   len(output[1]) != n {return false}
	in_buf, out_buf: [TILE][2]f32
	for at := 0; at < n; {
		count := min(TILE, n - at)
		for &sample, i in in_buf[:count] {
			if m.cursor.frame + i >= m.frames - m.tail {
				sample = {}
				continue
			}
			for ch in 0 ..< 2 {
				value := input[ch][at + i]
				if math.is_nan(value) || math.is_inf(value) {return false}
				sample[ch] = value
			}
		}
		process_live(m.plan, &m.cursor, out_buf[:count], in_buf[:count], {}, true, nil)
		for sample, i in out_buf[:count] {
			for value, ch in sample {
				if math.is_nan(value) || math.is_inf(value) {return false}
				output[ch][at + i] = value
			}
		}
		at += count
	}
	return true
}
