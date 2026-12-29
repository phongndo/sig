package main

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import s "vendor:sdl3"

TYPING_VELOCITY :: 100

// Only notes actually sent to the instrument enter this in-memory buffer.
// A key pressed in the name editor, or outside Keys mode, is never recorded.
Take :: struct {
	notes:                    [TAKE_HITS]Hit,
	wheel:                    ^Take_Wheel, // borrowed from MIDI device on the UI thread
	count, head, last, tempo: int,
	points:                   []model.Tempo_Point, // owned by the UI alongside the MIDI wheel log
	tempo_id:                 u64,
	started:                  u64,
	running:                  bool,
	next_seq:                 u64,
	held:                     [MAX_HELD_KEYS]Held_Hit,
}
Hit :: struct {
	source:                              model.Sound_Class,
	sample:                              [64]byte,
	size, key, tick, duration, velocity: int,
	seq, started_ns, ended_ns:           u64,
	gated:                               bool,
}
Held_Hit :: struct {
	active: bool,
	code:   s.Keycode,
	index:  int,
	seq:    u64,
}

// Use the compiled tag for the common path. An empty or unplayable
// arrangement can still receive stopped takes from the keyboard.
@(private)
take_tempo_id :: proc(e: ^Editor) -> u64 {
	if e.current.plan != nil {return e.current.plan.tempo_id}
	return audio.tempo_id(model.clock(e.current.project))
}

// Copy once on the first attack under a new map. The editor may recycle
// its project arena before a delayed release or Keep take acknowledgement.
@(private)
take_start_clock :: proc(e: ^Editor, id: u64) {
	t := &e.take
	if t.tempo_id == id {return}
	points := e.current.project.tempo_points
	if len(e.midi.take_points) != len(points) {
		delete(e.midi.take_points)
		e.midi.take_points = slice.clone(points)
	} else {copy(e.midi.take_points, points)}
	t^ = {
		next_seq = t.next_seq,
		points   = e.midi.take_points,
		tempo_id = id,
	}
}

@(private)
take_release_tick :: proc(e: ^Editor) -> int {
	if e.take.tempo_id != take_tempo_id(e) {return -1}
	return model.tick_at_frame(sync.atomic_load(&e.rt.frame), model.clock(e.current.project), RATE)
}

@(private)
elapsed_ticks :: proc(started, now: u64, tempo: int) -> int {
	if now <= started || tempo <= 0 {return 0}
	ticks := i128(now - started) * i128(tempo) * model.PPQ / 60_000_000_000_000
	if ticks > i128(model.MAX_TICK) {return model.MAX_TICK + 1}
	return int(ticks)
}

// Stopped takes begin at song tick zero. For a held gate crossing a
// transport wrap, count actual elapsed samples forward from the attack.
@(private)
take_elapsed :: proc(t: ^Take, started, now: u64, origin := 0) -> int {
	if len(t.points) == 0 {return elapsed_ticks(started, now, t.tempo)}
	if now <= started {return 0}
	c := model.Clock{t.tempo, t.points}
	first := model.frame(origin, c, RATE)
	frames := int((i128(now - started) * RATE + 500_000_000) / 1_000_000_000)
	if first + frames > model.frame(model.MAX_TICK, c, RATE) {return model.MAX_TICK + 1}
	return model.tick_at_frame(first + frames, c, RATE) - origin
}

@(private = "file")
remember_hit :: proc(
	t: ^Take,
	sample: string,
	key, tick, tempo: int,
	playing: bool,
	now: u64,
	gated := false,
	velocity := TYPING_VELOCITY,
	source: model.Sound_Class = .Wave,
) -> (
	index: int,
	seq: u64,
) {
	if t.count == 0 || tempo != t.tempo || playing != t.running || (playing && tick < t.last) {
		// A pending save may still refer to the previous performance.
		// Hit IDs must survive loop wraps and transport changes.
		t^ = {
			next_seq = t.next_seq,
			points   = t.points,
			tempo_id = t.tempo_id,
			started  = now,
			tempo    = tempo,
			running  = playing,
		}
	}
	at := tick
	if !playing {
		elapsed := take_elapsed(t, t.started, now)
		if elapsed > model.MAX_TICK {
			t^ = {
				next_seq = t.next_seq,
				points   = t.points,
				tempo_id = t.tempo_id,
				started  = now,
				tempo    = tempo,
			}
			elapsed = 0
		}
		at = elapsed
	}
	index = t.head
	t.next_seq += 1
	seq = t.next_seq
	h := &t.notes[index]
	h^ = {}
	if t.wheel != nil {t.wheel.hits[index] = {}}
	h.source = source
	h.size = copy(h.sample[:], sample)
	h.key, h.tick = key, at
	h.seq, h.started_ns = seq, now
	h.gated = gated
	h.velocity = velocity
	t.last = at
	t.head = (t.head + 1) % len(t.notes)
	t.count = min(t.count + 1, len(t.notes))
	return index, seq
}

remember :: proc(
	t: ^Take,
	sample: string,
	key, tick, tempo: int,
	playing: bool,
	now: u64,
	source: model.Sound_Class = .Wave,
) {
	remember_hit(t, sample, key, tick, tempo, playing, now, source = source)
}

@(private)
finalize_held_hit :: proc(
	t: ^Take,
	held: ^Held_Hit,
	tick, tempo: int,
	playing: bool,
	now: u64,
) -> bool {
	if !held.active {return false}
	entry := held^
	held^ = {}
	if t.count == 0 || entry.index < 0 || entry.index >= len(t.notes) {return false}
	h := &t.notes[entry.index]
	if h.seq != entry.seq || !h.gated {return false}
	if w := t.wheel; w != nil {
		b := &w.hits[entry.index]
		if b.channel != 0 && w.latest[b.channel - 1] > b.first {b.last = w.next}
	}
	dur := 0
	if !t.running {
		h.ended_ns = now
		end_tick := take_elapsed(t, t.started, now)
		if end_tick > h.tick {dur = end_tick - h.tick}
	} else if tempo == t.tempo && tick >= h.tick {
		dur = tick - h.tick
		if dur == 0 && now > h.started_ns {
			dur = take_elapsed(t, h.started_ns, now, h.tick)
		}
	} else {
		// Transport wrapped, stopped (rewound to 0), or tempo changed while held.
		dur = take_elapsed(t, h.started_ns, now, h.tick)
	}
	max_dur := model.MAX_TICK - h.tick
	if max_dur < 1 {
		h.duration = 0
		h.gated = false
		return true
	}
	h.duration = clamp(dur, 1, max_dur)
	h.gated = false
	return true
}

remember_held :: proc(
	t: ^Take,
	code: s.Keycode,
	sample: string,
	key, tick, tempo: int,
	playing: bool,
	now: u64,
	velocity := TYPING_VELOCITY,
	source: model.Sound_Class = .Wave,
	wheel_log: ^Take_Wheel = nil,
	channel: u8 = 0,
	wheel: i16 = 0,
) {
	release_held_hit(t, code, tick, tempo, playing, now)
	index, seq := remember_hit(t, sample, key, tick, tempo, playing, now, true, velocity, source)
	if channel != 0 && wheel_log != nil {
		if t.wheel == nil {
			wheel_log^ = {}
			t.wheel = wheel_log
		}
		t.wheel.hits[index] = {
			channel = channel,
			initial = wheel,
			first   = t.wheel.next,
		}
	}
	free_idx := -1
	oldest_idx := 0
	for &entry, i in t.held {
		if !entry.active && free_idx < 0 {free_idx = i}
		if entry.active && (!t.held[oldest_idx].active || entry.seq < t.held[oldest_idx].seq) {
			oldest_idx = i
		}
	}
	target := free_idx
	if target < 0 {
		target = oldest_idx
		finalize_held_hit(t, &t.held[target], tick, tempo, playing, now)
	}
	t.held[target] = {
		active = true,
		code   = code,
		index  = index,
		seq    = seq,
	}
}

release_held_hit :: proc(
	t: ^Take,
	code: s.Keycode,
	tick, tempo: int,
	playing: bool,
	now: u64,
) -> bool {
	for &entry in t.held {
		if entry.active && entry.code == code {
			return finalize_held_hit(t, &entry, tick, tempo, playing, now)
		}
	}
	return false
}

release_all_held_hits :: proc(t: ^Take, tick, tempo: int, playing: bool, now: u64) {
	for &entry in t.held {
		if entry.active {
			finalize_held_hit(t, &entry, tick, tempo, playing, now)
		}
	}
}

// The default keyboard can sound and capture a take before the first
// edit. An empty ID is confined to the runtime binding and the take ring.
keyboard_source :: proc(e: ^Editor) -> model.Sample {
	if len(e.current.project.samples) ==
	   0 {return {name = "Electric keys", kind = model.SOUND_KEYS}}
	return e.current.project.samples[e.grid.row]
}

hold_notes :: proc(e: ^Editor) -> bool {
	return e.hold if keyboard_source(e).kind == "" else !e.short_keys
}

play_pitch :: proc(e: ^Editor, key: int) {
	if !e.device {notice(e, "No audio output available", true); return}
	p := e.current.project
	sample := keyboard_source(e)
	now := s.GetTicksNS()
	frame := sync.atomic_load(&e.rt.frame)
	tick := model.tick_at_frame(frame, model.clock(p), RATE)
	playing := transport_running(&e.rt)
	if err := play_key(
		&e.rt.keys,
		e.root,
		sample.id,
		key,
		sample.loop_start,
		sample.loop_end,
		sample.kind,
	); err != "" {notice(e, err, true); return}
	if e.typing {take_start_clock(e, take_tempo_id(e)); remember(&e.take, sample.id, key, tick, p.tempo_milli, playing, now, model.sound_class(sample.kind))}
}

play_typing :: proc(e: ^Editor, code: s.Keycode, key: int) -> bool {
	if !e.device {notice(e, "No audio output available", true); return false}
	p := e.current.project
	sample := keyboard_source(e)
	now := s.GetTicksNS()
	frame := sync.atomic_load(&e.rt.frame)
	tick := model.tick_at_frame(frame, model.clock(p), RATE)
	playing := transport_running(&e.rt)
	// Close any stale binding if a previous key-up for this key was dropped.
	release_key_voice(&e.rt.keys, code)
	release_held_hit(&e.take, code, take_release_tick(e), p.tempo_milli, playing, now)
	gated := hold_notes(e)
	handle, err := trigger_key(
		&e.rt.keys,
		e.root,
		sample.id,
		key,
		sample.loop_start,
		sample.loop_end,
		gated,
		sample.kind,
	)
	if err != "" {notice(e, err, true); return false}
	if gated {hold_key_voice(&e.rt.keys, code, handle)}
	if e.typing {
		take_start_clock(e, take_tempo_id(e))
		if gated {
			remember_held(
				&e.take,
				code,
				sample.id,
				key,
				tick,
				p.tempo_milli,
				playing,
				now,
				source = model.sound_class(sample.kind),
			)
		} else {
			remember(
				&e.take,
				sample.id,
				key,
				tick,
				p.tempo_milli,
				playing,
				now,
				model.sound_class(sample.kind),
			)
		}
	}
	return true
}

end_typing_note :: proc(e: ^Editor, code: s.Keycode) {
	release_key_voice(&e.rt.keys, code)
	if e.current == nil || e.current.project == nil {return}
	p := e.current.project
	now := s.GetTicksNS()
	tick := take_release_tick(e)
	playing := transport_running(&e.rt)
	release_held_hit(&e.take, code, tick, p.tempo_milli, playing, now)
}

end_typing :: proc(e: ^Editor) {
	if e.drag.action.op == .Key {e.drag = {}}
	release_all_key_voices(&e.rt.keys)
	if e.current == nil || e.current.project == nil {
		e.take.held = {}
		return
	}
	p := e.current.project
	now := s.GetTicksNS()
	tick := take_release_tick(e)
	playing := transport_running(&e.rt)
	// Losing computer keyboard focus leaves physical MIDI notes alone.
	for &held in e.take.held {
		if held.active && !midi_code(held.code) {
			finalize_held_hit(&e.take, &held, tick, p.tempo_milli, playing, now)
		}
	}
}

take_batch :: proc(
	t: ^Take,
	p: ^model.Project,
	revision, bars: int,
	notes_only := false,
) -> (
	string,
	int,
	string,
) {
	if t.count == 0 {return "", 0, "Play notes with Keys or a MIDI controller first"}
	if t.tempo != p.tempo_milli ||
	   !slice.equal(t.points, p.tempo_points) {return "", 0, "Tempo changed since this take"}
	// Hits are timed in absolute ticks. Apply the meter in force at Keep,
	// counting partial bars and limiting held tails to the selected window.
	grid := model.meter_map(p)
	if t.last >= model.MAX_TICK {return "", 0, "Take starts outside the timeline"}
	last := model.bar_at(grid, t.last)
	first := model.bar_number(grid, max(1, last.number + 1 - bars))
	start := first.start
	through := t.last
	for i in 0 ..< t.count {
		h := &t.notes[(t.head - t.count + len(t.notes) + i) % len(t.notes)]
		if h.tick >= start {through = max(through, h.tick + h.duration - 1)}
	}
	end := model.bar_at(grid, min(through, model.MAX_TICK - 1))
	extent := min(bars, end.number - first.number + 1)
	tail := model.bar_number(grid, first.number + extent - 1)
	pattern_length := min(tail.end, model.MAX_TICK) - start
	resize := pattern_length != extent * model.bar_ticks(p.meter)
	// Keys and WAVs need different trims. Give each moving pitch wheel
	// its own aligned Keys lane so it cannot retune any other part.
	plan, why := take_wheels(t, p, start, pattern_length, notes_only)
	if why != "" {return "", 0, why}
	patterns: [18]string
	b := strings.builder_make(context.temp_allocator)
	kept, setup := 0, 0
	keys := ""
	for i in 0 ..< t.count {
		h := &t.notes[(t.head - t.count + len(t.notes) + i) % len(t.notes)]
		if h.tick < start {continue}
		group := max(int(h.source != .Wave), plan.groups[i])
		if patterns[group] == "" {
			if kept > 0 {strings.write_byte(&b, ',')}
			setup += 4 + int(plan.channels[group] != 0) + int(resize)
			patterns[group] = take_lane(
				&b,
				p,
				revision,
				start,
				extent,
				pattern_length if resize else 0,
				group,
				plan.channels[group],
			)
		}
		pat := patterns[group]
		id := string(h.sample[:h.size])
		if id == "" && h.source == .Keys {
			if keys == "" {
				for sample in p.samples {
					if sample.kind == model.SOUND_KEYS {keys = sample.id; break}
				}
				if keys == "" {
					setup += 1
					keys = fresh_id(p.samples, "keys", revision)
					strings.write_byte(&b, ',')
					strings.write_string(
						&b,
						sound_command(keys, "Electric keys", model.SOUND_KEYS),
					)
				}
			}
			id = keys
		} else {
			row := model.index(p.samples, id)
			if row < 0 {return "", 0, "A sound from this take is missing"}
			if model.sound_class(p.samples[row].kind) != h.source {
				return "", 0, "A sound from this take has changed"
			}
		}
		rel_tick := h.tick - start
		// IDs are validated by the document. Match the live velocity and trim.
		strings.write_byte(&b, ',')
		dur := min(h.duration, pattern_length - rel_tick)
		velocity := h.velocity if h.velocity > 0 else 100
		if dur > 0 {
			strings.write_string(&b, encode(struct {
					op, id, pattern, sample:       string,
					tick, key, velocity, duration: int,
				} {
					"note.insert",
					fmt.tprintf("n%d", kept),
					pat,
					id,
					rel_tick,
					h.key,
					velocity,
					dur,
				}))
		} else {
			strings.write_string(&b, encode(struct {
					op, id, pattern, sample: string,
					tick, key, velocity:     int,
				}{"note.insert", fmt.tprintf("n%d", kept), pat, id, rel_tick, h.key, velocity}))
		}
		kept += 1
	}
	// The shared apply limit (session.MAX_COMMANDS) includes setup and notes.
	if setup + kept + len(plan.points) >
	   4096 {return "", 0, "Too many wheel movements for one edit · Keep fewer bars"}
	for point, i in plan.points {
		strings.write_byte(&b, ',')
		strings.write_string(&b, encode(struct {
				op, pattern, id, kind, phase: string,
				tick, value:                  int,
			} {
				"expression.insert",
				patterns[point.group],
				fmt.tprintf("b%d", i),
				"bend",
				"before",
				point.tick,
				8192 + int(point.value),
			}))
	}
	return strings.to_string(b), kept, ""
}

@(private)
take_lane :: proc(
	b: ^strings.Builder,
	p: ^model.Project,
	revision, start, bars, resize_to: int,
	group, channel: int,
) -> string {
	instrument := group != 0
	prefix := "keys-take" if instrument else "take"
	if group >= 2 {prefix = fmt.tprintf("keys-bend-%d", group)}
	lane := fresh_id(p.tracks, prefix, revision)
	pat := fresh_id(p.patterns, prefix, revision)
	clip := fresh_id(p.clips, prefix, revision)
	title := fmt.tprintf("Keys %d" if instrument else "Take %d", revision + 1)
	if group >= 2 {title = fmt.tprintf("Keys %d · Ch %d", revision + 1, channel)}
	strings.write_string(b, fmt.tprint(encode(struct {
				op, id, name: string,
			}{"track.create", lane, title}), encode(struct {
				op, track:    string,
				gain_db, pan: f64,
			}{"mixer.set", lane, 0 if instrument else -10, 0}), encode(struct {
				op, id, name: string,
				bars:         int,
			}{"pattern.create", pat, title, bars}), sep = ","))
	if resize_to > 0 {
		strings.write_byte(b, ',')
		strings.write_string(b, encode(struct {
				op, id: string,
				length: int,
			}{"pattern.resize", pat, resize_to}))
	}
	strings.write_byte(b, ',')
	strings.write_string(b, encode(struct {
			op, id, pattern, track: string,
			tick:                   int,
		}{"clip.insert", clip, pat, lane, start}))
	if channel != 0 {
		strings.write_byte(b, ',')
		strings.write_string(b, encode(struct {
				op, id:  string,
				channel: int,
			}{"track.midi_channel", lane, channel}))
	}
	return pat
}

keep_take :: proc(e: ^Editor) {
	if e.midi.input.active {drain_midi(e)}
	// Close gates only in the submitted copy. A failed save must leave
	// live notes paired with their releases, including the sustain pedal.
	draft := new(Take, context.temp_allocator)
	draft^ = e.take
	if e.take.wheel != nil {
		draft.wheel = new(Take_Wheel, context.temp_allocator)
		draft.wheel^ = e.take.wheel^
	}
	p := e.current.project
	now := s.GetTicksNS()
	tick := take_release_tick(e)
	playing := transport_running(&e.rt)
	release_all_held_hits(draft, tick, p.tempo_milli, playing, now)
	rev := e.current.revision
	bars := 1 << uint(e.take_size)
	w := draft.wheel
	notes_only :=
		w != nil &&
		w.warned != 0 &&
		w.warned == draft.next_seq &&
		w.warned_bars == bars &&
		now - w.warned_at <= 5_000_000_000
	if notes_only {e.take.wheel.warned = 0}
	commands, count, err := take_batch(draft, e.current.project, rev, bars, notes_only)
	if err != "" {
		if err == TAKE_WHEEL_GAP {
			e.take.wheel.warned = draft.next_seq
			e.take.wheel.warned_bars = bars
			e.take.wheel.warned_at = now
		}
		notice(e, err, true)
		return
	}
	through := draft.next_seq
	if !edit(e, commands) {return}
	if edit_busy(e) {
		e.writes.feedback.take_through = through
	} else {
		take_saved(&e.take, through)
	}
	if notes_only {
		on_edited(e, count, proc(e: ^Editor, count: int) {
			take_done(e, count)
			notice(e, fmt.tprintf("Kept %d notes without wheel · Undo to remove", count))
		})
	} else {
		on_edited(e, count, take_done)
	}
}

// Discard only the saved prefix. Keep the ring indices of any newer
// MIDI/keyboard gates so a later release still reaches the right note.
@(private)
take_saved :: proc(t: ^Take, through: u64) {
	if through > t.next_seq {return}
	for &held in t.held {
		if held.active && held.seq <= through {held = {}}
	}
	newer := t.next_seq - through
	if newer >= u64(t.count) {return}
	t.count = int(newer)
	if t.count == 0 {
		t^ = {
			next_seq = t.next_seq,
		}
		return
	}
	// A stopped performance starts at its first remaining hit, just as
	// if the write completed immediately. Playing notes use song ticks.
	if !t.running {
		first := t.head - t.count + len(t.notes)
		t.started = t.notes[first % len(t.notes)].started_ns
		for i in 0 ..< t.count {
			h := &t.notes[(first + i) % len(t.notes)]
			h.tick = take_elapsed(t, t.started, h.started_ns)
			if len(t.points) > 0 && h.ended_ns > 0 {
				h.duration = clamp(
					take_elapsed(t, t.started, h.ended_ns) - h.tick,
					1,
					model.MAX_TICK - h.tick,
				)
			}
			t.last = h.tick
		}
	}
}

@(private)
take_done :: proc(e: ^Editor, count: int) {
	select_clip(e, len(e.current.project.clips) - 1)
	reveal_track(e, len(e.current.project.tracks) - 1)
	timeline_to(e, e.grid.clip.tick / bar_ticks(e) * bar_ticks(e))
	e.view = .Roll
	notice(e, fmt.tprintf("Kept %d notes   ·   Undo to remove", count))
}

typing_controls :: proc(c: ^Canvas, e: ^Editor, a: ^Action, y: int) {
	fill(c, {0, 0, c.w, c.h}, c.theme.strip)
	if c.h < 48 || c.w < 145 {return}
	margin := clamp(c.w / 26, 6, 14)
	h := clamp((c.h - 12) / 2, 18, 28)
	top := clamp(y + 6, 2, c.h - 2 * h - 6)
	left := min((c.w - 2 * margin - 6) * 43 / 100, c.w - 2 * margin - 96)
	right := margin + left + 6
	width := c.w - margin - right
	if sound_button(c, {margin, top, left, h}, .Piano, "Keys", true, e.typing) {a^ = {
			op = .Typing,
		}}
	fill(c, {right, top, width, h}, c.theme.panel)
	if tool(c, {right, top, 24, h}, .Minus, false, e.octave > KEY_OCTAVE_MIN) {a^ = {
			op    = .KeyRange,
			delta = -1,
		}}
	label(
		c,
		{right + 24, top, width - 48, h},
		key_name((e.octave + 1) * 12),
		c.theme.fg,
		.Caption,
		true,
	)
	if tool(c, {right + width - 24, top, 24, h}, .Plus, false, e.octave < KEY_OCTAVE_MAX) {a^ = {
			op    = .KeyRange,
			delta = 1,
		}}
	row := top + h + 4
	length := Box{margin, row, left, h}
	fill(c, length, c.theme.hover if over(c, length) else c.theme.panel)
	titles := [3]string{"1 bar", "2 bars", "4 bars"}
	label(c, {margin + 3, row, left - 20, h}, titles[e.take_size], c.theme.dim, .Caption, true)
	icon(c, {margin + left - 21, row, 20, h}, .Down, c.theme.dim)
	if over(c, length) {a^ = {
			op = .TakeSize,
		}}
	keep := Box{right, row, width, h}
	on := e.take.count > 0
	fill(c, keep, (c.theme.fg if over(c, keep) else c.theme.accent) if on else c.theme.rule)
	label(c, keep, "Keep take", c.theme.ink if on else c.theme.dim, .Bold, true)
	if on && over(c, keep) {a^ = {
			op = .Keep,
		}}
}
