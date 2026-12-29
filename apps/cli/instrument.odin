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
	sync.atomic_store(&p.latency, u32(max(inst.latency, 0)))
	sync.atomic_store(&p.progress, 1)
	if why := instrument_blocks(p, inst); why != "" {return why}
	if !p.capture {return ""}
	count := p.final_count
	if count < 0 || count > len(initial) {return "Invalid saved instrument controls"}
	for v, i in p.final[:count] {initial[i] = {v.id, v.value}}
	return host.save_live(inst, initial[:count], staged)
}

@(private)
instrument_blocks :: proc(p: ^m.Page, inst: ^host.Instance) -> string {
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
	tempo := f64(p.tempo_milli) / 1000
	frame := 0
	head: u32
	keys_at_head: m.Played_Keys
	lead := u32(clamp(p.lead, m.BLOCK, m.CAPACITY - m.BLOCK))
	heart := sync.atomic_load(&p.heart)
	last := time.tick_now()
	primed := false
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
		count := m.notes(&keys, p, &notes)
		gestures := m.gestures(&keys)
		packet := instrument_events(notes[:count], gestures, &events)
		n := m.drain_controls(p, &values)
		for v, i in values[:n] {changes[i] = {v.id, v.value}}
		if !host.process_live(inst, input, output, packet, changes[:n], frame, tempo) {
			return host.live_error_message(inst.live_error)
		}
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
