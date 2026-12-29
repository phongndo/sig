package pluginhost

import "../audio"
import clap "../claphost"
import "../model"

// A rehearsal consumes a private event sequence, one block at a time.
// Project notes retain their unique gate IDs throughout the pass.
@(private)
Rehearsal :: struct {
	plan:    ^audio.Plan, // nil for a pre-fader print with no backing
	length:  int,
	events:  []Event,
	next:    int,
	held:    []bool,
	overlap: bool,
	resets:  [3]u32,
}

// Always leave room for the largest control packet. Never split simultaneous
// releases and retriggers between calls into a native module.
@(private)
SCORE_PACKET :: MAX_BLOCK_EVENTS - MAX_LIVE_SETTINGS

// Filter unique patterns once, before counting linked occurrences. A project
// can contain millions of silent scheduled notes outside the requested lane.
@(private)
lane_events :: proc(
	p: ^model.Project,
	track, source: string,
	rate: int,
	length: ^int,
) -> (
	[]Event,
	string,
) {
	if p == nil || len(p.patterns) > model.MAX_ITEMS {
		return nil, "Unknown MIDI track"
	}
	ti := model.index(p.tracks, track)
	if ti < 0 {return nil, "Unknown MIDI track"}
	channel := model.export_channel(p.tracks[ti]) - 1
	if channel < 0 || channel >= 16 {return nil, "Invalid MIDI channel"}
	index := model.index(p.samples, source)
	if index < 0 ||
	   p.samples[index].kind != model.SOUND_MIDI {return nil, "Select a MIDI-only sound"}
	lane: [model.MAX_ITEMS][]model.Note
	for pattern, i in p.patterns {
		count := 0
		for note in pattern.notes {if note.sample == source {count += 1}}
		if count == 0 {continue}
		if count > MAX_NOTES {return nil, "MIDI lane exceeds 32768 notes"}
		lane[i] = make([]model.Note, count)
		at := 0
		for note in pattern.notes {
			if note.sample == source {lane[i][at] = note; at += 1}
		}
	}
	total, gestures := 0, 0
	for clip in p.clips {
		if clip.muted || clip.track != track {continue}
		pi := model.index(p.patterns, clip.pattern)
		if pi < 0 {return nil, "Unknown MIDI pattern"}
		if len(lane[pi]) == 0 {continue}
		pat := &p.patterns[pi]
		length^ = max(length^, model.frame(clip.tick + pat.length, model.clock(p), rate))
		if len(pat.expression) != 0 {
			if len(lane[pi]) != len(pat.notes) {return nil, "Use one sound per expressive pattern"}
			gestures += len(pat.expression)
			if gestures >
			   MAX_NOTES {return nil, "MIDI lane exceeds 32768 controller events including repeats"}
		}
		total += len(lane[pi])
		if total > MAX_NOTES {return nil, "MIDI lane exceeds 32768 notes including repeats"}
	}
	if total == 0 {return nil, "No unmuted notes on this MIDI lane"}
	events := make([]Event, 2 * total)
	id := 0
	for clip in p.clips {
		if clip.muted || clip.track != track {continue}
		pi := model.index(p.patterns, clip.pattern)
		for note in lane[pi] {
			start := clip.tick + note.tick
			duration := note.duration
			if duration == 0 {duration = min(model.PPQ / 4, p.patterns[pi].length - note.tick)}
			on := model.frame(start, model.clock(p), rate)
			off := model.frame(start + duration, model.clock(p), rate)
			if on < 0 ||
			   off <= on ||
			   note.key < 0 ||
			   note.key > 127 ||
			   note.velocity < 1 ||
			   note.velocity > 127 {return nil, "Invalid MIDI note"}
			events[2 * id] = {
				offset   = on,
				note_id  = id,
				key      = note.key,
				velocity = note.velocity,
				channel  = channel,
			}
			events[2 * id + 1] = {
				offset  = off,
				channel = channel,
				note_id = id,
				key     = note.key,
			}
			id += 1
		}
	}
	if why := sort_events(events); why != "" {return nil, why}
	if gestures != 0 {
		points, why := controller_points(p, track, rate, lane[:], channel, gestures)
		if why != "" {return nil, why}
		events = expressive_score(events, points)
	}
	for i in SCORE_PACKET ..< len(events) {
		if events[i].offset ==
		   events[i - SCORE_PACKET].offset {return nil, "More than 448 MIDI events at one frame"}
	}
	return events, ""
}

// Called on an already validated project, before loading third-party code.
plan_rehearsal :: proc(
	project: ^model.Project,
	root, track, source: string,
	rate: int,
	expected_meter: Maybe([2]int) = nil,
	with_mix := true,
) -> (
	^Listener,
	string,
) {
	if project == nil {return nil, "Missing project"}
	if !model.valid_clock(model.clock(project)) {return nil, "Invalid project tempo map"}
	if !model.valid_meters(model.meter_map(project)) {return nil, "Invalid project meter map"}
	if expected, ok := expected_meter.?; ok {
		meter := model.resolved_meter(project.meter)
		if meter.numerator != expected[0] ||
		   meter.denominator != expected[1] {return nil, "Project changed. Reopen Plug-ins."}
	}
	if rate < audio.MIN_RATE || rate > audio.MAX_RATE {return nil, "Invalid rehearsal sample rate"}
	q := new(Rehearsal)
	events, err := lane_events(project, track, source, rate, &q.length)
	if err != "" {return nil, err}
	if with_mix {
		plan, why := audio.plan_instrument_mix(project, root, track, rate, source)
		if why != "" {return nil, why}
		q.plan, q.length = plan, plan.length
	} else if q.length > rate * 600 {
		return nil, "MIDI lane through its last unmuted clip exceeds 10 minutes"
	}
	q.events = events
	q.held = make([]bool, len(events) / 2)
	active: [128]int
	for e in events {
		if e.midi != 0 {continue}
		if e.velocity > 0 {
			if active[e.key] > 0 {q.overlap = true}
			active[e.key] += 1
		} else {active[e.key] -= 1}
	}
	s := new(Listener)
	s.score = q
	s.clock = track_position(project, rate)
	s.clock.scheduled = true
	return s, ""
}

@(private)
check_rehearsal :: proc(q: ^Rehearsal, inst: ^Instance) -> string {
	if !inst.info.has_note_input {return "Select a playable instrument"}
	// A score names an exact channel. Do not use the keyboard fallback
	// that folds inputs outside a VST3 bus onto its first channel.
	if p := inst.vst_instance; p != nil && q.events[0].channel >= p.note_channels {
		return "Instrument does not support this track’s MIDI channel"
	}
	if p := inst.clap_instance;
	   p != nil && q.overlap && p.ports.note_dialect == clap.NOTE_DIALECT_MIDI {
		return "Overlapping pitches need an instrument with note IDs"
	}
	return ""
}

@(private)
score_packet :: proc(q: ^Rehearsal, pos, limit: int) -> (int, []Event) {
	n := limit
	if pos < q.length {n = min(n, q.length - pos)}
	events := q.events[q.next:]
	if len(events) > SCORE_PACKET {n = min(n, events[SCORE_PACKET].offset - pos)}
	count := 0
	for count < len(events) && events[count].offset < pos + n {
		events[count].offset -= pos
		count += 1
	}
	q.next += count
	return n, events[:count]
}

// Normal completion can coincide with a release exactly at EOF when delay
// and tail are zero. An explicit early stop can also leave gates open.
// Deliver matching offs on the owning thread, without publishing extra PCM.
release_rehearsal :: proc(s: ^Listener) -> string {
	if s == nil || s.score == nil || s.inst == nil {return ""}
	q := s.score
	offs: [MAX_BLOCK_EVENTS]Event
	n := 0
	for e in q.events[:q.next] {
		if e.velocity == 0 || !q.held[e.note_id] {continue}
		q.held[e.note_id] = false
		offs[n] = {
			note_id = e.note_id,
			channel = e.channel,
			key     = e.key,
		}
		n += 1
		if n == len(offs) {
			if why := send_releases(s, offs[:]); why != "" {return why}
			n = 0
		}
	}
	// Restore only controls still active at the rendered cursor. Unplayed
	// events (including a reset exactly at EOF) must not change this state.
	for msg in q.resets {
		if msg == 0 {continue}
		offs[n] = {
			midi    = msg,
			channel = int(msg & 15),
		}
		n += 1
		if n == len(offs) {
			if why := send_releases(s, offs[:]); why != "" {return why}
			n = 0
		}
	}
	q.resets = {}
	if n > 0 {return send_releases(s, offs[:n])}
	return ""
}

@(private)
send_releases :: proc(s: ^Listener, events: []Event) -> string {
	inst := s.inst
	input: [2][]f32
	if inst.info.has_audio_input {
		for ch in 0 ..< 2 {s.input[ch][0] = 0; input[ch] = s.input[ch][:1]}
	}
	out := [2][]f32{s.effect[0][:1], s.effect[1][:1]}
	song := Song_Time {
		frame = min(inst.next_frame, s.score.length),
		meter = {s.clock.meter.numerator, s.clock.meter.denominator},
	}
	if !process_live_at(
		inst,
		input,
		out,
		events,
		nil,
		inst.next_frame,
		s.clock,
		&song,
	) {return live_error_message(inst.live_error)}
	return ""
}
