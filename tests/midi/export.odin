package midi_tests

import "../../src/midi"
import "../../src/model"
import be "core:encoding/endian"
import "core:fmt"
import vm "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

// Independent Standard MIDI File (SMF 1.0) parser for verification.
SMF_Event_Kind :: enum {
	Note_Off,
	Note_On,
	Meta_Track_Name,
	Meta_Instrument_Name,
	Meta_Tempo,
	Meta_Time_Sig,
	Meta_Rest,
	Meta_End_Of_Track,
}

SMF_Event :: struct {
	tick:     int,
	delta:    int,
	kind:     SMF_Event_Kind,
	channel:  u8,
	key:      u8,
	velocity: u8,
	text:     string,
	tempo_us: u32,
	time_sig: [4]u8,
}

SMF_Track :: struct {
	name:       string,
	instrument: string,
	events:     []SMF_Event,
	byte_len:   u32,
}

SMF_File :: struct {
	format:   u16,
	ntrks:    u16,
	division: u16,
	tracks:   []SMF_Track,
}

SMF_Note :: struct {
	start:    int,
	end:      int,
	key:      u8,
	velocity: u8,
}

read_vlq :: proc(data: []byte, pos: ^int) -> (val: int, ok: bool) {
	v: u32 = 0
	for i in 0 ..< 4 {
		if pos^ >= len(data) {return 0, false}
		b := data[pos^]
		pos^ += 1
		v = (v << 7) | u32(b & 0x7F)
		if (b & 0x80) == 0 {
			return int(v), true
		}
		if i == 3 {
			// More than 4 bytes violates SMF 1.0 28-bit VLQ limit.
			return 0, false
		}
	}
	return 0, false
}

parse_smf :: proc(data: []byte, allocator := context.allocator) -> (smf: SMF_File, err: string) {
	if len(data) < 14 {return {}, "truncated MThd header"}
	if string(data[0:4]) != "MThd" {return {}, "missing MThd magic"}
	hdr_len := be.unchecked_get_u32be(data[4:8])
	if hdr_len != 6 {return {}, "unexpected MThd length"}
	smf.format = be.unchecked_get_u16be(data[8:10])
	smf.ntrks = be.unchecked_get_u16be(data[10:12])
	smf.division = be.unchecked_get_u16be(data[12:14])
	if (smf.division & 0x8000) != 0 {return {}, "unexpected SMPTE division"}

	tracks := make([]SMF_Track, int(smf.ntrks), allocator)
	pos := 14
	for ti in 0 ..< int(smf.ntrks) {
		if pos + 8 > len(data) {return {}, "truncated MTrk header"}
		if string(data[pos:pos + 4]) != "MTrk" {return {}, "missing MTrk magic"}
		trk_len := be.unchecked_get_u32be(data[pos + 4:pos + 8])
		pos += 8
		if pos + int(trk_len) > len(data) {return {}, "truncated MTrk body"}
		body := data[pos:pos + int(trk_len)]
		pos += int(trk_len)

		events := make([dynamic]SMF_Event, 0, 16, allocator)
		tpos := 0
		tick := 0
		saw_eot := false
		for tpos < len(body) {
			if saw_eot {return {}, "events after End of Track"}
			delta, ok := read_vlq(body, &tpos)
			if !ok {return {}, "invalid delta-time VLQ"}
			tick += delta
			if tpos >= len(body) {return {}, "truncated event status"}
			status := body[tpos]
			tpos += 1
			if status == 0xFF {
				if tpos >= len(body) {return {}, "truncated meta type"}
				meta_type := body[tpos]
				tpos += 1
				mlen, mok := read_vlq(body, &tpos)
				if !mok || tpos + mlen > len(body) {return {}, "truncated meta payload"}
				payload := body[tpos:tpos + mlen]
				tpos += mlen
				switch meta_type {
				case 0x01:
					if ti != 0 || mlen != 0 || delta != midi.MAX_VLQ {
						return {}, "expected empty conductor text spanning a long rest"
					}
					append(&events, SMF_Event{tick = tick, delta = delta, kind = .Meta_Rest})
				case 0x03:
					text := string(payload)
					if !utf8.valid_string(text) {return {}, "invalid UTF-8 track name"}
					tracks[ti].name = text
					append(
						&events,
						SMF_Event {
							tick = tick,
							delta = delta,
							kind = .Meta_Track_Name,
							text = text,
						},
					)
				case 0x04:
					text := string(payload)
					if !utf8.valid_string(text) {return {}, "invalid UTF-8 instrument name"}
					tracks[ti].instrument = text
					append(
						&events,
						SMF_Event {
							tick = tick,
							delta = delta,
							kind = .Meta_Instrument_Name,
							text = text,
						},
					)
				case 0x51:
					if mlen != 3 {return {}, "tempo meta length != 3"}
					us := u32(payload[0]) << 16 | u32(payload[1]) << 8 | u32(payload[2])
					append(
						&events,
						SMF_Event{tick = tick, delta = delta, kind = .Meta_Tempo, tempo_us = us},
					)
				case 0x58:
					if mlen != 4 {return {}, "time signature meta length != 4"}
					ts := [4]u8{payload[0], payload[1], payload[2], payload[3]}
					append(
						&events,
						SMF_Event {
							tick = tick,
							delta = delta,
							kind = .Meta_Time_Sig,
							time_sig = ts,
						},
					)
				case 0x2F:
					if mlen != 0 {return {}, "end of track meta length != 0"}
					saw_eot = true
					append(
						&events,
						SMF_Event{tick = tick, delta = delta, kind = .Meta_End_Of_Track},
					)
				case:
					return {}, "unexpected meta event type"
				}
			} else if (status & 0xF0) == 0x80 || (status & 0xF0) == 0x90 {
				if tpos + 2 > len(body) {return {}, "truncated channel event"}
				key := body[tpos]
				vel := body[tpos + 1]
				tpos += 2
				if key > 127 || vel > 127 {return {}, "MIDI data byte exceeds 127"}
				kind: SMF_Event_Kind = .Note_On if (status & 0xF0) == 0x90 else .Note_Off
				append(
					&events,
					SMF_Event {
						tick = tick,
						delta = delta,
						kind = kind,
						channel = status & 0x0F,
						key = key,
						velocity = vel,
					},
				)
			} else {
				return {}, "unexpected status byte or running status"
			}
		}
		if !saw_eot {return {}, "missing End of Track"}
		tracks[ti].events = events[:]
		tracks[ti].byte_len = trk_len
	}
	if pos != len(data) {return {}, "trailing bytes after final MTrk"}
	smf.tracks = tracks
	return smf, ""
}

// Reconstruct notes from a musical track and strictly verify MIDI invariants:
// no overlapping active same-pitch notes, no dangling notes, positive duration,
// and Note Off ordered before Note On at ties.
extract_notes :: proc(
	track: SMF_Track,
	allocator := context.allocator,
) -> (
	notes: []SMF_Note,
	err: string,
) {
	active: [128]bool
	start_tick: [128]int
	start_vel: [128]u8
	out := make([dynamic]SMF_Note, 0, len(track.events) / 2, allocator)
	last_tick := -1
	saw_on_at_tick := false
	for ev in track.events {
		if ev.kind != .Note_On && ev.kind != .Note_Off {continue}
		if ev.channel != 0 {return nil, "expected channel 0"}
		if ev.tick < last_tick {return nil, "non-monotonic event tick"}
		if ev.tick != last_tick {
			last_tick = ev.tick
			saw_on_at_tick = false
		}
		if ev.kind == .Note_Off {
			if saw_on_at_tick {return nil, "Note Off appeared after Note On at same tick"}
			if ev.velocity != 0 {return nil, "expected Note Off velocity 0"}
			if !active[ev.key] {return nil, "Note Off without active Note On"}
			if ev.tick <= start_tick[ev.key] {return nil, "non-positive note duration"}
			append(
				&out,
				SMF_Note {
					start = start_tick[ev.key],
					end = ev.tick,
					key = ev.key,
					velocity = start_vel[ev.key],
				},
			)
			active[ev.key] = false
		} else {
			if ev.velocity == 0 {return nil, "Note On velocity must be 1..127"}
			if active[ev.key] {return nil, "overlapping active Note On for same pitch"}
			active[ev.key] = true
			start_tick[ev.key] = ev.tick
			start_vel[ev.key] = ev.velocity
			saw_on_at_tick = true
		}
	}
	for k in 0 ..< 128 {
		if active[k] {return nil, "dangling Note On at End of Track"}
	}
	return out[:], ""
}

base_project :: proc(allocator := context.allocator) -> model.Project {
	tracks := make([]model.Track, 1, allocator)
	tracks[0] = {
		id   = "t1",
		name = "Keys",
	}
	samples := make([]model.Sample, 1, allocator)
	samples[0] = {
		id   = "s1",
		name = "Piano",
	}
	notes := make([]model.Note, 1, allocator)
	notes[0] = {
		id       = "n1",
		sample   = "s1",
		tick     = 0,
		key      = 60,
		velocity = 100,
		duration = 0,
	}
	patterns := make([]model.Pattern, 1, allocator)
	patterns[0] = {
		id     = "p1",
		name   = "Main",
		length = model.BAR,
		notes  = notes,
	}
	clips := make([]model.Clip, 1, allocator)
	clips[0] = {
		id      = "c1",
		track   = "t1",
		pattern = "p1",
		tick    = 0,
	}
	return {
		name = "Afterglow",
		tempo_milli = 120_000,
		tracks = tracks,
		samples = samples,
		patterns = patterns,
		clips = clips,
	}
}

@(test)
notes_only_filters_occurrences :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// An ordinary C4 one-shot must survive even when the same pattern
	// also backs a recording. Muting either part has no effect on export.
	p := base_project()
	p.clips[0].muted = true
	expected, _, why := midi.encode(&p, 100)
	if !testing.expect_value(t, why, "") {return}
	recording := p.clips[0]
	recording.id = "rec"
	recording.tick = model.BAR
	audio, ok := model.initial_audio_clip(recording, p.patterns[0], p.tempo_milli, 48000, 96000)
	if !testing.expect(t, ok) {return}
	p.audio_clips = []model.Audio_Clip{audio}
	p.clips = []model.Clip{recording, p.clips[0]}
	for muted in ([2]bool{true, false}) {
		p.clips[0].muted = muted
		raw, overlaps, err := midi.encode(&p, 100, true)
		testing.expect_value(t, err, "")
		testing.expect_value(t, overlaps, 0)
		testing.expect(t, slice.equal(raw, expected))
	}
	// Skipping is never permission to bypass validation.
	p.audio_clips[0].start_frame = -1
	bad, _, issue := midi.encode(&p, 100, true)
	testing.expect(t, bad == nil && issue != "")
}

@(test)
project_meter_conductor :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := base_project()
	// The independent SMF parser checks the exponent, clocks per click
	// and 32nds per quarter directly, before exercising the Sig decoder.
	for tc in ([]struct {
			meter:   model.Meter,
			payload: [4]u8,
		}{{{8, 2}, {8, 1, 48, 8}}, {{3, 4}, {3, 2, 24, 8}}, {{16, 4}, {16, 2, 24, 8}}, {{7, 8}, {7, 3, 12, 8}}, {{1, 16}, {1, 4, 6, 8}}, {{16, 16}, {16, 4, 6, 8}}}) {
		p.meter = tc.meter
		b, _, why := midi.encode(&p, 240)
		if !testing.expect_value(t, why, "") {return}
		smf, err := parse_smf(b)
		if !testing.expect_value(t, err, "") {return}
		if !testing.expect_value(t, len(smf.tracks[0].events), 4) {return}
		sig := smf.tracks[0].events[2]
		testing.expect_value(t, sig.kind, SMF_Event_Kind.Meta_Time_Sig)
		testing.expect_value(t, sig.tick, 0)
		testing.expect_value(t, sig.time_sig, tc.payload)
		song, issue := midi.decode(b)
		testing.expect_value(t, issue, "")
		testing.expect_value(t, song.meter, tc.meter)
	}
	for meter in ([]model.Meter{{3, 0}, {0, 4}, {9, 2}, {3, 3}, {17, 4}}) {
		p.meter = meter
		b, _, why := midi.encode(&p, 240)
		testing.expect(t, b == nil && why != "")
	}
}

@(test)
empty_and_tempo_track :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	empty := model.Project {
		name        = "Quiet Sketch",
		tempo_milli = 120_000,
	}
	raw, overlaps, err := midi.encode(&empty, 240)
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(t, overlaps, 0)
	smf, perr := parse_smf(raw)
	if !testing.expect_value(t, perr, "") {return}
	testing.expect_value(t, smf.format, u16(1))
	testing.expect_value(t, smf.ntrks, u16(1))
	testing.expect_value(t, smf.division, u16(960))
	testing.expect_value(t, smf.tracks[0].name, "Quiet Sketch")
	if !testing.expect_value(t, len(smf.tracks[0].events), 4) {return}
	testing.expect_value(t, smf.tracks[0].events[0].kind, SMF_Event_Kind.Meta_Track_Name)
	testing.expect_value(t, smf.tracks[0].events[1].kind, SMF_Event_Kind.Meta_Tempo)
	testing.expect_value(t, smf.tracks[0].events[1].tempo_us, u32(500_000))
	testing.expect_value(t, smf.tracks[0].events[2].kind, SMF_Event_Kind.Meta_Time_Sig)
	testing.expect_value(t, smf.tracks[0].events[2].time_sig, [4]u8{4, 2, 24, 8})
	testing.expect_value(t, smf.tracks[0].events[3].kind, SMF_Event_Kind.Meta_End_Of_Track)

	// Clips referencing empty patterns still emit only the conductor track.
	no_notes := base_project()
	no_notes.patterns = []model.Pattern{{id = "p1", name = "Empty", length = model.BAR}}
	raw2, ov2, err2 := midi.encode(&no_notes, 480)
	if !testing.expect_value(t, err2, "") {return}
	testing.expect_value(t, ov2, 0)
	smf2, perr2 := parse_smf(raw2)
	if !testing.expect_value(t, perr2, "") {return}
	testing.expect_value(t, smf2.ntrks, u16(1))

	// Tempo boundaries and half-up rounding.
	Tempo_Case :: struct {
		tempo_milli: int,
		want_us:     u32,
	}
	cases := []Tempo_Case {
		{20_000, 3_000_000},
		{400_000, 150_000},
		{120_000, 500_000},
		{108_000, 555_556},
		{137_991, 434_811},
	}
	for tc in cases {
		p := empty
		p.tempo_milli = tc.tempo_milli
		bytes, _, e := midi.encode(&p, 240)
		if !testing.expect_value(t, e, "") {return}
		parsed, pe := parse_smf(bytes)
		if !testing.expect_value(t, pe, "") {return}
		testing.expect_value(t, parsed.tracks[0].events[1].tempo_us, tc.want_us)
	}
}

@(test)
one_shot_and_explicit_durations :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p := base_project()
	p.patterns = []model.Pattern {
		{
			id     = "p1",
			name   = "GateAndShot",
			length = 1000,
			notes  = []model.Note {
				// One-shot well inside pattern -> uses one_shot_ticks (300).
				{id = "a", sample = "s1", tick = 100, key = 60, velocity = 90, duration = 0},
				// One-shot near pattern end -> clipped to 1000 - 850 = 150.
				{id = "b", sample = "s1", tick = 850, key = 62, velocity = 95, duration = 0},
				// One-shot on final tick -> clipped to 1 tick.
				{id = "c", sample = "s1", tick = 999, key = 64, velocity = 100, duration = 0},
				// Explicit duration shorter than one_shot_ticks.
				{id = "d", sample = "s1", tick = 200, key = 65, velocity = 105, duration = 50},
				// Explicit duration longer than one_shot_ticks, reaching pattern end.
				{id = "e", sample = "s1", tick = 200, key = 67, velocity = 110, duration = 800},
			},
		},
	}
	p.clips = []model.Clip{{id = "c1", track = "t1", pattern = "p1", tick = 960}}

	raw, overlaps, err := midi.encode(&p, 300)
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(t, overlaps, 0)
	smf, perr := parse_smf(raw)
	if !testing.expect_value(t, perr, "") {return}
	if !testing.expect_value(t, len(smf.tracks), 2) {return}
	notes, nerr := extract_notes(smf.tracks[1])
	if !testing.expect_value(t, nerr, "") {return}
	if !testing.expect_value(t, len(notes), 5) {return}

	// Verify each pitch's exact [start, end) range.
	by_key: map[u8]SMF_Note
	for n in notes {by_key[n.key] = n}
	testing.expect_value(
		t,
		by_key[60],
		SMF_Note{start = 1060, end = 1360, key = 60, velocity = 90},
	)
	testing.expect_value(
		t,
		by_key[62],
		SMF_Note{start = 1810, end = 1960, key = 62, velocity = 95},
	)
	testing.expect_value(
		t,
		by_key[64],
		SMF_Note{start = 1959, end = 1960, key = 64, velocity = 100},
	)
	testing.expect_value(
		t,
		by_key[65],
		SMF_Note{start = 1160, end = 1210, key = 65, velocity = 105},
	)
	testing.expect_value(
		t,
		by_key[67],
		SMF_Note{start = 1160, end = 1960, key = 67, velocity = 110},
	)

	// Test one_shot_ticks boundary values 1 and 3840, plus extreme key/velocity (0/127, 1/127).
	p_edge := base_project()
	p_edge.patterns = []model.Pattern {
		{
			id = "p1",
			name = "Edge",
			length = 5000,
			notes = []model.Note {
				{id = "n1", sample = "s1", tick = 0, key = 0, velocity = 1},
				{id = "n2", sample = "s1", tick = 0, key = 127, velocity = 127},
			},
		},
	}
	b_min, _, e_min := midi.encode(&p_edge, 1)
	if !testing.expect_value(t, e_min, "") {return}
	s_min, _ := parse_smf(b_min)
	n_min, _ := extract_notes(s_min.tracks[1])
	if !testing.expect_value(t, len(n_min), 2) {return}
	testing.expect_value(t, n_min[0], SMF_Note{0, 1, 0, 1})
	testing.expect_value(t, n_min[1], SMF_Note{0, 1, 127, 127})

	b_max, _, e_max := midi.encode(&p_edge, 3840)
	if !testing.expect_value(t, e_max, "") {return}
	s_max, _ := parse_smf(b_max)
	n_max, _ := extract_notes(s_max.tracks[1])
	testing.expect_value(t, n_max[0].end - n_max[0].start, 3840)

	// Long track + sample names (> 127 bytes combined) exercise 2-byte meta payload VLQ.
	long_track := strings.repeat("é", 60) // 120 bytes UTF-8
	long_sample := strings.repeat("ö", 60) // 120 bytes UTF-8
	p_long_name := base_project()
	p_long_name.tracks[0].name = long_track
	p_long_name.samples[0].name = long_sample
	b_ln, _, e_ln := midi.encode(&p_long_name, 240)
	if !testing.expect_value(t, e_ln, "") {return}
	s_ln, pe_ln := parse_smf(b_ln)
	if !testing.expect_value(t, pe_ln, "") {return}
	want_name := strings.concatenate({long_track, " / ", long_sample})
	testing.expect(t, len(want_name) > 200)
	testing.expect_value(t, s_ln.tracks[1].name, want_name)
	testing.expect_value(t, s_ln.tracks[1].instrument, long_sample)
}

@(test)
track_sample_splitting_muted_and_utf8_names :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p := model.Project {
		name        = "Über-Stück 🎹",
		tempo_milli = 108_000,
		tracks      = []model.Track {
			{id = "kit", name = "ドラム", muted = true},
			{id = "keys", name = "Synthé", solo = true},
			{id = "dup1", name = "Lead"},
			{id = "dup2", name = "Lead"},
			{id = "dup3", name = "Lead"},
		},
		samples     = []model.Sample {
			{id = "kick", name = "キック"},
			{id = "snare", name = "Snare"},
			{id = "piano", name = "Flügel"},
			{id = "saw", name = "Saw"},
			{id = "saw_adv", name = "Saw [dup1/saw]"},
		},
		patterns    = []model.Pattern {
			{
				id     = "drums",
				name   = "Beat",
				length = model.BAR,
				notes  = []model.Note {
					// Same tick and pitch across two different samples on muted track.
					{id = "n1", sample = "snare", tick = 0, key = 60, velocity = 110},
					{id = "n2", sample = "kick", tick = 0, key = 60, velocity = 120},
				},
			},
			{
				id = "melody",
				name = "Theme",
				length = model.BAR,
				notes = []model.Note {
					{
						id = "m1",
						sample = "piano",
						tick = 480,
						key = 64,
						velocity = 85,
						duration = 480,
					},
				},
			},
			{
				id = "lead",
				name = "Lead",
				length = model.BAR,
				notes = []model.Note {
					{id = "l1", sample = "saw", tick = 0, key = 72, velocity = 90, duration = 240},
				},
			},
			{
				id = "lead_adv",
				name = "LeadAdv",
				length = model.BAR,
				notes = []model.Note {
					{
						id = "la1",
						sample = "saw_adv",
						tick = 0,
						key = 74,
						velocity = 90,
						duration = 240,
					},
				},
			},
		},
		clips       = []model.Clip {
			// Intentionally reverse track order to verify deterministic track ordering.
			{id = "c5", track = "dup3", pattern = "lead_adv", tick = 0},
			{id = "c4", track = "dup2", pattern = "lead", tick = 0},
			{id = "c3", track = "dup1", pattern = "lead", tick = 0},
			{id = "c2", track = "keys", pattern = "melody", tick = 0},
			{id = "c1", track = "kit", pattern = "drums", tick = 0},
		},
	}

	raw, overlaps, err := midi.encode(&p, 240)
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(t, overlaps, 0)
	smf, perr := parse_smf(raw)
	if !testing.expect_value(t, perr, "") {return}
	if !testing.expect_value(t, len(smf.tracks), 7) {return}

	testing.expect_value(t, smf.tracks[0].name, "Über-Stück 🎹")
	// Ordered by (track_index, sample_index):
	// (kit, kick), (kit, snare), (keys, piano), (dup1, saw), (dup2, saw), (dup3, saw_adv).
	testing.expect_value(t, smf.tracks[1].name, "ドラム / キック")
	testing.expect_value(t, smf.tracks[1].instrument, "キック")
	testing.expect_value(t, smf.tracks[2].name, "ドラム / Snare")
	testing.expect_value(t, smf.tracks[2].instrument, "Snare")
	testing.expect_value(t, smf.tracks[3].name, "Synthé / Flügel")
	testing.expect_value(t, smf.tracks[3].instrument, "Flügel")
	// Display-name collisions (including adversarial raw name) disambiguated with unique IDs.
	testing.expect_value(t, smf.tracks[4].name, "Lead / Saw [dup1/saw]")
	testing.expect_value(t, smf.tracks[5].name, "Lead / Saw [dup2/saw]")
	testing.expect_value(t, smf.tracks[6].name, "Lead / Saw [dup1/saw] [dup3/saw_adv]")

	// Muted track notes were included.
	kick_notes, kerr := extract_notes(smf.tracks[1])
	if !testing.expect_value(t, kerr, "") {return}
	testing.expect_value(t, len(kick_notes), 1)
	testing.expect_value(t, kick_notes[0].velocity, u8(120))
}

@(test)
stable_ordering_and_tie_breaking :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p1 := model.Project {
		name        = "Stable",
		tempo_milli = 120_000,
		tracks      = []model.Track{{id = "t1", name = "Piano"}},
		samples     = []model.Sample{{id = "s1", name = "Grand"}},
		patterns    = []model.Pattern {
			{
				id     = "p1",
				name   = "Chords",
				length = 1920,
				notes  = []model.Note {
					// Touching notes at tick 960 across multiple pitches + same pitch.
					{id = "n1", sample = "s1", tick = 0, key = 64, velocity = 80, duration = 960},
					{id = "n2", sample = "s1", tick = 0, key = 60, velocity = 90, duration = 960},
					{
						id = "n3",
						sample = "s1",
						tick = 960,
						key = 67,
						velocity = 100,
						duration = 960,
					},
					{
						id = "n4",
						sample = "s1",
						tick = 960,
						key = 60,
						velocity = 110,
						duration = 960,
					},
					{
						id = "n5",
						sample = "s1",
						tick = 960,
						key = 55,
						velocity = 70,
						duration = 960,
					},
				},
			},
		},
		clips       = []model.Clip {
			{id = "c1", track = "t1", pattern = "p1", tick = 0},
			{id = "c2", track = "t1", pattern = "p1", tick = 1920},
		},
	}

	// Permute clips and notes; output must be byte-for-byte identical.
	p2 := p1
	p2.patterns = []model.Pattern {
		{
			id = "p1",
			name = "Chords",
			length = 1920,
			notes = []model.Note {
				p1.patterns[0].notes[4],
				p1.patterns[0].notes[2],
				p1.patterns[0].notes[0],
				p1.patterns[0].notes[3],
				p1.patterns[0].notes[1],
			},
		},
	}
	p2.clips = []model.Clip{p1.clips[1], p1.clips[0]}

	b1, ov1, err1 := midi.encode(&p1, 240)
	b2, ov2, err2 := midi.encode(&p2, 240)
	if !testing.expect_value(t, err1, "") || !testing.expect_value(t, err2, "") {return}
	testing.expect_value(t, ov1, 0)
	testing.expect_value(t, ov2, 0)
	testing.expect(t, slice.equal(b1, b2))

	// Check exact event ordering at tick 960:
	// Note Off 60, Note Off 64, Note On 55, Note On 60, Note On 67.
	smf, perr := parse_smf(b1)
	if !testing.expect_value(t, perr, "") {return}
	_, nerr := extract_notes(smf.tracks[1])
	if !testing.expect_value(t, nerr, "") {return}

	at_960 := make([dynamic]SMF_Event)
	for ev in smf.tracks[1].events {
		if ev.tick == 960 && (ev.kind == .Note_Off || ev.kind == .Note_On) {
			append(&at_960, ev)
		}
	}
	if !testing.expect_value(t, len(at_960), 5) {return}
	testing.expect(t, at_960[0].kind == .Note_Off && at_960[0].key == 60)
	testing.expect(t, at_960[1].kind == .Note_Off && at_960[1].key == 64)
	testing.expect(t, at_960[2].kind == .Note_On && at_960[2].key == 55)
	testing.expect(t, at_960[3].kind == .Note_On && at_960[3].key == 60)
	testing.expect(t, at_960[4].kind == .Note_On && at_960[4].key == 67)
}

@(test)
same_pitch_overlaps :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// Durational, nested, cross-clip, and simultaneous same-pitch overlaps.
	p := model.Project {
		name        = "Overlaps",
		tempo_milli = 120_000,
		tracks      = []model.Track{{id = "t1", name = "Synth"}},
		samples     = []model.Sample{{id = "s1", name = "Pad"}},
		patterns    = []model.Pattern {
			{
				id     = "p1",
				name   = "Overlap",
				length = 3840,
				notes  = []model.Note {
					// Chain on key 60: [0, 1000), [400, 1200), [800, 1600) -> 2 truncations.
					{id = "a1", sample = "s1", tick = 0, key = 60, velocity = 80, duration = 1000},
					{
						id = "a2",
						sample = "s1",
						tick = 400,
						key = 60,
						velocity = 90,
						duration = 800,
					},
					{
						id = "a3",
						sample = "s1",
						tick = 800,
						key = 60,
						velocity = 100,
						duration = 800,
					},
					// Nested on key 62: [0, 1920) containing [480, 960), then [1200, 1500) -> 1 truncation.
					{id = "b1", sample = "s1", tick = 0, key = 62, velocity = 75, duration = 1920},
					{
						id = "b2",
						sample = "s1",
						tick = 480,
						key = 62,
						velocity = 85,
						duration = 480,
					},
					{
						id = "b3",
						sample = "s1",
						tick = 1200,
						key = 62,
						velocity = 95,
						duration = 300,
					},
					// Simultaneous on key 64 at tick 100 (3 notes) + overlapping later note at 300 -> 3 warnings.
					{
						id = "c1",
						sample = "s1",
						tick = 100,
						key = 64,
						velocity = 70,
						duration = 200,
					},
					{
						id = "c2",
						sample = "s1",
						tick = 100,
						key = 64,
						velocity = 115,
						duration = 100,
					},
					{
						id = "c3",
						sample = "s1",
						tick = 100,
						key = 64,
						velocity = 90,
						duration = 500,
					},
					{
						id = "c4",
						sample = "s1",
						tick = 300,
						key = 64,
						velocity = 105,
						duration = 200,
					},
					// Polyphonic note on key 67 overlapping everything -> 0 warnings.
					{
						id = "d1",
						sample = "s1",
						tick = 50,
						key = 67,
						velocity = 88,
						duration = 2000,
					},
				},
			},
			{
				id     = "p2",
				name   = "CrossClip",
				length = 1000,
				notes  = []model.Note {
					// Clip at 1500 puts key 60 at [1500, 1900), overlapping a3 [800, 1600) -> +1 truncation.
					{id = "x1", sample = "s1", tick = 0, key = 60, velocity = 120, duration = 400},
				},
			},
		},
		clips       = []model.Clip {
			{id = "clip1", track = "t1", pattern = "p1", tick = 0},
			{id = "clip2", track = "t1", pattern = "p2", tick = 1500},
		},
	}

	raw, overlaps, err := midi.encode(&p, 240)
	if !testing.expect_value(t, err, "") {return}
	// Total expected: 2 (key 60 chain) + 1 (key 60 cross-clip) + 1 (key 62 nested) + 3 (key 64 sim+trunc) = 7.
	testing.expect_value(t, overlaps, 7)

	smf, perr := parse_smf(raw)
	if !testing.expect_value(t, perr, "") {return}
	notes, nerr := extract_notes(smf.tracks[1])
	if !testing.expect_value(t, nerr, "") {return}

	// Group reconstructed notes by key (already in end order, sort by start for assertions).
	k60 := make([dynamic]SMF_Note)
	k62 := make([dynamic]SMF_Note)
	k64 := make([dynamic]SMF_Note)
	k67 := make([dynamic]SMF_Note)
	for n in notes {
		switch n.key {
		case 60:
			append(&k60, n)
		case 62:
			append(&k62, n)
		case 64:
			append(&k64, n)
		case 67:
			append(&k67, n)
		}
	}
	if !testing.expect_value(t, len(k60), 4) {return}
	testing.expect_value(t, k60[0], SMF_Note{0, 400, 60, 80})
	testing.expect_value(t, k60[1], SMF_Note{400, 800, 60, 90})
	testing.expect_value(t, k60[2], SMF_Note{800, 1500, 60, 100})
	testing.expect_value(t, k60[3], SMF_Note{1500, 1900, 60, 120})

	if !testing.expect_value(t, len(k62), 3) {return}
	testing.expect_value(t, k62[0], SMF_Note{0, 480, 62, 75})
	testing.expect_value(t, k62[1], SMF_Note{480, 960, 62, 85})
	testing.expect_value(t, k62[2], SMF_Note{1200, 1500, 62, 95})

	if !testing.expect_value(t, len(k64), 2) {return}
	// Coalesced note kept max velocity (115) and max end (600), then truncated to 300.
	testing.expect_value(t, k64[0], SMF_Note{100, 300, 64, 115})
	testing.expect_value(t, k64[1], SMF_Note{300, 500, 64, 105})

	if !testing.expect_value(t, len(k67), 1) {return}
	testing.expect_value(t, k67[0], SMF_Note{50, 2050, 67, 88})

	// Reverse simultaneous notes order: must produce byte-for-byte identical output.
	p_rev := p
	notes_copy := slice.clone(p.patterns[0].notes)
	notes_copy[6], notes_copy[8] = notes_copy[8], notes_copy[6]
	p_rev.patterns = []model.Pattern {
		{id = "p1", name = "Overlap", length = 3840, notes = notes_copy},
		p.patterns[1],
	}
	raw_rev, ov_rev, err_rev := midi.encode(&p_rev, 240)
	if !testing.expect_value(t, err_rev, "") {return}
	testing.expect_value(t, ov_rev, 7)
	testing.expect(t, slice.equal(raw, raw_rev))
}

@(test)
conductor_carries_placed_rests :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := base_project()
	p.clips[0].tick = 480
	p.patterns = []model.Pattern{p.patterns[0], {id = "empty", name = "Empty", length = 1}}
	p.clips = []model.Clip{p.clips[0], {id = "c2", track = "t1", pattern = "empty", muted = true}}

	// Even a silent, muted placement extends the song. Each VLQ spacer
	// consumes seven bytes and advances time without generating notes.
	ends := []int{2 * model.BAR, midi.MAX_VLQ, midi.MAX_VLQ + 1, model.MAX_TICK}
	for end in ends {
		p.clips[1].tick = end - 1
		raw, _, err := midi.encode(&p, 240)
		if !testing.expect_value(t, err, "") {return}
		smf, why := parse_smf(raw)
		if !testing.expect_value(t, why, "") {return}
		events := smf.tracks[0].events
		spacers := (end - 1) / midi.MAX_VLQ
		if !testing.expect_value(t, len(events), 4 + spacers) {return}
		for i in 0 ..< spacers {
			testing.expect_value(t, events[3 + i].kind, SMF_Event_Kind.Meta_Rest)
		}
		last := events[len(events) - 1]
		testing.expect_value(t, last.kind, SMF_Event_Kind.Meta_End_Of_Track)
		testing.expect_value(t, last.tick, end)
		song, issue := midi.decode(raw)
		if !testing.expect_value(t, issue, "") {return}
		testing.expect_value(t, song.end_tick, end)
		testing.expect_value(t, song.total_notes, 1)
		testing.expect_value(t, song.tracks[0].notes[0].tick, 480)
	}
}

@(test)
conductor_tempo_map :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := base_project()
	p.meter = {7, 8}
	p.tempo_points = []model.Tempo_Point {
		{tick = 1, tempo_milli = 20_000},
		{tick = 961, tempo_milli = 400_000},
		{tick = 962, tempo_milli = 140_000},
		{tick = model.MAX_TICK - 1, tempo_milli = 140_000},
	}
	if !testing.expect(t, model.index_tempos(model.clock(&p))) {return}
	for pass in 0 ..< 2 {
		raw, _, err := midi.encode(&p, 100)
		if !testing.expect_value(t, err, "") {return}
		smf, why := parse_smf(raw)
		if !testing.expect_value(t, why, "") {return}
		e := smf.tracks[0].events
		testing.expect_value(t, e[2].tick, 0)
		testing.expect_value(t, e[2].kind, SMF_Event_Kind.Meta_Time_Sig)
		testing.expect_value(t, e[3].delta, 1)
		testing.expect_value(t, e[3].tempo_us, u32(3_000_000))
		testing.expect_value(t, e[4].delta, 960)
		testing.expect_value(t, e[4].tempo_us, u32(150_000))
		testing.expect_value(t, e[5].delta, 1)
		testing.expect_value(t, e[5].tempo_us, u32(428_571))
		last := e[len(e) - 1]
		testing.expect_value(t, last.kind, SMF_Event_Kind.Meta_End_Of_Track)
		if pass == 0 {
			testing.expect_value(t, len(e), 11)
			testing.expect_value(t, e[9].tick, model.MAX_TICK - 1)
			testing.expect_value(t, e[9].tempo_us, u32(428_571))
			testing.expect_value(t, last.delta, 0)
		} else {
			testing.expect_value(t, last.delta, model.BAR - 962)
		}
		s, problem := midi.decode(raw)
		if !testing.expect_value(t, problem, "") {return}
		testing.expect(t, slice.equal(s.tempo_points, p.tempo_points))
		testing.expect_value(t, s.meter, p.meter)
		testing.expect_value(t, s.tracks[0].notes[0].duration, 100)
		p.tempo_points = p.tempo_points[:3]
	}

	p.tempo_points = make([]model.Tempo_Point, model.MAX_TEMPO_POINTS)
	for &pt, i in p.tempo_points {
		pt = {
			tick        = i + 1,
			tempo_milli = 100_000 + i,
		}
	}
	if !testing.expect(t, model.index_tempos(model.clock(&p))) {return}
	p.meter_points = make([]model.Meter_Point, model.MAX_METER_POINTS)
	for &pt, i in p.meter_points {pt = {
			tick        = i + 1,
			numerator   = 1 + i % 16,
			denominator = 8,
		}}
	if !testing.expect(t, model.index_meters(model.meter_map(&p))) {return}
	raw, _, why := midi.encode(&p, 100)
	if !testing.expect_value(t, why, "") {return}
	s, issue := midi.decode(raw)
	if !testing.expect_value(t, issue, "") {return}
	testing.expect(t, slice.equal(s.tempo_points, p.tempo_points))
	testing.expect(t, slice.equal(s.meter_points, p.meter_points))
}

@(test)
mixed_meter_conductor :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := base_project()
	p.tempo_points = {{1, 60_000, 0}, {2, 120_000, 0}, {4, 80_000, 0}}
	p.meter_points = {{1, 7, 8, 0}, {3, 8, 2, 0}, {model.MAX_TICK - 1, 1, 16, 0}}
	if !testing.expect(
		t,
		model.index_tempos(model.clock(&p)) && model.index_meters(model.meter_map(&p)),
	) {return}
	b, _, why := midi.encode(&p, 240)
	if !testing.expect_value(t, why, "") {return}
	smf, err := parse_smf(b)
	if !testing.expect_value(t, err, "") {return}
	e := smf.tracks[0].events
	if !testing.expect_value(t, len(e), 13) {return}
	testing.expect_value(t, e[3].tempo_us, u32(1_000_000))
	testing.expect_value(t, e[4].time_sig, [4]u8{7, 3, 12, 8})
	testing.expect_value(t, e[4].delta, 0)
	testing.expect_value(t, e[5].tick, 2)
	testing.expect_value(t, e[6].time_sig, [4]u8{8, 1, 48, 8})
	testing.expect_value(t, e[6].tick, 3)
	testing.expect_value(t, e[7].tick, 4)
	testing.expect_value(t, e[11].time_sig, [4]u8{1, 4, 6, 8})
	testing.expect_value(t, e[11].tick, model.MAX_TICK - 1)
	testing.expect_value(t, e[12].kind, SMF_Event_Kind.Meta_End_Of_Track)
	testing.expect_value(t, e[12].delta, 0)
	s, issue := midi.decode(b)
	if !testing.expect_value(t, issue, "") {return}
	testing.expect(t, slice.equal(s.meter_points, p.meter_points))
	p.meter_points[0].bar = 0
	b, _, why = midi.encode(&p, 240)
	testing.expect(t, b == nil && why != "")
}

@(test)
long_scores_vlq_and_bounds :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// 1. Exercise 1-, 2-, 3-, and 4-byte VLQ delta-time boundaries and timeline near MAX_TICK.
	p_vlq := model.Project {
		name        = "Long VLQ",
		tempo_milli = 120_000,
		tracks      = []model.Track{{id = "t1", name = "Lead"}},
		samples     = []model.Sample{{id = "s1", name = "Tone"}},
		patterns    = []model.Pattern {
			{
				id = "p1",
				name = "Step",
				length = 100,
				notes = []model.Note {
					{id = "n1", sample = "s1", tick = 0, key = 60, velocity = 100, duration = 10},
				},
			},
		},
		clips       = []model.Clip {
			// Deltas between consecutive note-off and next note-on hit all VLQ widths:
			// 0 -> off at 10
			{id = "c0", track = "t1", pattern = "p1", tick = 0},
			// delta = 127 (1-byte max)
			{id = "c1", track = "t1", pattern = "p1", tick = 10 + 127},
			// delta = 128 (2-byte min)
			{id = "c2", track = "t1", pattern = "p1", tick = 147 + 128},
			// delta = 16383 (2-byte max)
			{id = "c3", track = "t1", pattern = "p1", tick = 285 + 16383},
			// delta = 16384 (3-byte min)
			{id = "c4", track = "t1", pattern = "p1", tick = 16678 + 16384},
			// delta = 2097151 (3-byte max)
			{id = "c5", track = "t1", pattern = "p1", tick = 33072 + 2097151},
			// delta = 2097152 (4-byte min)
			{id = "c6", track = "t1", pattern = "p1", tick = 2130233 + 2097152},
			// delta = 268435455 (4-byte max = 0x0FFFFFFF)
			{id = "c7", track = "t1", pattern = "p1", tick = 4227395 + midi.MAX_VLQ},
			// Total tick > 500,000,000 while keeping delta <= MAX_VLQ.
			{
				id = "c8",
				track = "t1",
				pattern = "p1",
				tick = 4227395 + midi.MAX_VLQ + 10 + 250_000_000,
			},
		},
	}

	raw_vlq, ov_vlq, err_vlq := midi.encode(&p_vlq, 240)
	if !testing.expect_value(t, err_vlq, "") {return}
	testing.expect_value(t, ov_vlq, 0)
	smf_vlq, perr_vlq := parse_smf(raw_vlq)
	if !testing.expect_value(t, perr_vlq, "") {return}
	notes_vlq, nerr_vlq := extract_notes(smf_vlq.tracks[1])
	if !testing.expect_value(t, nerr_vlq, "") {return}
	if !testing.expect_value(t, len(notes_vlq), len(p_vlq.clips)) {return}
	for clip, i in p_vlq.clips {
		testing.expect_value(t, notes_vlq[i].start, clip.tick)
		testing.expect_value(t, notes_vlq[i].end, clip.tick + 10)
	}

	// 2. Single delta exceeding 28-bit SMF VLQ limit (0x1000_0000) is rejected.
	p_huge_gap := base_project()
	p_huge_gap.clips = []model.Clip {
		{id = "c1", track = "t1", pattern = "p1", tick = midi.MAX_VLQ + 1},
	}
	b_gap, ov_gap, err_gap := midi.encode(&p_huge_gap, 240)
	testing.expect(t, err_gap != "")
	testing.expect(t, b_gap == nil)
	testing.expect_value(t, ov_gap, 0)

	// 3. Large score at the exact MAX_EVENTS limit (131,072 notes = 262,144 MIDI note events)
	//    and one note over the limit (131,073 notes = 262,146 > MAX_EVENTS).
	notes_per_pat :: 128
	pat_notes := make([]model.Note, notes_per_pat)
	for i in 0 ..< notes_per_pat {
		pat_notes[i] = {
			id       = fmt.aprintf("n%d", i),
			sample   = "s1",
			tick     = i * 30,
			key      = 48 + (i % 24),
			velocity = 96,
			duration = 20,
		}
	}
	// 1024 clips * 128 notes = 131,072 notes = 262,144 expanded MIDI note events.
	clip_count :: midi.MAX_EXPANDED_NOTES / notes_per_pat
	clips_exact := make([]model.Clip, clip_count)
	for i in 0 ..< clip_count {
		clips_exact[i] = {
			id      = fmt.aprintf("c%d", i),
			track   = "t1",
			pattern = "p1",
			tick    = i * model.BAR,
		}
	}
	p_big := model.Project {
		name        = "Symphony",
		tempo_milli = 120_000,
		tracks      = []model.Track{{id = "t1", name = "Strings"}},
		samples     = []model.Sample{{id = "s1", name = "Violin"}},
		patterns    = []model.Pattern {
			{id = "p1", name = "Phrase", length = model.BAR, notes = pat_notes},
			{
				id = "p_one",
				name = "Extra",
				length = model.BAR,
				notes = []model.Note {
					{id = "e1", sample = "s1", tick = 0, key = 60, velocity = 90, duration = 20},
				},
			},
		},
		clips       = clips_exact,
	}

	raw_big, ov_big, err_big := midi.encode(&p_big, 240)
	if !testing.expect_value(t, err_big, "") {return}
	testing.expect_value(t, ov_big, 0)
	smf_big, perr_big := parse_smf(raw_big)
	if !testing.expect_value(t, perr_big, "") {return}
	// Verify 32-bit MTrk chunk size exceeded 65,535 bytes cleanly.
	testing.expect(t, smf_big.tracks[1].byte_len > 65535)
	notes_big, nerr_big := extract_notes(smf_big.tracks[1])
	if !testing.expect_value(t, nerr_big, "") {return}
	testing.expect_value(t, len(notes_big), midi.MAX_EXPANDED_NOTES)

	// One more note pushes over 262,144 expanded MIDI note events and must fail.
	clips_over := make([]model.Clip, clip_count + 1)
	copy(clips_over, clips_exact)
	clips_over[clip_count] = {
		id      = "c_over",
		track   = "t1",
		pattern = "p_one",
		tick    = clip_count * model.BAR,
	}
	p_big.clips = clips_over
	raw_over, ov_over, err_over := midi.encode(&p_big, 240)
	testing.expect(t, strings.contains(err_over, "262144"))
	testing.expect(t, raw_over == nil)
	testing.expect_value(t, ov_over, 0)

	// A recording at the expansion limit adds no MIDI events.
	p_big.patterns[1].notes[0].duration = 0
	a_clip, ok := model.initial_audio_clip(
		clips_over[clip_count],
		p_big.patterns[1],
		p_big.tempo_milli,
		48000,
		96000,
	)
	if !testing.expect(t, ok) {return}
	p_big.audio_clips = []model.Audio_Clip{a_clip}
	filtered, ov, why := midi.encode(&p_big, 240, true)
	testing.expect_value(t, why, "")
	testing.expect_value(t, ov, 0)
	testing.expect(t, slice.equal(raw_big, filtered))
}

@(test)
malformed_inputs_and_leak_free :: proc(t: ^testing.T) {
	// Keep test fixtures in a separate arena so context.allocator stays on the
	// test runner's default tracking allocator; this proves midi.encode frees
	// all scratch allocations on both success and error paths.
	fixture_arena: vm.Arena
	defer vm.arena_destroy(&fixture_arena)
	fa := vm.arena_allocator(&fixture_arena)

	b, ov, err := midi.encode(nil, 240)
	testing.expect(t, err != "" && b == nil && ov == 0)

	p := base_project(fa)
	for bad_ticks in ([]int{-100, 0, 3841, 100000}) {
		b, ov, err = midi.encode(&p, bad_ticks)
		testing.expect(t, err != "" && b == nil && ov == 0)
	}

	// Valid encode on default allocator: caller only frees returned []byte.
	valid_bytes, valid_ov, valid_err := midi.encode(&p, 240)
	testing.expect_value(t, valid_err, "")
	testing.expect_value(t, valid_ov, 0)
	testing.expect(t, len(valid_bytes) > 14)
	delete(valid_bytes)

	// Invalid project name (empty, control character, invalid UTF-8).
	for bad_name in ([]string{"", "Bad\nName", "\xff\xfe"}) {
		bad := base_project(fa)
		bad.name = bad_name
		b, ov, err = midi.encode(&bad, 240)
		testing.expect(t, err != "" && b == nil && ov == 0)
	}

	// Out-of-range tempo.
	for bad_tempo in ([]int{0, 19_999, 400_001}) {
		bad := base_project(fa)
		bad.tempo_milli = bad_tempo
		b, ov, err = midi.encode(&bad, 240)
		testing.expect(t, err != "" && b == nil && ov == 0)
	}

	// Duplicate IDs.
	{
		bad := base_project(fa)
		bad.tracks = []model.Track{{id = "t1", name = "A"}, {id = "t1", name = "B"}}
		b, ov, err = midi.encode(&bad, 240)
		testing.expect(t, err != "" && b == nil && ov == 0)
	}

	// Missing sample reference.
	{
		bad := base_project(fa)
		bad.patterns = []model.Pattern {
			{
				id = "p1",
				name = "Main",
				length = model.BAR,
				notes = []model.Note {
					{id = "n1", sample = "missing", tick = 0, key = 60, velocity = 100},
				},
			},
		}
		b, ov, err = midi.encode(&bad, 240)
		testing.expect(t, err != "" && b == nil && ov == 0)
	}

	// Missing track / pattern reference in clip.
	{
		bad := base_project(fa)
		bad.clips = []model.Clip{{id = "c1", track = "missing", pattern = "p1", tick = 0}}
		b, ov, err = midi.encode(&bad, 240)
		testing.expect(t, err != "" && b == nil && ov == 0)
	}
	{
		bad := base_project(fa)
		bad.clips = []model.Clip{{id = "c1", track = "t1", pattern = "missing", tick = 0}}
		b, ov, err = midi.encode(&bad, 240)
		testing.expect(t, err != "" && b == nil && ov == 0)
	}

	// Invalid note fields: negative duration, duration past pattern end, velocity 0, key 128.
	bad_notes := []model.Note {
		{id = "n1", sample = "s1", tick = 0, key = 60, velocity = 100, duration = -1},
		{
			id = "n1",
			sample = "s1",
			tick = 100,
			key = 60,
			velocity = 100,
			duration = model.BAR - 99,
		},
		{id = "n1", sample = "s1", tick = 0, key = 60, velocity = 0, duration = 100},
		{id = "n1", sample = "s1", tick = 0, key = 128, velocity = 100, duration = 100},
		{id = "n1", sample = "s1", tick = model.BAR, key = 60, velocity = 100, duration = 0},
	}
	for bn in bad_notes {
		bad := base_project(fa)
		bad.patterns = []model.Pattern {
			{id = "p1", name = "Main", length = model.BAR, notes = []model.Note{bn}},
		}
		b, ov, err = midi.encode(&bad, 240)
		testing.expect(t, err != "" && b == nil && ov == 0)
	}

	// Invalid sample loop bounds (< 32 frames).
	{
		bad := base_project(fa)
		bad.samples = []model.Sample{{id = "s1", name = "Piano", loop_start = 0, loop_end = 16}}
		b, ov, err = midi.encode(&bad, 240)
		testing.expect(t, err != "" && b == nil && ov == 0)
	}

	// Clip past timeline end.
	{
		bad := base_project(fa)
		bad.clips = []model.Clip {
			{id = "c1", track = "t1", pattern = "p1", tick = model.MAX_TICK - model.BAR + 1},
		}
		b, ov, err = midi.encode(&bad, 240)
		testing.expect(t, err != "" && b == nil && ov == 0)
	}
}

@(test)
track_export_channels :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p := base_project()
	legacy, _, why := midi.encode(&p, 240)
	if !testing.expect_value(t, why, "") {return}
	for channel in 1 ..= 16 {
		p.tracks[0].midi_channel = channel
		data, _, problem := midi.encode(&p, 240)
		if !testing.expect_value(t, problem, "") {return}
		testing.expect_value(t, slice.equal(data, legacy), channel == 1)
		smf, err := parse_smf(data)
		if !testing.expect_value(t, err, "") ||
		   !testing.expect_value(t, len(smf.tracks), 2) {return}
		count := 0
		for ev in smf.tracks[1].events {
			if ev.kind == .Note_On || ev.kind == .Note_Off {
				testing.expect_value(t, int(ev.channel), channel - 1)
				count += 1
			}
		}
		testing.expect_value(t, count, 2)
	}
	p.tracks[0].midi_channel = 17
	bad, _, err := midi.encode(&p, 240)
	testing.expect(t, bad == nil && err != "")
}
