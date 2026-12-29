// Private child mode. Only an explicitly armed instrument reaches here.
// No project requests, sockets or MCP methods can start this processor.
package main

import m "../../src/monitor"
import host "../../src/pluginhost"
import "core:os"
import "core:sync"
import "core:time"

instrument_child :: proc(args: []string) -> int {
	if len(args) != 5 && len(args) != 6 {return 2}
	if (args[1] != "clap" && args[1] != "vst3") ||
	   !os.is_absolute_path(args[2]) ||
	   len(args[3]) == 0 ||
	   len(args[3]) > 1024 ||
	   !os.is_absolute_path(args[4]) {return 2}
	state_path := args[5] if len(args) == 6 else ""
	if state_path != "" && !os.is_absolute_path(state_path) {return 2}
	region, ok := m.attach(args[0])
	if !ok {return 2}
	defer m.close(&region)
	p := region.page
	if why := stream_instrument(p, args[1], args[2], args[3], state_path, args[4]); why != "" {
		m.fail(p, why)
		return 1
	}
	sync.atomic_store(&p.phase, m.Phase.Captured if p.capture else m.Phase.Stopped)
	return 0
}

@(private)
stream_instrument :: proc(p: ^m.Page, format, path, id, state, staged: string) -> string {
	if sync.atomic_load(&p.stop) {return ""}
	meter, n_points := p.meter, p.tempo_count
	if !host.valid_song_time({meter = meter}) {return "Invalid instrument meter"}
	if sync.atomic_load(&p.phase) != .Opening ||
	   sync.atomic_load(&p.window) != .None ||
	   sync.atomic_load(&p.read) != 0 ||
	   sync.atomic_load(&p.write) != 0 ||
	   n_points < 0 ||
	   n_points > len(p.tempos) {return "Invalid instrument tempo map"}
	timeline, valid := host.instrument_clock(p.tempo_milli, p.tempos[:n_points])
	if !valid {return "Invalid instrument tempo map"}
	n_meters := p.meter_count
	if n_meters < 0 || n_meters > len(p.meters) {return "Invalid instrument meter map"}
	grid, valid_grid := host.instrument_meters(meter, p.meters[:n_meters])
	if !valid_grid {return "Invalid instrument meter map"}
	inst, reason := host.open(format, path, id, state, live = true)
	if reason != "" {return reason}
	defer host.close(inst)
	if !inst.info.has_note_input {return "This plug-in has no playable note input"}
	initial: [m.MAX_PARAMS]host.Setting
	n := p.initial_count
	if n < 0 || n > len(initial) {return "Invalid instrument parameters"}
	for v, i in p.initial[:n] {initial[i] = {v.id, v.value}}
	if why := host.prepare_live(inst, m.RATE, m.BLOCK, initial[:n]); why != "" {return why}
	if inst.latency > m.RATE * 10 {return "Instrument delay exceeds ten seconds"}
	sync.atomic_store(&p.progress, 1)
	if why := instrument_blocks(p, inst, grid, timeline); why != "" {return why}
	if !p.capture {return ""}
	count := p.final_count
	if count < 0 || count > len(initial) {return "Invalid saved instrument controls"}
	for v, i in p.final[:count] {initial[i] = {v.id, v.value}}
	return host.save_live(inst, initial[:count], staged)
}

@(private)
instrument_blocks :: proc(
	p: ^m.Page,
	inst: ^host.Instance,
	grid: host.Song_Meter,
	timeline: host.Song_Clock,
) -> string {
	keys: m.Keys
	notes: [m.MAX_NOTES]m.Note
	events: [m.MAX_LIVE_EVENTS]host.Event
	values: [m.MAX_CHANGES]m.Control
	changes: [m.MAX_CHANGES]host.Setting
	// The native processor may retain its bus pointers until deactivation.
	// The process arena outlives host.close, even when a block fails.
	silence := new([2][m.BLOCK]f32)
	samples := new([2][m.BLOCK]f32)
	input: [2][]f32
	if inst.info.has_audio_input {input = {silence[0][:], silence[1][:]}}
	output := [2][]f32{samples[0][:], samples[1][:]}
	frame := 0
	head: u32
	keys_at_head: m.Played_Keys
	lead := u32(clamp(p.lead, m.BLOCK, m.CAPACITY - m.BLOCK))
	heart := sync.atomic_load(&p.heart)
	last := time.tick_now()
	primed := false
	motion: m.Motion
	retries := 0
	for !sync.atomic_load(&p.stop) {
		// A disconnected editor must not leave a child spinning or sounding.
		if next := sync.atomic_load(&p.heart); next != heart {
			last, heart = time.tick_now(), next
			sync.atomic_add(&p.progress, 1)
		} else if time.tick_since(last) > 3 * time.Second {return "Editor disconnected"}
		depth := head - sync.atomic_load(&p.read)
		if depth > m.CAPACITY {return "Invalid instrument stream position"}
		if depth >= lead {
			if !primed {sync.atomic_store(&p.phase, .Playing); primed = true}
			// Never spin or wait inside the audio callback. Only the isolated
			// producer sleeps when it has filled the agreed playback lead.
			time.sleep(500 * time.Microsecond)
			continue
		}
		// Freeze the opening estimate for the initial fill. A slow first
		// native call must not introduce a jump between priming blocks.
		if frame == 0 || primed {
			next, ok := m.motion_at(p, head)
			if !ok {
				// A simultaneous callback publication cannot cost any
				// pending MIDI or control messages. Retry off the audio thread.
				retries += 1
				if retries > 32 {return "Invalid instrument transport"}
				time.sleep(100 * time.Microsecond)
				continue
			}
			retries = 0
			motion = next
		} else {
			motion = m.advance(motion, m.BLOCK)
		}
		count := m.notes(&keys, p, &notes)
		gestures := m.gestures(&keys)
		packet := instrument_events(notes[:count], gestures, &events)
		n := m.drain_controls(p, &values)
		for v, i in values[:n] {changes[i] = {v.id, v.value}}
		if why := instrument_spans(
			inst,
			input,
			output,
			packet,
			changes[:n],
			frame,
			timeline,
			grid,
			motion,
		); why != "" {return why}
		if frame == 0 {sync.atomic_store(&p.latency, u32(inst.latency))}
		// Capacity is a multiple of the block size. The block cannot straddle
		// the end even when a counter wraps.
		m.publish_played(p, &keys_at_head, head, notes[:count], gestures)
		at := head & (m.CAPACITY - 1)
		for &dest, i in p.samples[at:at + m.BLOCK] {
			dest = {samples[0][i], samples[1][i]}
		}
		head += m.BLOCK
		frame += m.BLOCK
		sync.atomic_store(&p.write, head)
	}
	return ""
}

// A ring packet remains 128 frames, including its single transcript.
// Split only the native calls on project discontinuities. Each note
// or controller belongs to exactly one half-open span, even at a tie.
@(private)
instrument_spans :: proc(
	inst: ^host.Instance,
	input, output: [2][]f32,
	packet: []host.Event,
	changes: []host.Setting,
	frame: int,
	timeline: host.Song_Clock,
	grid: host.Song_Meter,
	motion: m.Motion,
) -> string {
	s := motion
	first := 0
	for at := 0; at < m.BLOCK; {
		n := m.BLOCK - at
		if s.playing {
			n = host.tempo_span(timeline, s.frame, m.RATE, min(n, s.end - s.frame), grid)
		}
		if n <= 0 {return "Invalid live transport position"}
		last := first
		for last < len(packet) && packet[last].offset < at + n {
			packet[last].offset -= at
			last += 1
		}
		song := host.Song_Time {
			frame   = s.frame,
			meter   = {grid.base.numerator, grid.base.denominator},
			playing = s.playing,
		}
		if s.loop {song.cycle = {s.start, s.end}}
		source: [2][]f32
		if inst.info.has_audio_input {source = {input[0][at:at + n], input[1][at:at + n]}}
		out := [2][]f32{output[0][at:at + n], output[1][at:at + n]}
		controls := changes if at == 0 else nil
		if why := host.process_instrument(
			inst,
			source,
			out,
			packet[first:last],
			controls,
			frame + at,
			f64(timeline.base_milli) / 1000,
			song,
			timeline,
			grid,
		); why != "" {return why}
		at += n
		first = last
		s = m.advance(s, n)
	}
	return ""
}

@(private)
instrument_events :: proc(
	notes: []m.Note,
	gestures: []m.Gesture,
	events: ^[m.MAX_LIVE_EVENTS]host.Event,
) -> []host.Event {
	// Keep controller ordering at ties without inserting fake notes into
	// the performance transcript. Typing shares MIDI channel 1.
	i, j := 0, 0
	for i < len(notes) || j < len(gestures) {
		if j < len(gestures) && gestures[j].before == i {
			g := gestures[j]
			events[i + j] = {
				offset = g.offset,
				midi   = g.msg,
			}
			j += 1
		} else {
			e := notes[i]
			events[i + j] = {
				offset   = e.offset,
				note_id  = e.id,
				key      = e.pitch,
				velocity = e.velocity,
				channel  = e.channel & 15,
			}
			i += 1
		}
	}
	return events[:i + j]
}
