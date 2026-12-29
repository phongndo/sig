package midi

import "../model"
import be "core:encoding/endian"
import vm "core:mem/virtual"
import "core:slice"
import "core:strings"

PPQ :: model.PPQ
MAX_EVENTS :: 262144
MAX_EXPANDED_NOTES :: MAX_EVENTS / 2
MIN_ONE_SHOT_TICKS :: 1
MAX_ONE_SHOT_TICKS :: 3840
MAX_VLQ :: 0x0FFF_FFFF // SMF 1.0 28-bit variable-length quantity maximum

@(private)
EVENT_NOTE_OFF :: u8(0)
@(private)
EVENT_NOTE_ON :: u8(1)

@(private)
Expanded_Note :: struct {
	lane:     u16, // track_index * len(p.samples) + sample_index
	key:      u8,
	velocity: u8,
	start:    int,
	end:      int,
}

@(private)
MIDI_Event :: struct {
	tick:     int,
	kind:     u8, // EVENT_NOTE_OFF < EVENT_NOTE_ON
	key:      u8,
	velocity: u8,
}

@(private)
Lane_Span :: struct {
	lane:  u16,
	start: int,
	end:   int,
}

// Encode a validated Sig project as a Standard MIDI File (SMF format 1, 960 PPQ).
//
// Contract:
// - Pure in-memory encoding with no I/O; allocates only the returned byte slice
//   from context.allocator (and nothing on error).
// - Validates the project with model.validate and requires one_shot_ticks in
//   1..3840.
// - Includes muted parts regardless of solo state. Recording clips require
//   notes_only, which excludes them and requires at least one placed note.
// - Note duration: explicit note.duration (> 0) when set, otherwise
//   min(one_shot_ticks, pattern.length - note.tick).
// - Track 0 is the conductor track: UTF-8 sequence name (project name), Set
//   Tempo (60_000_000_000 / tempo_milli rounded half-up), project time signature,
//   the full step map, then End of Track at the later of the last placed
//   pattern edge (including empty bars) and the last tempo or meter change.
// - Emits one musical track per active (arrangement track, sample) combination,
//   ordered by (track index, sample index). Use the track MIDI channel,
//   falling back to channel 1 for unassigned and legacy tracks.
// - Musical track names use "<track.name> / <sample.name>" in UTF-8, with
//   " [<track.id>/<sample.id>]" appended only when needed to resolve display-name
//   collisions, plus Instrument Name (0x04) set to sample.name.
// - Same-pitch overlaps on the same (track, sample) track are resolved
//   deterministically and counted in the returned overlap warning count:
//     1. Simultaneous same-pitch onsets are coalesced into one note keeping
//        max(velocity) and max(end); each merged duplicate adds 1 warning.
//     2. A note extending past a later onset of the same pitch is truncated to
//        that later onset's tick; each truncation adds 1 warning.
//     3. Touching notes (prev.end == next.start) are not overlaps (0 warnings).
// - At equal ticks, all Note Offs precede all Note Ons, then ascending key.
// - Bounds: at most MAX_EVENTS (262144) expanded note and controller events (131072
//   scheduled notes) and SMF 28-bit delta times (<= 268435455 ticks).
encode :: proc(
	p: ^model.Project,
	one_shot_ticks: int,
	notes_only := false,
) -> (
	[]byte,
	int,
	string,
) {
	if p == nil {
		return nil, 0, "project is nil"
	}
	if !notes_only && len(p.audio_clips) > 0 {
		return nil, 0, "MIDI cannot represent edited audio clips"
	}
	if one_shot_ticks < MIN_ONE_SHOT_TICKS || one_shot_ticks > MAX_ONE_SHOT_TICKS {
		return nil, 0, "one_shot_ticks must be 1..3840"
	}

	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)

	// Validate inside the scratch arena so validation maps never leak into
	// context.allocator.
	{
		context.allocator = temp
		if err := model.validate(p); err != "" {
			return nil, 0, err
		}
	}

	// Build O(1) lookup tables for tracks, patterns and samples.
	track_index := make(map[string]int, len(p.tracks), temp)
	for track, i in p.tracks {
		track_index[track.id] = i
	}
	pattern_index := make(map[string]int, len(p.patterns), temp)
	for pattern, i in p.patterns {
		pattern_index[pattern.id] = i
	}
	sample_index := make(map[string]int, len(p.samples), temp)
	for sample, i in p.samples {
		sample_index[sample.id] = i
	}

	// A recording has a backing note. The same pattern can also be used
	// as an ordinary sampler part, so filter by occurrence before budgeting.
	clips := p.clips
	if len(p.audio_clips) > 0 {
		parts := make([dynamic]model.Clip, 0, len(clips) - len(p.audio_clips), temp)
		for clip in clips {
			if _, audio := model.audio_clip(p, clip.id); !audio {append(&parts, clip)}
		}
		clips = parts[:]
	}

	// Bound expanded events before allocating note buffers.
	raw_notes, end_tick := 0, 0
	for clip in clips {
		pi := pattern_index[clip.pattern]
		end_tick = max(end_tick, clip.tick + p.patterns[pi].length)
		n := len(p.patterns[pi].notes)
		if n > MAX_EXPANDED_NOTES - raw_notes {
			return nil, 0, "arrangement exceeds 262144 expanded MIDI note events"
		}
		raw_notes += n
	}

	if notes_only && raw_notes == 0 {return nil, 0, "no MIDI notes to export"}

	// Expand all parts (including muted and non-solo tracks).
	notes := make([]Expanded_Note, raw_notes, temp)
	num_samples := len(p.samples)
	write_idx := 0
	for clip in clips {
		ti := track_index[clip.track]
		pattern := &p.patterns[pattern_index[clip.pattern]]
		for note in pattern.notes {
			si := sample_index[note.sample]
			dur :=
				note.duration if note.duration > 0 else min(one_shot_ticks, pattern.length - note.tick)
			start := clip.tick + note.tick
			notes[write_idx] = {
				lane     = u16(ti * num_samples + si),
				key      = u8(note.key),
				velocity = u8(note.velocity),
				start    = start,
				end      = start + dur,
			}
			write_idx += 1
		}
	}

	// Sort by (lane, key, start) so overlap resolution is linear and order-independent.
	slice.sort_by(notes, compare_expanded_note)

	overlaps := 0
	written := 0
	for note in notes {
		if written > 0 &&
		   notes[written - 1].lane == note.lane &&
		   notes[written - 1].key == note.key {
			prev := &notes[written - 1]
			if note.start == prev.start {
				overlaps += 1
				prev.velocity = max(prev.velocity, note.velocity)
				prev.end = max(prev.end, note.end)
				continue
			}
			if prev.end > note.start {
				overlaps += 1
				prev.end = note.start
			}
		}
		notes[written] = note
		written += 1
	}
	resolved := notes[:written]

	// Partition resolved notes into contiguous active (track, sample) spans.
	spans := make([dynamic]Lane_Span, 0, min(len(resolved), 64), temp)
	max_span_notes := 0
	for i := 0; i < len(resolved); {
		lane := resolved[i].lane
		j := i + 1
		for j < len(resolved) && resolved[j].lane == lane {
			j += 1
		}
		append(&spans, Lane_Span{lane = lane, start = i, end = j})
		max_span_notes = max(max_span_notes, j - i)
		i = j
	}

	streams, problem := expression_streams(
		p,
		clips,
		track_index,
		pattern_index,
		spans[:],
		MAX_EVENTS - 2 * raw_notes,
		temp,
	)
	if problem != "" {return nil, 0, problem}

	ntrks := 1 + len(spans)
	if ntrks > 0xFFFF {
		return nil, 0, "MIDI track count exceeds SMF 16-bit limit"
	}

	// Assign stable, meaningful, collision-free UTF-8 names to musical tracks.
	track_names := build_track_names(p, spans[:], temp)

	// Encode SMF into a single scratch buffer, then copy once to context.allocator.
	est_bytes :=
		64 +
		len(p.tempo_points) * 10 +
		len(p.meter_points) * 11 +
		len(p.name) +
		len(spans) * 64 +
		len(resolved) * 14
	buf := make([dynamic]byte, 0, est_bytes, temp)

	if why := append_conductor(
		&buf,
		ntrks,
		PPQ,
		p.name,
		tempo_us(p.tempo_milli),
		p.meter,
		end_tick,
		p.tempo_points,
		p.meter_points,
	); why != "" {
		return nil, 0, why
	}

	// Musical tracks: one per active (track, sample) combination.
	event_buf := make([]MIDI_Event, max_span_notes * 2, temp)
	for span, idx in spans {
		ti := int(span.lane) / num_samples
		channel := byte(model.export_channel(p.tracks[ti]) - 1)
		si := int(span.lane) % num_samples
		sample := &p.samples[si]

		body_start := begin_track(&buf)
		if !append_meta(&buf, 0, 0x03, transmute([]byte)track_names[idx]) {
			return nil, 0, "failed to encode track name"
		}
		if !append_meta(&buf, 0, 0x04, transmute([]byte)sample.name) {
			return nil, 0, "failed to encode instrument name"
		}

		lane_notes := resolved[span.start:span.end]
		ev_count := len(lane_notes) * 2
		evs := event_buf[:ev_count]
		for note, k in lane_notes {
			evs[2 * k] = {
				tick     = note.start,
				kind     = EVENT_NOTE_ON,
				key      = note.key,
				velocity = note.velocity,
			}
			evs[2 * k + 1] = {
				tick     = note.end,
				kind     = EVENT_NOTE_OFF,
				key      = note.key,
				velocity = 0,
			}
		}
		slice.sort_by(evs, compare_midi_event)

		if !write_events(&buf, evs, streams[channel][:], channel) {
			return nil, 0, "MIDI delta time exceeds SMF 28-bit limit (268435455 ticks)"
		}

		if !end_track(&buf, body_start) {
			return nil, 0, "musical track exceeds SMF chunk size limit"
		}
	}

	out := make([]byte, len(buf))
	copy(out, buf[:])
	return out, overlaps, ""
}

@(private)
compare_expanded_note :: proc(a, b: Expanded_Note) -> bool {
	if a.lane != b.lane {return a.lane < b.lane}
	if a.key != b.key {return a.key < b.key}
	return a.start < b.start
}

@(private)
compare_midi_event :: proc(a, b: MIDI_Event) -> bool {
	if a.tick != b.tick {return a.tick < b.tick}
	if a.kind != b.kind {return a.kind < b.kind}
	return a.key < b.key
}

@(private)
build_track_names :: proc(
	p: ^model.Project,
	spans: []Lane_Span,
	allocator := context.allocator,
) -> []string {
	names := make([]string, len(spans), allocator)
	if len(spans) == 0 {return names}
	num_samples := len(p.samples)
	disambiguated := make([]bool, len(spans), allocator)
	for span, i in spans {
		ti := int(span.lane) / num_samples
		si := int(span.lane) % num_samples
		names[i] = strings.concatenate({p.tracks[ti].name, " / ", p.samples[si].name}, allocator)
	}
	// Resolve any display-name collisions deterministically using unique IDs.
	counts := make(map[string]int, len(spans), allocator)
	for {
		clear(&counts)
		for name in names {
			counts[name] += 1
		}
		changed := false
		for span, i in spans {
			if counts[names[i]] > 1 && !disambiguated[i] {
				ti := int(span.lane) / num_samples
				si := int(span.lane) % num_samples
				names[i] = strings.concatenate(
					{names[i], " [", p.tracks[ti].id, "/", p.samples[si].id, "]"},
					allocator,
				)
				disambiguated[i] = true
				changed = true
			}
		}
		if !changed {break}
	}
	return names
}

@(private)
tempo_us :: proc(tempo_milli: int) -> i64 {
	return (i64(60_000_000_000) + i64(tempo_milli) / 2) / i64(tempo_milli)
}

@(private)
append_tempo :: proc(buf: ^[dynamic]byte, delta: int, us: i64) -> bool {
	payload := [3]byte{byte(us >> 16), byte(us >> 8), byte(us)}
	return append_meta(buf, delta, 0x51, payload[:])
}

// FF 58 uses a base-two exponent for the denominator. One click
// per notated beat, 24 clocks and eight 32nd notes per quarter.
@(private)
append_meter :: proc(buf: ^[dynamic]byte, delta: int, m: model.Meter) -> bool {
	power: byte
	for d := m.denominator; d > 1; d >>= 1 {power += 1}
	time_sig := [4]byte{byte(m.numerator), power, byte(96 / m.denominator), 8}
	return append_meta(buf, delta, 0x58, time_sig[:])
}

// Advance across a long rest with empty text events (at most three
// per song), leaving the final 28-bit delta for the actual event.
@(private)
conductor_delta :: proc(buf: ^[dynamic]byte, ticks: int) -> int {
	gap := ticks
	for gap > MAX_VLQ {
		if !append_meta(buf, MAX_VLQ, 0x01, nil) {return -1}
		gap -= MAX_VLQ
	}
	return gap
}

// Format 1 header and conductor for both projects and recorded performances.
@(private)
append_conductor :: proc(
	buf: ^[dynamic]byte,
	ntrks, division: int,
	name: string,
	us_per_quarter: i64,
	meter: model.Meter,
	end_tick := 0,
	points: []model.Tempo_Point = nil,
	meters: []model.Meter_Point = nil,
) -> string {
	header: [14]byte
	copy(header[0:4], "MThd")
	be.unchecked_put_u32be(header[4:8], 6)
	be.unchecked_put_u16be(header[8:10], 1)
	be.unchecked_put_u16be(header[10:12], u16(ntrks))
	be.unchecked_put_u16be(header[12:14], u16(division))
	append(buf, ..header[:])

	body_start := begin_track(buf)
	if !append_meta(buf, 0, 0x03, transmute([]byte)name) {
		return "failed to encode project name"
	}
	if !append_tempo(buf, 0, us_per_quarter) {return "failed to encode tempo"}
	if !append_meter(buf, 0, model.resolved_meter(meter)) {
		return "failed to encode time signature"
	}
	// Merge the two sorted maps. Emit tempo before meter on a shared tick,
	// matching the order at tick zero and writing zero for the second delta.
	tick, i, j := 0, 0, 0
	for i < len(points) || j < len(meters) {
		if j == len(meters) || i < len(points) && points[i].tick <= meters[j].tick {
			point := points[i]
			delta := conductor_delta(buf, point.tick - tick)
			if !append_tempo(buf, delta, tempo_us(point.tempo_milli)) {
				return "failed to encode tempo change"
			}
			tick = point.tick
			i += 1
		} else {
			point := meters[j]
			delta := conductor_delta(buf, point.tick - tick)
			if !append_meter(buf, delta, {point.numerator, point.denominator}) {
				return "failed to encode time signature change"
			}
			tick = point.tick
			j += 1
		}
	}
	gap := conductor_delta(buf, max(0, end_tick - tick))
	if !end_track(buf, body_start, gap) {
		return "conductor track exceeds SMF chunk size limit"
	}
	return ""
}

@(private)
begin_track :: proc(buf: ^[dynamic]byte) -> int {
	append(buf, 'M', 'T', 'r', 'k', 0, 0, 0, 0)
	return len(buf)
}

@(private)
end_track :: proc(buf: ^[dynamic]byte, body_start: int, delta := 0) -> bool {
	if !append_vlq(buf, delta) {return false}
	append(buf, 0xFF, 0x2F, 0x00)
	body_len := len(buf) - body_start
	if body_len < 0 || body_len > int(max(u32)) {return false}
	be.unchecked_put_u32be(buf[body_start - 4:], u32(body_len))
	return true
}

@(private)
append_meta :: proc(buf: ^[dynamic]byte, delta: int, meta_type: byte, payload: []byte) -> bool {
	if !append_vlq(buf, delta) {return false}
	append(buf, 0xFF, meta_type)
	if !append_vlq(buf, len(payload)) {return false}
	append(buf, ..payload)
	return true
}

@(private)
append_vlq :: proc(buf: ^[dynamic]byte, v: int) -> bool {
	if v < 0 || v > MAX_VLQ {return false}
	u := u32(v)
	tmp: [4]byte
	n := 1
	tmp[0] = byte(u & 0x7F)
	for u >>= 7; u > 0; u >>= 7 {
		tmp[n] = byte((u & 0x7F) | 0x80)
		n += 1
	}
	for i := n - 1; i >= 0; i -= 1 {
		append(buf, tmp[i])
	}
	return true
}
