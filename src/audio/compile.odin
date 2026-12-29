package audio

import "../model"
import "core:fmt"
import "core:math"
import vm "core:mem/virtual"
import "core:slice"
import "core:strings"

MAX_EVENTS :: 262144

@(private)
Sample_Slot :: struct {
	data:       Sample,
	kind:       string,
	generation: u64,
	index:      int,
	loop_start: int,
	loop_end:   int,
}

@(private)
Pattern_Slot :: struct {
	using original: ^model.Pattern,
	scheduled:      []model.Note,
	bends:          []Bend_Point,
}

@(private)
valid_note :: proc(n: model.Note, length: int) -> bool {
	return(
		n.tick >= 0 &&
		n.tick < length &&
		n.duration >= 0 &&
		n.duration <= length - n.tick &&
		n.key >= 0 &&
		n.key <= 127 &&
		n.velocity >= 1 &&
		n.velocity <= 127 \
	)
}

// Use the lowest free voice at each onset. An optional single-row pass
// extracts a dry source while compacting all remaining events in order.
// Unselected events allocate no new scratch. The default consumes all.
@(private)
schedule_voices :: proc(plan: ^Plan, events: []Event, lanes: []int, row := -1) -> (int, string) {
	ends, sizes: [MAX_VOICES]int
	for &e, i in events {
		if row >= 0 && e.track != row {continue}
		v := 0
		for v < MAX_VOICES && ends[v] > e.start {v += 1}
		if v == MAX_VOICES {return 0, fmt.aprintf("more than %d overlapping voices", MAX_VOICES)}
		ends[v] = e.end
		sizes[v] += 1
		lanes[i] = v
		plan.voices = max(plan.voices, v + 1)
		plan.frames = max(plan.frames, e.end)
	}
	for v in 0 ..< plan.voices {plan.lanes[v] = make([]Event, sizes[v])}
	written: [MAX_VOICES]int
	remaining := 0
	for &e, i in events {
		if row >= 0 && e.track != row {
			if remaining != i {events[remaining] = e}
			remaining += 1
			continue
		}
		v := lanes[i]
		plan.lanes[v][written[v]] = e
		written[v] += 1
	}
	return remaining, ""
}

// Lower a validated project to scheduled voices. The project may be freed
// on return. Allocate plan data from the caller's arena and keep indices,
// sorted events and lane-assignment scratch local to this compilation.
compile :: proc(
	p: ^model.Project,
	root: string,
	rate: int,
	listen := Listen{},
	lease: ^Asset_Lease = nil,
) -> (
	^Plan,
	string,
) {
	return compile_plan(p, root, rate, listen, -1, lease)
}

@(private)
compile_plan :: proc(
	p: ^model.Project,
	root: string,
	rate: int,
	listen: Listen,
	input: int,
	lease: ^Asset_Lease,
	feed: ^Track_Return = nil,
	allow_stale := false,
	source_tap: ^Plan = nil,
) -> (
	result: ^Plan,
	issue: string,
) {
	if lease != nil && lease.count != 0 {return nil, "asset lease still in use"}
	defer if result == nil {release_assets(lease)}
	if p == nil {return nil, "missing project"}
	if feed != nil && (input < 0 || input >= len(p.tracks)) {return nil, "invalid return track"}
	if !model.valid_meters(model.meter_map(p)) {return nil, "invalid time signature"}
	if len(p.samples) > model.MAX_ITEMS {return nil, "too many samples"}
	tempo := model.clock(p)
	if !model.valid_clock(tempo) || model.frame(0, tempo, rate) < 0 {
		return nil, "invalid tempo or sample rate"
	}
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)

	#assert(METER_TRACKS == model.MAX_ITEMS)
	#assert(MAX_ROUTE_EDGES == model.MAX_ROUTES)
	if len(p.tracks) > METER_TRACKS {return nil, "too many tracks"}
	if len(p.automation) > model.MAX_AUTOMATION_LANES {return nil, "too many automation lanes"}
	mask, listen_err := listen_mask(p, listen, temp)
	if listen_err != "" {return nil, listen_err}
	mix_tracks := p.tracks
	if listen.bus != "" {
		mix_tracks = slice.clone(p.tracks, temp)
		for &track in mix_tracks {track.solo = track.id == listen.bus}
	}
	routed := input >= 0 || len(p.routes) > 0
	automated := false
	for lane in p.automation {
		if !lane.bypassed && (lane.parameter == "gain_db" || lane.parameter == "pan") {
			automated = true
			routed = true
			break
		}
	}
	for t in mix_tracks {if t.output_gain_db != 0 {routed = true; break}}
	if len(p.effects) > 0 {
		if why := model.validate_effects(p.tracks, p.samples, p.effects);
		   why != "" {return nil, why}
		for fx in p.effects {
			if !fx.bypassed && fx.track != "" {routed = true; break}
		}
	}
	topo: model.Topology
	max_db: [METER_TRACKS]f64
	if routed {
		rerr: string
		topo, rerr = model.compile_routing(mix_tracks, p.routes, p.automation, &max_db)
		if rerr != "" {return nil, rerr}
	} else if len(p.automation) > 0 {
		if why := model.validate_automation(p); why != "" {return nil, why}
	}
	tracks := make(map[string]^model.Track, len(p.tracks), temp)
	any_solo := false
	for &track in mix_tracks {
		if !(track.gain_db >= -120 && track.gain_db <= 60 && track.pan >= -1 && track.pan <= 1) {
			return nil, "invalid gain or pan"
		}
		if track.solo {any_solo = true}
		tracks[track.id] = &track
	}
	audible: [METER_TRACKS]bool
	for track, i in mix_tracks {
		audible[i] = topo.audible[i] if routed else (!track.muted && (!any_solo || track.solo))
	}
	samples := make(map[string]Sample_Slot, len(p.samples), temp)
	has_midi := false
	for sample, i in p.samples {
		if sample.kind != "" {
			if !model.valid_sound(sample.kind) || !model.valid_id(sample.id) {
				return nil, "invalid sound"
			}
			if sample.loop_start != 0 || sample.loop_end != 0 {return nil, "only WAVs can loop"}
			if sample.kind == model.SOUND_MIDI {has_midi = true}
		}
		if !model.valid_loop(sample.loop_start, sample.loop_end) {
			return nil, "invalid sample loop bounds"
		}
		samples[sample.id] = {
			index      = i,
			kind       = sample.kind,
			loop_start = sample.loop_start,
			loop_end   = sample.loop_end,
		}
	}

	// A linked MIDI-only score can represent millions of silent events.
	// Filter once per pattern. Retain the original for recording validation.
	patterns := make(map[string]Pattern_Slot, len(p.patterns), temp)
	remaining := model.MAX_NOTES
	controllers := model.MAX_EXPRESSION_EVENTS
	for &pattern in p.patterns {
		notes := pattern.notes
		if has_midi || len(pattern.expression) > 0 {
			if len(notes) > remaining {return nil, "too many notes"}
			remaining -= len(notes)
		}
		if has_midi {
			count := 0
			for n in notes {
				if samples[n.sample].kind != model.SOUND_MIDI {
					count += 1
				} else if !valid_note(n, pattern.length) {
					return nil, "invalid note"
				}
			}
			if count == 0 {
				notes = nil
			} else if count < len(notes) {
				notes = make([]model.Note, count, temp)
				i := 0
				for n in pattern.notes {
					if samples[n.sample].kind == model.SOUND_MIDI {continue}
					notes[i] = n
					i += 1
				}
			}
		}
		bends: []Bend_Point
		if len(pattern.expression) > 0 {
			if len(pattern.expression) > controllers {
				return nil, "too many MIDI expression events"
			}
			controllers -= len(pattern.expression)
			why: string
			notes, why = pedal_notes(notes, pattern.expression, pattern.length, samples, temp)
			if why != "" {return nil, why}
			if len(notes) > 0 {bends = compile_bends(&pattern, tempo, rate, temp)}
		}
		patterns[pattern.id] = {&pattern, notes, bends}
	}

	if len(p.audio_clips) > len(p.clips) {return nil, "too many audio clips"}
	if why := model.validate_freezes(p); why != "" {return nil, why}
	if why := model.validate_prints(p); why != "" {return nil, why}
	budget := MAX_PROJECT_WAVE
	dry := audible
	bank: Print_Bank
	status: [METER_TRACKS]Print_Status
	printed: [model.MAX_PRINTS]Event
	nprints, failure := print_events(
		p,
		root,
		rate,
		dry[:],
		mask,
		routed,
		allow_stale,
		&budget,
		lease,
		&bank,
		status[:],
		printed[:],
		temp,
	)
	if failure != "" {return nil, failure}
	count, length, edits := nprints, 0, 0
	for clip in p.clips {
		track, pattern := tracks[clip.track], patterns[clip.pattern]
		if pattern.original == nil || track == nil {
			return nil, "clip references unknown track or pattern"
		}
		if a, ok := model.audio_clip(p, clip.id); ok {
			edits += 1
			if samples[a.sample].kind != "" ||
			   !model.valid_audio_clip(a, clip, pattern.original^, tempo) {
				return nil, "invalid audio clip"
			}
			step := u64(4294967296.0 * f64(a.rate) / f64(rate) + 0.5)
			origin := model.frame(a.origin_tick, tempo, rate)
			length = max(length, origin + source_boundary(a, step, a.end_frame))
			// The old tick grid can round slightly past the resampled
			// last frame. Preserve that original length on a pure split.
			if a.origin_frame == 0 && a.end_frame == a.frames {
				ticks := model.recording_ticks(a.origin_tick, a.frames, tempo, a.rate)
				length = max(length, model.frame(a.origin_tick + ticks, tempo, rate))
			}
		} else {
			if clip.tick < 0 ||
			   pattern.length <= 0 ||
			   clip.tick > model.MAX_TICK - pattern.length {
				return nil, "invalid clip bounds"
			}
			length = max(length, model.frame(clip.tick + pattern.length, tempo, rate))
		}
		track_index := model.index(p.tracks, clip.track)
		if clip.muted || !dry[track_index] {continue}
		selected := len(pattern.scheduled)
		if mask != nil {
			selected = 0
			for note in pattern.scheduled {
				slot, ok := samples[note.sample]
				if !ok {return nil, "note references unknown sample"}
				if lane_enabled(mask, track_index, slot.index) {selected += 1}
			}
		}
		if selected > MAX_EVENTS - count {
			return nil, "arrangement exceeds 262144 scheduled notes"
		}
		count += selected
	}

	if edits != len(p.audio_clips) {return nil, "unknown audio clip"}
	blends, blend_err := compile_blends(p, rate, temp)
	if blend_err != "" {return nil, blend_err}
	count += min(len(p.freezes), MAX_EVENTS - count)
	events := make([]Event, count, temp)
	recording :=
		len(p.audio_clips) > 0 &&
		len(p.audio_clips) == len(p.clips) &&
		length >= model.frame(8 * model.BAR, tempo, rate)
	index := 0
	keys: ^Keys_Bank
	for clip in p.clips {
		track, pattern := tracks[clip.track], patterns[clip.pattern]
		track_index := model.index(p.tracks, clip.track)
		enabled := !clip.muted && dry[track_index]
		// The editor still needs the original recording for trims and
		// high zoom, even when its printed effect owns the audible voice.
		keep_source :=
			allow_stale &&
			!clip.muted &&
			status[track_index] == .Active &&
			len(pattern.scheduled) == 1
		bal := balance(track.gain_db, track.pan)
		bend: ^Bend_Clip
		a, edited := model.audio_clip(p, clip.id)
		clip_event_start := index
		has_details := len(p.note_details) > 0
		Slide_Marker :: struct {
			sample:     string,
			start, end: int,
			key:        int,
			fine_pitch: f64,
		}
		slides: [dynamic]Slide_Marker
		if has_details {slides = make([dynamic]Slide_Marker, 0, 4, temp)}
		for note in pattern.scheduled {
			if !valid_note(note, pattern.length) {
				return nil, "invalid note"
			}
			slot, ok := samples[note.sample]
			if !ok {
				return nil, "note references unknown sample"
			}
			if enabled {
				if !lane_enabled(mask, track_index, slot.index) {continue}
			} else if !keep_source ||
			   slot.kind != "" ||
			   note.duration != 0 ||
			   note.tick != 0 ||
			   note.key != 60 {continue}
			nd: model.Note_Detail
			has_nd := false
			if has_details {nd, has_nd = model.note_detail(p, pattern.id, note.id)}
			start_tick := clip.tick + note.tick
			start := model.frame(start_tick, tempo, rate)
			delay_ms :=
				model.track_delay_ms(p, track.id) if edited else model.note_delay_ms(p, track^, note.articulation)
			delay_frames := int(math.round(delay_ms * f64(rate) / 1000.0))
			if has_nd && nd.slide && !edited && slot.kind == "" {
				dur :=
					note.duration if note.duration > 0 else min(model.PPQ / 4, pattern.length - note.tick)
				s_end := model.frame(start_tick + dur, tempo, rate)
				append(
					&slides,
					Slide_Marker {
						sample = note.sample,
						start = start + delay_frames,
						end = max(start + delay_frames + 1, s_end + delay_frames),
						key = note.key,
						fine_pitch = nd.fine_pitch,
					},
				)
				continue
			}
			vel := f32(note.velocity) / 127
			ev_gain := [2]f32{vel, vel} if routed else bal * vel
			if has_nd && nd.pan != 0 {
				ev_gain[0] *= f32(min(1.0, 1.0 - nd.pan))
				ev_gain[1] *= f32(min(1.0, 1.0 + nd.pan))
			}
			if slot.kind == model.SOUND_KEYS {
				if keys == nil {keys = keys_bank(rate)}
				end := model.frame(clip.tick + keys_release(note, pattern.length), tempo, rate)
				events[index] = keys_event(
					keys,
					note.key,
					start + delay_frames,
					end + delay_frames,
					ev_gain,
					vel,
					track_index,
				)
				if pattern.bends != nil {
					if bend == nil {
						if len(p.clips) > model.MAX_CLIPS {return nil, "too many clips"}
						bend = place_bends(pattern.bends, clip.tick, tempo, rate)
					}
					bend_note(&events[index], bend)
				}
				index += 1
				continue
			}
			if slot.data.frames == nil {
				loaded, err := load_sample(root, note.sample, &budget, lease, &slot.generation)
				if err != "" {
					return nil, fmt.aprintf("assets/%s.wav: %s", note.sample, err)
				}
				actual_frames := len(loaded.frames) - 1
				if slot.loop_end > actual_frames {
					return nil, fmt.aprintf(
						"assets/%s.wav: sample loop exceeds frame count",
						note.sample,
					)
				}
				slot.data = loaded
				samples[note.sample] = slot
			}
			if !edited &&
			   len(p.clips) == 1 &&
			   len(pattern.notes) == 1 &&
			   clip.tick == 0 &&
			   note.tick == 0 &&
			   note.key == 60 &&
			   note.duration == 0 &&
			   pattern.length >= 8 * model.BAR {
				recording =
					model.tick_at_frame(len(slot.data.frames) - 1, tempo, slot.data.rate) ==
					pattern.length
			}
			if !enabled {continue}
			ev := one_shot(slot.data, note.key, rate, start, ev_gain)
			if has_nd && nd.fine_pitch != 0 && !edited {
				ratio := math.pow(2.0, nd.fine_pitch / 1200.0)
				ev.step = max(u64(1), u64(math.round(f64(ev.step) * ratio)))
				src_len := len(slot.data.frames) - 1
				if src_len > 0 {
					frames_out := max(1, int((u128(src_len) << 32) / u128(ev.step)))
					ev.end = start + frames_out
				}
			}
			ev.track = track_index
			ev.velocity = vel
			if edited {
				if a.rate != slot.data.rate || a.frames != len(slot.data.frames) - 1 {
					return nil, "recording rate or frame count changed"
				}
				clip_event(&ev, a, tempo, rate)
				if len(blends) > 0 {ev.window.blend = blends[clip.id]}
				// A sub-frame interval can be empty when downsampling.
				if ev.start == ev.end {continue}
			} else if note.duration > 0 {
				gate_end := model.frame(start_tick + note.duration, tempo, rate)
				if gate_end < start {
					return nil, "invalid note duration"
				}
				if slot.loop_end > 0 {
					ev.end = gate_end
					ev.loop_start = slot.loop_start
					ev.loop_end = slot.loop_end
					ev.loop_xfade = loop_xfade_frames(
						slot.data.rate,
						slot.loop_start,
						slot.loop_end,
					)
					ev.fade = min(taper_frames(rate), (ev.end - ev.start) / 2)
				} else if ev.end >= gate_end {
					ev.end = gate_end
					ev.fade = min(taper_frames(rate), (ev.end - ev.start) / 2)
				}
			}
			ev.start += delay_frames
			ev.end += delay_frames
			events[index] = ev
			index += 1
		}
		// Attach FL-style portamento slide markers to overlapping notes on the same clip & sample.
		for sm in slides {
			slot := samples[sm.sample]
			if slot.data.frames == nil {continue}
			target_step := u64(
				4294967296.0 *
					(f64(slot.data.rate) / f64(rate)) *
					math.pow(2.0, (f64(sm.key - 60) + sm.fine_pitch / 100.0) / 12.0) +
				0.5,
			)
			for ei in clip_event_start ..< index {
				ev := &events[ei]
				if raw_data(ev.source) != raw_data(slot.data.frames) {continue}
				if sm.start >= ev.end || sm.end <= ev.start {continue}
				s0 := max(0, sm.start - ev.start)
				s1 := min(ev.end - ev.start, sm.end - ev.start)
				if s1 > s0 {
					ev.slide_start = s0
					ev.slide_end = s1
					ev.slide_step = max(u64(1), target_step)
				}
			}
		}
	}

	copy(events[index:], printed[:nprints])
	index += nprints
	if len(p.freezes) != 0 {
		n, why := frozen_events(
			p,
			root,
			rate,
			dry[:],
			mask,
			routed,
			allow_stale,
			&budget,
			lease,
			&bank,
			events[index:],
		)
		if why != "" {return nil, why}
		index += n
	}
	events = events[:index]
	// Native negative track/articulation delay compensation: if any event
	// shifts before frame 0 (e.g. bar 1 beat 1), advance all tracks by the
	// exact lead so every transient aligns on the downbeat without clipping
	// pre-attack transients or requiring dummy MinusDelay plug-ins.
	lead := 0
	for &ev in events {
		if ev.start < 0 {lead = max(lead, -ev.start)}
	}
	if lead > 0 {
		for &ev in events {
			ev.start += lead
			ev.end += lead
		}
		length += lead
	}
	// Stable sort preserves clip order then note order at simultaneous onsets.
	// Assign the lowest free lane. Overflow is a compile error, never a
	// dropped live event or unbounded work in the callback.
	slice.sort_by(events, proc(a, b: Event) -> bool {return a.start < b.start})
	plan := new(Plan)
	plan.lead = lead
	plan.prints = status
	if mask == nil {
		plan.source_audible = audible
	} else {
		// Arrangement and mixer dim lanes excluded by the monitor. A
		// receiving bus can still be lit without any clips of its own.
		for e in events {plan.source_audible[e.track] = true}
	}
	plan.tracks = len(p.tracks)
	for track, i in p.tracks {
		plan.balances[i] = balance(track.gain_db, track.pan)
	}
	if routed {
		rt := new(Routing)
		if automated {rt.automation = compile_automation(p, rate)}
		rt.max_db = max_db
		rt.live_row = input + 1
		// Sample-specific mutes do not address the live input. An
		// exclusive sample solo excludes it, even on the same track.
		// A return replaces the row's post-fader output. The row can be
		// audible through a soloed child while its own clips stay silent.
		if feed != nil {
			rt.live_enabled = topo.bus_active[input]
		} else if input >= 0 && audible[input] && (mask == nil || !mask.any_solo) {
			rt.live_enabled = true
			plan.source_audible[input] = true
		}
		rt.track_count = topo.track_count
		rt.order = topo.order
		rt.edge_start = topo.edge_start
		rt.edge_len = topo.edge_len
		rt.to_master = topo.to_master
		for track, i in mix_tracks {
			rt.master_gain[i] = f32(math.pow(10.0, track.output_gain_db / 20.0))
			rt.max_gain[i] = f32(math.pow(10.0, max_db[i] / 20.0))
		}
		rt.bus_active = topo.bus_active
		if topo.edge_count > 0 {
			rt.links = make([]Route_Link, topo.edge_count)
			for i in 0 ..< topo.edge_count {
				e := topo.edges[i]
				rt.links[i] = Route_Link {
					destination = e.destination,
					gain        = f32(math.pow(10.0, e.gain_db / 20.0)),
					send        = e.send,
				}
			}
		}
		if mask != nil {
			rt.bus_active = plan.source_audible
			for u in rt.order[:rt.track_count] {
				if !rt.bus_active[u] {continue}
				begin := rt.edge_start[u]
				for edge in rt.links[begin:begin + rt.edge_len[u]] {rt.bus_active[edge.destination] = true}
			}
		}
		plan.routing = rt
	}
	plan.rate, plan.tempo_milli = rate, p.tempo_milli
	if len(tempo.points) > 0 {
		plan.tempo_points = slice.clone(tempo.points)
		plan.tempo_id = tempo_id(tempo)
	}
	if len(p.meter_points) > 0 {
		plan.meter_points = slice.clone(p.meter_points)
		plan.meter_id = meter_id(model.meter_map(p))
	}
	plan.beat_ticks, plan.bar_ticks = model.beat_ticks(p.meter), model.bar_ticks(p.meter)
	plan.length, plan.frames = length, length
	lanes := make([]int, len(events), temp)
	if source_tap != nil {
		if plan.routing == nil ||
		   !plan.routing.live_enabled {return nil, "Source track is muted or excluded from this mix"}
		source_tap^ = Plan {
			rate         = rate,
			tempo_milli  = p.tempo_milli,
			tempo_points = plan.tempo_points,
			tempo_id     = plan.tempo_id,
			meter_points = plan.meter_points,
			meter_id     = plan.meter_id,
			tracks       = plan.tracks,
			beat_ticks   = plan.beat_ticks,
			bar_ticks    = plan.bar_ticks,
		}
		// Routed events already have unity track gain. Schedule the
		// original voices in isolation, retaining exactly the lane order
		// used by a source-only print, then reuse scratch for the backing.
		rest, err := schedule_voices(source_tap, events, lanes, input)
		if err != "" {return nil, err}
		if source_tap.frames == 0 {return nil, "no unmuted audio on this source track"}
		source_tap.length = source_tap.frames
		events = events[:rest]
	}
	if _, why := schedule_voices(plan, events, lanes); why != "" {return nil, why}
	cache := Rack_Cache {
		samples = samples,
		budget  = budget,
		temp    = temp,
	}
	if why := compile_inserts(plan, p, root, events, &cache, feed); why != "" {return nil, why}
	// The project and scratch lookup table expire on return. Retain just the
	// loaded IDs and references to existing plan storage for editor waveforms.
	plan.recording = recording
	sources := make([]Plan_Source, len(p.samples))
	used := 0
	for sample in p.samples {
		if slot := samples[sample.id]; slot.data.frames != nil {
			sources[used] = {strings.clone(sample.id), slot.data, slot.generation}
			used += 1
		}
	}
	plan.sources = sources[:used]
	return plan, ""
}

// Post-fader stereo linear balance for track gain in dB and pan in [-1, 1].
balance :: proc(gain_db, pan: f64) -> [2]f32 {
	gain := math.pow(10.0, gain_db / 20)
	return linear_balance(gain, pan)
}

@(private)
loop_xfade_frames :: proc(sample_rate, loop_start, loop_end: int) -> int {
	if loop_start == 0 && loop_end == 0 {return 0}
	width := loop_end - loop_start
	return min(taper_frames(sample_rate), width / 4)
}

// All pitch conversion and sample allocation happens on the producer.
one_shot :: proc(sample: Sample, key, rate, start: int, gain: [2]f32) -> Event {
	speed := math.pow(2.0, f64(key - 60) / 12)
	step := u64(4294967296.0 * speed * f64(sample.rate) / f64(rate) + 0.5)
	extent := u64(len(sample.frames) - 1) << 32
	duration := int((extent + step - 1) / step)
	return Event {
		start = start,
		end = start + duration,
		step = step,
		gain = gain,
		velocity = 1,
		source = sample.frames,
	}
}

Keyboard :: struct {
	notes:      [128]Event,
	rate:       int,
	loop_start: int,
	loop_end:   int,
	loop_xfade: int,
}
Live_Voice :: struct {
	event:    Event,
	offset:   int,
	rate:     int,
	infinite: bool,
	released: bool,
}

prepare_keyboard :: proc(
	root, id: string,
	rate: int,
	loop_start := 0,
	loop_end := 0,
	kind := "",
) -> (
	^Keyboard,
	string,
) {
	if rate < MIN_RATE || rate > MAX_RATE {return nil, "invalid rate"}
	if kind != "" {
		// A live keyboard can audition the default instrument before there
		// is a document entity. Compiling a project still requires every ID.
		anonymous := kind == model.SOUND_KEYS && id == ""
		if !anonymous &&
		   (!model.valid_sound(kind) || !model.valid_id(id)) {return nil, "invalid sound"}
		if loop_start != 0 || loop_end != 0 {return nil, "only WAVs can loop"}
		keys := new(Keyboard)
		keys.rate = rate
		pitches: ^Keys_Bank
		if kind == model.SOUND_KEYS {pitches = keys_bank(rate)}
		for &note, key in keys.notes {
			if pitches != nil {
				note = keys_event(pitches, key, 0, rate, {1, 1}, 1, 0)
			} else {
				// A silent MIDI voice still owns its key, note-off and sustain.
				note.end = rate
			}
		}
		return keys, ""
	}
	if !model.valid_loop(loop_start, loop_end) {return nil, "invalid sample loop bounds"}
	budget := 32 << 20
	sample, err := load_sample(root, id, &budget)
	if err == WAVE_BUDGET_ERROR {return nil, "sample exceeds 32 MiB keyboard budget"}
	if err != "" {return nil, err}
	if loop_end > len(sample.frames) - 1 {return nil, "sample loop exceeds frame count"}
	keys := new(Keyboard)
	keys.rate = rate
	keys.loop_start = loop_start
	keys.loop_end = loop_end
	keys.loop_xfade = loop_xfade_frames(sample.rate, loop_start, loop_end)
	for &note, key in keys.notes {note = one_shot(sample, key, rate, 0, {1, 1})}
	return keys, ""
}

// Gain includes any velocity scaling. The separate normalized strike
// velocity shapes the Keys timbre without changing the monitor level.
trigger :: proc "contextless" (
	keys: ^Keyboard,
	key: int,
	gain: f32,
	gated := false,
	velocity: f32 = 1,
) -> Live_Voice {
	v := Live_Voice {
		event = keys.notes[key],
		rate  = keys.rate,
	}
	v.event.gain *= gain
	if v.event.source == nil {
		v.event.velocity = clamp(velocity, 0, 1)
		if gated {v.infinite, v.event.fade = true, 0}
	} else if gated && keys.loop_xfade > 0 {
		v.event.loop_start = keys.loop_start
		v.event.loop_end = keys.loop_end
		v.event.loop_xfade = keys.loop_xfade
		v.infinite = true
	}
	return v
}
