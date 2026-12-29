package midi

import "../model"
import "core:fmt"
import "core:slice"

Played_Note :: struct {
	start_frame, duration_frames: u32,
	pitch, velocity, channel:     u8, // hardware channels 0..15, typing keyboard 16
}

MAX_PLAYED_NOTES :: 32_768
MAX_PLAYED_GESTURES :: 64_000
// Include typing mirrors, the conductor and 17 name/end pairs. Even the
// longest legal delta before every message leaves the file reimportable.
#assert(2 * MAX_PLAYED_NOTES + MAX_PLAYED_GESTURES + 38 <= IMPORT_MAX_EVENTS)
#assert(7 * (2 * MAX_PLAYED_NOTES + MAX_PLAYED_GESTURES) + 1024 <= IMPORT_MAX_BYTES)

Played_Gesture :: struct {
	frame:                 u32,
	order:                 u16,
	status, first, second: u8,
}

Expression :: struct {
	gestures: []Played_Gesture,
	edges:    [][2]u16, // note-on/off ordinals within equal frames
}

// One tick per frame at 48 kHz and 120 BPM. An odd multiple of Sig's PPQ
// preserves nearest-tick rounding on reimport. The SMF SMPTE bit stays clear.
PERFORMANCE_PPQ :: 24_000

@(private)
Played_Event :: struct {
	tick, frame, order:          u32,
	lane, status, first, second: u8,
	late_attack:                 bool, // retain note-only release-before-attack ties
}

@(private)
played_before :: proc(a, b: Played_Event) -> bool {
	if a.lane != b.lane {return a.lane < b.lane}
	if a.tick != b.tick {return a.tick < b.tick}
	if a.late_attack != b.late_attack {return b.late_attack}
	if a.frame != b.frame {return a.frame < b.frame}
	return a.order < b.order
}

// Use the tempo the player will actually read from FF 51. Rounding the
// clock to integer microseconds only after computing the ticks could
// introduce drift against the WAV. The numerator fits i64 even at 192 kHz.
@(private)
played_tick :: proc(frame: u32, rate: int, us: i64) -> u32 {
	d := i64(rate) * us
	return u32((i64(frame) * 1_000_000 * PERFORMANCE_PPQ + d / 2) / d)
}

// Export an isolated performance relative to WAV frame zero, including
// any leading silence and release tail. The caller supplies a scratch arena.
// Each input lane has its own track. Preserve all attacks, including unisons.
// Preserve the input order of gestures relative to both edges of a gate.
// On lanes without expression, retain the original release-first ties. SMF
// does not identify voices; same-pitch releases pair FIFO on Sig import.
export_performance :: proc(
	notes: []Played_Note,
	frames, rate, tempo_milli: int,
	meter: model.Meter,
	expression := Expression{},
) -> (
	[]byte,
	string,
) {
	if len(notes) < 1 || len(notes) > MAX_PLAYED_NOTES {
		return nil, "performance requires 1..32768 notes"
	}
	if rate < 8000 || rate > 192000 {return nil, "performance rate must be 8000..192000 Hz"}
	if frames <= 0 ||
	   frames > rate * 600 {return nil, "performance must be 1 frame to 600 seconds"}
	if tempo_milli < 20_000 || tempo_milli > 400_000 {return nil, "tempo must be 20..400 BPM"}
	if !model.valid_meter(model.resolved_meter(meter)) {return nil, "invalid time signature"}

	used: [17]bool
	tracks := 1
	for n in notes {
		if n.channel > 16 || n.pitch > 127 || n.velocity == 0 || n.velocity > 127 {
			return nil, "invalid performance channel, pitch or velocity"
		}
		if n.start_frame >= u32(frames) {return nil, "note starts outside performance"}
		if !used[n.channel] {used[n.channel] = true; tracks += 1}
	}

	gestures := expression.gestures
	if len(gestures) > MAX_PLAYED_GESTURES ||
	   len(gestures) > 0 && len(expression.edges) != len(notes) {
		return nil, "invalid performance gesture count or note order"
	}
	expressive: [17]bool
	channel_one := 0
	for g in gestures {
		status := g.status & 0xf0
		if g.frame >= u32(frames) ||
		   g.first > 127 ||
		   g.second > 127 ||
		   !(status == 0xe0 || status == 0xb0 && g.first == 1 || status == 0xd0 && g.second == 0) {
			return nil, "invalid performance controller"
		}
		ch := g.status & 15
		// A controller can affect the whole instrument even on a channel
		// without gates. Preserve that lane. Typing also heard channel 1.
		if ch == 0 && used[16] {
			channel_one += 1
			expressive[16] = true
			if !used[0] {continue}
		}
		if !used[ch] {used[ch] = true; tracks += 1}
		expressive[ch] = true
	}
	typing := u8(0)
	if used[16] {
		for j in 0 ..< 16 {if j != 9 && !used[j] {typing = u8(j); break}}
	}
	// Typing already receives channel 1 when it is unused by hardware
	// notes or all melodic channels are occupied. Mirror only if remapped.
	mirror := typing != 0
	extra := len(gestures)
	if mirror {extra += channel_one}
	if extra > MAX_PLAYED_GESTURES {return nil, "too many performance controllers"}

	us := tempo_us(tempo_milli)
	last := max(1, played_tick(u32(frames), rate, us))
	events := make([]Played_Event, 2 * len(notes) + extra)
	defer delete(events)
	for n, i in notes {
		// Clamp before adding, including a held key with a very long gate.
		end := n.start_frame + min(n.duration_frames, u32(frames) - n.start_frame)
		// Round both boundaries independently. Keep a one-tick minimum
		// for a same-frame tap, moving inward at the very end of the WAV.
		on := min(played_tick(n.start_frame, rate, us), last - 1)
		off := max(played_tick(end, rate, us), on + 1)
		start_order, end_order := u32(i), u32(i)
		if expressive[n.channel] {
			start_order |= u32(expression.edges[i][0]) << 16
			end_order |= u32(expression.edges[i][1]) << 16
		}
		events[2 * i] = {
			on,
			n.start_frame,
			start_order,
			n.channel,
			0x90,
			n.pitch,
			n.velocity,
			!expressive[n.channel],
		}
		events[2 * i + 1] = {off, end, end_order, n.channel, 0x80, n.pitch, 0, false}
	}
	at := 2 * len(notes)
	for g, i in gestures {
		// Like an onset, a gesture just inside the WAV belongs before
		// the end marker even when both round to the same tick.
		tick := min(played_tick(g.frame, rate, us), last - 1)
		order := (u32(g.order) << 16) | u32(i)
		ch := g.status & 15
		ev := Played_Event{tick, g.frame, order, ch, g.status & 0xf0, g.first, g.second, false}
		if used[ch] {events[at] = ev; at += 1}
		if ch == 0 && used[16] && (mirror || !used[0]) {
			ev.lane = 16
			events[at] = ev
			at += 1
		}
	}
	if at != len(events) {return nil, "invalid performance event count"}
	slice.sort_by(events, played_before)

	// At most four delta bytes and three message bytes per event.
	buf := make([dynamic]byte, 0, 64 + 32 * tracks + 7 * len(events))
	defer delete(buf)
	if err := append_conductor(&buf, tracks, PERFORMANCE_PPQ, "Performance", us, meter, int(last));
	   err != "" {
		return nil, err
	}
	i := 0
	for active, lane in used {
		if !active {continue}
		body := begin_track(&buf)
		channel := u8(lane)
		name := "Typing"
		if lane == 16 {
			// Prefer an unused melodic channel. Even when all are taken
			// the named track keeps typing separate within the SMF.
			channel = typing
		} else {
			name = fmt.tprintf("MIDI %d", lane + 1)
		}
		if !append_meta(&buf, 0, 0x03, transmute([]byte)name) {
			return nil, "failed to encode track name"
		}
		prev := 0
		for i < len(events) && int(events[i].lane) == lane {
			ev := events[i]
			if !append_vlq(&buf, int(ev.tick) - prev) {return nil, "invalid performance delta"}
			append(&buf, ev.status | channel, ev.first)
			if ev.status != 0xd0 {append(&buf, ev.second)}
			prev = int(ev.tick)
			i += 1
		}
		if !end_track(&buf, body, int(last) - prev) {return nil, "invalid performance track end"}
	}
	out := make([]byte, len(buf))
	copy(out, buf[:])
	return out, ""
}
