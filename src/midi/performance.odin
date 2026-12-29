package midi

import "../model"
import "core:fmt"
import "core:slice"

Played_Note :: struct {
	start_frame, duration_frames: u32,
	pitch, velocity, channel:     u8, // hardware channels 0..15, typing keyboard 16
}

MAX_PLAYED_NOTES :: 32768
// One tick per frame at 48 kHz and 120 BPM. An odd multiple of Sig's PPQ
// preserves nearest-tick rounding on reimport. The SMF SMPTE bit stays clear.
PERFORMANCE_PPQ :: 24_000

@(private)
Played_Event :: struct {
	tick, frame:           u32,
	order:                 u16,
	lane, pitch, velocity: u8, // zero velocity here denotes an explicit Off
}

@(private)
played_before :: proc(a, b: Played_Event) -> bool {
	if a.lane != b.lane {return a.lane < b.lane}
	if a.tick != b.tick {return a.tick < b.tick}
	if (a.velocity == 0) != (b.velocity == 0) {return a.velocity == 0}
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
// At ties release before retrigger, retaining frame then input order. SMF
// does not identify voices; same-pitch releases pair FIFO on Sig import.
export_performance :: proc(
	notes: []Played_Note,
	frames, rate, tempo_milli: int,
	meter: model.Meter,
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

	us := tempo_us(tempo_milli)
	last := max(1, played_tick(u32(frames), rate, us))
	events := make([]Played_Event, 2 * len(notes))
	defer delete(events)
	for n, i in notes {
		// Clamp before adding, including a held key with a very long gate.
		end := n.start_frame + min(n.duration_frames, u32(frames) - n.start_frame)
		// Round both boundaries independently. Keep a one-tick minimum
		// for a same-frame tap, moving inward at the very end of the WAV.
		on := min(played_tick(n.start_frame, rate, us), last - 1)
		off := max(played_tick(end, rate, us), on + 1)
		events[2 * i] = {on, n.start_frame, u16(i), n.channel, n.pitch, n.velocity}
		events[2 * i + 1] = {off, end, u16(i), n.channel, n.pitch, 0}
	}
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
			channel = 0
			for j in 0 ..< 16 {if j != 9 && !used[j] {channel = u8(j); break}}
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
			status: byte = 0x80 if ev.velocity == 0 else 0x90
			append(&buf, status | channel, ev.pitch, ev.velocity)
			prev = int(ev.tick)
			i += 1
		}
		if !end_track(&buf, body, int(last) - prev) {return nil, "invalid performance track end"}
	}
	out := make([]byte, len(buf))
	copy(out, buf[:])
	return out, ""
}
