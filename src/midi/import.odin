// Bounded, strict Standard MIDI File (SMF 1.0) reader for Sig.
//
// Contract:
// - Pure in-memory decoding with no I/O; only imports standard core packages
//   and ../model.
// - Allocates only the returned Song slices and strings from context.allocator
//   (zero allocations on error). Internal parsing uses a temporary arena.
// - Supports SMF format 0 (single track, multi-channel) and format 1
//   (synchronous multi-track) with metrical PPQ time division (1..32767).
// - Converts all event times and note endpoints to absolute Sig ticks
//   (model.PPQ = 960) using half-up rounding on absolute raw ticks so rounding
//   error never accumulates across delta times.
// - Emits one output Track per (source_track, channel) pair that contains at
//   least one note, ordered deterministically by (source_track, channel).
//   Track.channel is 0..15 (0-based MIDI channel; 9 is General MIDI percussion).
// - Note matching is scoped per (source_track, channel) with FIFO matching for
//   overlapping same-pitch notes, Note On velocity 0 treated as Note Off, and
//   orphan Note Offs ignored.
// - Note duration is end_sig - start_sig; non-zero raw durations that round to
//   0 Sig ticks at very high PPQ are clamped to 1 tick so gated notes do not
//   silently become one-shots (0). Zero-length MIDI notes keep duration 0.
//   Notes still open at a valid End of Track (FF 2F 00) close at the track's
//   End of Track tick.
// - Supports Sustain / Damper Pedal (CC64: >=64 down, <64 up) per
//   (source_track, channel): releasing a key while CC64 is down holds the note
//   until CC64 goes up, the same key is re-struck, CC120/CC121 arrives, or
//   End of Track is reached. Physically held keys are not cut by CC64 up.
// - Supports Sequence/Track Name (FF 03), sanitized to valid printable UTF-8
//   <= 128 bytes (compatible with model.valid_name when non-empty).
// - Supports step tempo maps (FF 51, 20..400 BPM; default 120_000 milli-BPM)
//   and time signature maps (FF 58, default 4/4 when omitted).
//
// Unsupported operations (explicitly rejected with an error):
// - SMF format 2 (asynchronous multi-pattern tracks) and unknown formats.
// - SMPTE time division (MThd division bit 15 set).
// - Conflicting time signatures at one Sig tick, invalid meters or more than
//   model.MAX_METER_POINTS changes after tick zero.
// - Conflicting tempos at one Sig tick, tempos outside 20..400 BPM,
//   or more than model.MAX_TEMPO_POINTS changes after tick zero.
// - Unknown chunk types, non-6-byte MThd headers, missing or trailing data
//   after End of Track (FF 2F 00), invalid running status (including after
//   meta or SysEx events), invalid system status bytes (0xF1..0xF6, 0xF8..0xFE),
//   and high-bit data bytes.
// - Resource and timeline excess: >1 MiB input, >129 source MTrk chunks or
//   output (track, channel) lanes, >32768 notes, >131072 events, overflowing
//   VLQs, or ticks exceeding model.MAX_TICK.
//
// With expression=true the controller stream carries CC1, CC64, pitch bend
// and channel pressure. Preserve key gates instead of baking CC64 into them.
// Otherwise validated and ignored (no musical effect in Sig's model):
// - Polyphonic key pressure (0xA0), program change (0xC0), channel pressure
//   (0xD0), pitch bend (0xE0), Control Changes other than CC64/120/121/123,
//   SysEx (0xF0/0xF7), SMPTE Offset meta (FF 54, length 5 validated), Channel
//   Prefix (FF 20), MIDI Port (FF 21), and other text/annotation meta events.
package midi

import "../model"
import be "core:encoding/endian"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

IMPORT_MAX_BYTES :: 1 << 20 // 1 MiB raw SMF byte limit
IMPORT_MAX_PARTS :: model.MAX_ITEMS
IMPORT_MAX_TRACKS :: IMPORT_MAX_PARTS + 1 // Leave room for the conductor in a full format 1 export.
IMPORT_MAX_NOTES :: model.MAX_NOTES
IMPORT_MAX_EVENTS :: 131072 // Note On + Off, plus bounded metadata and controllers
IMPORT_DEFAULT_TEMPO_US :: u32(500_000) // 120 BPM per SMF 1.0
IMPORT_DEFAULT_TEMPO_MILLI :: 120_000

Note :: struct {
	tick, key, velocity, duration: int,
}

Track :: struct {
	name:         string,
	channel:      int, // 0..15 (0-based MIDI channel; 9 is GM percussion)
	notes:        []Note,
	source_track: int, // 0-based MTrk chunk index
	expression:   []model.Expression_Event,
}

Song :: struct {
	tempo_milli:  int, // 20_000..400_000 milli-BPM (default 120_000)
	tempo_points: []model.Tempo_Point, // indexed changes after tick zero
	meter:        model.Meter, // resolved tick-zero signature (default 4/4)
	meter_points: []model.Meter_Point, // indexed bar changes after tick zero
	tracks:       []Track,
	name:         string, // optional sanitized sequence name from track 0
	format:       int, // SMF format 0 or 1
	source_ppq:   int, // original SMF ticks per quarter note (1..32767)
	end_tick:     int, // max note end or track end in Sig ticks (0..model.MAX_TICK)
	total_notes:  int, // total notes across all tracks (0..IMPORT_MAX_NOTES)
}

@(private = "file")
Imp_Voice :: struct {
	note:      Note,
	start_raw: i64,
	next:      int,
}

// One-based indices survive growth of the track's note buffer. Each
// note enters and leaves each queue at most once, even with a stuck
// pedal and many thousands of simultaneous attacks at the same pitch.
@(private = "file")
Imp_Queue :: struct {
	first, last: int,
}

@(private = "file")
Imp_Channel :: struct {
	notes:         [dynamic]Imp_Voice,
	held, pedaled: [128]Imp_Queue,
	sustain_down:  bool,
	expression:    Imp_Expression,
}

@(private = "file")
Imp_Staged_Track :: struct {
	name:         string,
	channel:      int,
	source_track: int,
	notes:        []Imp_Voice,
	expression:   []model.Expression_Event,
}

@(private = "file")
Imp_Tempo :: struct {
	has_tick0: bool,
	us:        map[int]u32, // Sig tick to exact microseconds, even across chunks
}

// Decode a Standard MIDI File (format 0 or 1, metrical PPQ) into a Song.
decode :: proc(data: []byte, expression := false) -> (Song, string) {
	if len(data) > IMPORT_MAX_BYTES {
		return {}, "MIDI file exceeds 1 MiB limit"
	}
	if len(data) < 14 {
		return {}, "truncated MIDI header"
	}
	if string(data[0:4]) != "MThd" {
		return {}, "invalid MIDI header magic (expected MThd)"
	}
	if be.unchecked_get_u32be(data[4:8]) != 6 {
		return {}, "invalid MIDI header length (expected 6)"
	}

	format := int(be.unchecked_get_u16be(data[8:10]))
	ntrks := int(be.unchecked_get_u16be(data[10:12]))
	division := be.unchecked_get_u16be(data[12:14])

	if format == 2 {
		return {}, "unsupported MIDI format 2; only SMF format 0 and 1 are supported"
	}
	if format != 0 && format != 1 {
		return {}, "unsupported MIDI format; only SMF format 0 and 1 are supported"
	}
	if ntrks < 1 {
		return {}, "MIDI header specifies zero tracks"
	}
	if format == 0 && ntrks != 1 {
		return {}, "MIDI format 0 must contain exactly 1 track"
	}
	if ntrks > IMPORT_MAX_TRACKS {
		return {}, "MIDI file exceeds 129 source tracks"
	}
	if division & 0x8000 != 0 {
		return {}, "unsupported SMPTE time division; only metrical PPQ is supported"
	}
	source_ppq := int(division & 0x7FFF)
	if source_ppq == 0 {
		return {}, "invalid MIDI PPQ division (0)"
	}

	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)

	tempo := Imp_Tempo {
		us = make(map[int]u32, temp),
	}
	signatures := make(map[int]model.Meter, temp)
	initial_signature := false
	staged := make([dynamic]Imp_Staged_Track, 0, min(ntrks, 16), temp)
	// Keep the pitch queues off small worker stacks and reuse them for
	// every track. Staged voices live separately in the scratch arena.
	channels := make([]Imp_Channel, 16, temp)
	song_name := ""
	total_notes := 0
	total_events := 0
	expression_count := 0
	max_end_tick := 0
	pos := 14

	for track_idx in 0 ..< ntrks {
		if len(data) - pos < 8 {
			return {}, "truncated MIDI track chunk header"
		}
		if string(data[pos:pos + 4]) != "MTrk" {
			return {}, "unexpected MIDI chunk type (expected MTrk)"
		}
		chunk_len := u64(be.unchecked_get_u32be(data[pos + 4:pos + 8]))
		pos += 8
		if chunk_len > u64(len(data) - pos) {
			return {}, "truncated MIDI track chunk"
		}
		track_bytes := data[pos:pos + int(chunk_len)]
		pos += int(chunk_len)

		if track_idx > 0 {mem.zero_slice(channels)}
		raw_tick: i64 = 0
		running_status: byte = 0
		track_name := ""
		ended := false
		tpos := 0

		for tpos < len(track_bytes) {
			if total_events >= IMPORT_MAX_EVENTS {
				return {}, "MIDI file exceeds 131072 event limit"
			}
			total_events += 1

			delta, derr := imp_read_vlq(track_bytes, &tpos)
			if derr != "" {
				return {}, derr
			}
			raw_tick += i64(delta)
			cur_sig, tick_ok := imp_to_sig_tick(raw_tick, source_ppq)
			if !tick_ok {
				return {}, "MIDI tick exceeds timeline limit"
			}

			if tpos >= len(track_bytes) {
				return {}, "truncated MIDI event"
			}
			b := track_bytes[tpos]

			if b == 0xFF {
				tpos += 1
				running_status = 0
				if tpos >= len(track_bytes) {
					return {}, "truncated MIDI meta event"
				}
				meta_type := track_bytes[tpos]
				tpos += 1
				if meta_type >= 0x80 {
					return {}, "invalid MIDI meta event type"
				}
				meta_len, merr := imp_read_vlq(track_bytes, &tpos)
				if merr != "" {
					return {}, merr
				}
				if u64(meta_len) > u64(len(track_bytes) - tpos) {
					return {}, "truncated MIDI meta event payload"
				}
				payload := track_bytes[tpos:tpos + int(meta_len)]
				tpos += int(meta_len)

				switch meta_type {
				case 0x2F:
					if meta_len != 0 {
						return {}, "invalid End of Track meta event"
					}
					if tpos != len(track_bytes) {
						return {}, "trailing data after MIDI End of Track"
					}
					ended = true
					if expression {
						for &channel in channels {
							// Release an open pedal at the file end even when the new
							// placement will be padded out to a whole bar.
							if channel.expression.values[0] >= 64 {
								if why := imp_expression(
									&channel.expression,
									&expression_count,
									cur_sig,
									0xB0,
									64,
									0,
									temp,
								); why != "" {return {}, why}
							}
						}
					}
					if cur_sig > max_end_tick {
						max_end_tick = cur_sig
					}
					for ch in 0 ..< 16 {
						end_sig, err := imp_close_all(&channels[ch], raw_tick, source_ppq)
						if err != "" {
							return {}, err
						}
						if end_sig > max_end_tick {
							max_end_tick = end_sig
						}
					}
				case 0x03:
					if track_name == "" {
						track_name = imp_sanitize_name(payload, temp)
					}
				case 0x51:
					if meta_len != 3 {
						return {}, "invalid Set Tempo meta event"
					}
					us := u32(payload[0]) << 16 | u32(payload[1]) << 8 | u32(payload[2])
					if err := imp_record_tempo(&tempo, cur_sig, raw_tick == 0, us); err != "" {
						return {}, err
					}
				case 0x58:
					if meta_len != 4 {
						return {}, "invalid Time Signature meta event"
					}
					// The denominator is a power of two. Check the exponent before
					// shifting. Clocks per click and display notation do not set PPQ.
					if payload[1] < 1 || payload[1] > 4 {
						return {}, "unsupported MIDI time signature denominator"
					}
					m := model.Meter{int(payload[0]), 1 << payload[1]}
					if !model.valid_meter(m) {
						return {}, "unsupported MIDI time signature"
					}
					if raw_tick == 0 {initial_signature = true}
					if err := imp_record_meter(&signatures, cur_sig, m); err != "" {
						return {}, err
					}
				case 0x54:
					if meta_len != 5 {
						return {}, "invalid SMPTE Offset meta event"
					}
				case 0x20:
					if meta_len != 1 {
						return {}, "invalid MIDI Channel Prefix meta event"
					}
				case 0x21:
					if meta_len != 1 {
						return {}, "invalid MIDI Port meta event"
					}
				}
				if ended {
					break
				}
				continue
			}

			if b == 0xF0 || b == 0xF7 {
				tpos += 1
				running_status = 0
				sys_len, serr := imp_read_vlq(track_bytes, &tpos)
				if serr != "" {
					return {}, serr
				}
				if u64(sys_len) > u64(len(track_bytes) - tpos) {
					return {}, "truncated MIDI SysEx event"
				}
				tpos += int(sys_len)
				continue
			}

			if b >= 0xF0 {
				return {}, "unsupported or invalid MIDI system status byte"
			}

			status: byte
			data1: byte
			if b >= 0x80 {
				status = b
				running_status = b
				tpos += 1
				if tpos >= len(track_bytes) {
					return {}, "truncated MIDI channel message"
				}
				data1 = track_bytes[tpos]
				tpos += 1
			} else {
				if running_status == 0 {
					return {}, "missing MIDI status byte (invalid running status)"
				}
				status = running_status
				data1 = b
				tpos += 1
			}
			if data1 >= 0x80 {
				return {}, "invalid MIDI data byte"
			}

			msg := status & 0xF0
			ch := int(status & 0x0F)

			if expression && msg == 0xD0 {
				if why := imp_expression(
					&channels[ch].expression,
					&expression_count,
					cur_sig,
					msg,
					data1,
					0,
					temp,
				); why != "" {return {}, why}
			}
			if msg == 0xC0 || msg == 0xD0 {
				continue
			}

			if tpos >= len(track_bytes) {
				return {}, "truncated MIDI channel message"
			}
			data2 := track_bytes[tpos]
			tpos += 1
			if data2 >= 0x80 {
				return {}, "invalid MIDI data byte"
			}

			if expression {
				if why := imp_expression(
					&channels[ch].expression,
					&expression_count,
					cur_sig,
					msg,
					data1,
					data2,
					temp,
					imp_gate_order(&channels[ch], msg, data1, data2),
				); why != "" {return {}, why}
			}
			switch msg {
			case 0x80:
				end_sig, err := imp_note_off(&channels[ch], data1, raw_tick, source_ppq)
				if err != "" {
					return {}, err
				}
				if end_sig > max_end_tick {
					max_end_tick = end_sig
				}
			case 0x90:
				if data2 == 0 {
					end_sig, err := imp_note_off(&channels[ch], data1, raw_tick, source_ppq)
					if err != "" {
						return {}, err
					}
					if end_sig > max_end_tick {
						max_end_tick = end_sig
					}
				} else {
					if total_notes >= IMPORT_MAX_NOTES {
						return {}, "MIDI file exceeds 32768 note limit"
					}
					if cur_sig >= model.MAX_TICK {
						return {}, "MIDI note tick exceeds timeline limit"
					}
					end_sig, err := imp_note_on(
						&channels[ch],
						data1,
						data2,
						raw_tick,
						cur_sig,
						source_ppq,
						temp,
					)
					if err != "" {
						return {}, err
					}
					if end_sig > max_end_tick {
						max_end_tick = end_sig
					}
					total_notes += 1
				}
			case 0xB0:
				switch data1 {
				case 64:
					if expression {continue}
					end_sig, err := imp_sustain(&channels[ch], data2 >= 64, raw_tick, source_ppq)
					if err != "" {
						return {}, err
					}
					if end_sig > max_end_tick {
						max_end_tick = end_sig
					}
				case 120:
					end_sig, err := imp_close_all(&channels[ch], raw_tick, source_ppq)
					if err != "" {
						return {}, err
					}
					if end_sig > max_end_tick {
						max_end_tick = end_sig
					}
				case 121:
					end_sig, err := imp_sustain(&channels[ch], false, raw_tick, source_ppq)
					if err != "" {
						return {}, err
					}
					if end_sig > max_end_tick {
						max_end_tick = end_sig
					}
				case 123:
					end_sig, err := imp_release_held(&channels[ch], raw_tick, source_ppq)
					if err != "" {
						return {}, err
					}
					if end_sig > max_end_tick {
						max_end_tick = end_sig
					}
				}
			case 0xA0, 0xE0:
			// Validated and ignored.
			}
		}

		if !ended {
			return {}, "missing MIDI End of Track meta event"
		}
		if track_idx == 0 && track_name != "" {
			song_name = track_name
		}
		for ch in 0 ..< 16 {
			if len(channels[ch].notes) == 0 {
				if len(channels[ch].expression.events) >
				   0 {return {}, "expression requires notes in the same source track and channel"}
				continue
			}
			if len(staged) >= IMPORT_MAX_PARTS {
				return {}, "MIDI file exceeds 128 output track/channel limit"
			}
			append(
				&staged,
				Imp_Staged_Track {
					name = track_name,
					channel = ch,
					source_track = track_idx,
					notes = channels[ch].notes[:],
					expression = channels[ch].expression.events[:],
				},
			)
		}
	}

	if pos != len(data) {
		return {}, "trailing data after MIDI tracks"
	}

	clock, terr := imp_finalize_tempo(tempo, temp)
	if terr != "" {
		return {}, terr
	}
	meters, merr := imp_finalize_meters(signatures, initial_signature, temp)
	if merr != "" {return {}, merr}

	// Copy the validated result into context.allocator only after all checks pass.
	out_tracks: []Track
	if len(staged) > 0 {
		out_tracks = make([]Track, len(staged))
		for st, i in staged {
			notes := make([]Note, len(st.notes))
			for voice, j in st.notes {notes[j] = voice.note}
			name := ""
			if len(st.name) > 0 {
				name = strings.clone(st.name)
			}
			events := slice.clone(st.expression)
			for &e, j in events {e.id = fmt.aprintf("e%d", j)}
			out_tracks[i] = Track {
				expression   = events,
				name         = name,
				channel      = st.channel,
				notes        = notes,
				source_track = st.source_track,
			}
		}
	}
	out_name := ""
	if len(song_name) > 0 {
		out_name = strings.clone(song_name)
	}

	return Song {
			tempo_milli = clock.base_milli,
			tempo_points = slice.clone(clock.points),
			meter = meters.base,
			meter_points = slice.clone(meters.points),
			tracks = out_tracks,
			name = out_name,
			format = format,
			source_ppq = source_ppq,
			end_tick = max_end_tick,
			total_notes = total_notes,
		},
		""
}

@(private = "file")
imp_read_vlq :: proc(data: []byte, pos: ^int) -> (val: u32, err: string) {
	v: u32 = 0
	for i in 0 ..< 4 {
		if pos^ >= len(data) {
			return 0, "truncated MIDI variable-length quantity"
		}
		b := data[pos^]
		pos^ += 1
		v = (v << 7) | u32(b & 0x7F)
		if b & 0x80 == 0 {
			return v, ""
		}
		if i == 3 {
			return 0, "overflowing MIDI variable-length quantity"
		}
	}
	return 0, "overflowing MIDI variable-length quantity"
}

@(private = "file")
imp_to_sig_tick :: proc(raw_tick: i64, source_ppq: int) -> (int, bool) {
	if raw_tick < 0 || source_ppq <= 0 {
		return 0, false
	}
	scaled := (i128(raw_tick) * i128(model.PPQ) + i128(source_ppq) / 2) / i128(source_ppq)
	if scaled < 0 || scaled > i128(model.MAX_TICK) {
		return 0, false
	}
	return int(scaled), true
}

@(private = "file")
imp_us_to_tempo_milli :: proc(us: u32) -> (int, bool) {
	if us == 0 {
		return 0, false
	}
	milli := (u64(60_000_000_000) + u64(us) / 2) / u64(us)
	if milli < 20_000 || milli > 400_000 {
		return 0, false
	}
	return int(milli), true
}

@(private = "file")
imp_record_meter :: proc(signatures: ^map[int]model.Meter, tick: int, m: model.Meter) -> string {
	if tick >= model.MAX_TICK {return "MIDI time signature exceeds timeline limit"}
	if prev, found := signatures^[tick]; found {
		if prev != m {return "conflicting MIDI time signatures at the same Sig tick"}
		return ""
	}
	if tick > 0 && len(signatures^) - int(0 in signatures^) >= model.MAX_METER_POINTS {
		return "too many MIDI meter changes"
	}
	signatures^[tick] = m
	return ""
}

// Format 1 chunks can arrive out of order. A positive high-PPQ tick
// rounding to zero must agree with the explicit or implicit opening.
// Retain even repeated meters at distinct ticks: each starts a new bar.
@(private = "file")
imp_finalize_meters :: proc(
	signatures: map[int]model.Meter,
	initial: bool,
	temp: mem.Allocator,
) -> (
	model.Meter_Map,
	string,
) {
	base := model.resolved_meter(signatures[0])
	if !initial && base != (model.Meter{4, 4}) {
		return {}, "MIDI time signature rounds onto the implicit opening 4/4"
	}
	points := make([]model.Meter_Point, len(signatures) - int(0 in signatures), temp)
	i := 0
	for tick, m in signatures {
		if tick == 0 {continue}
		points[i] = {
			tick        = tick,
			numerator   = m.numerator,
			denominator = m.denominator,
		}
		i += 1
	}
	slice.sort_by(points, proc(a, b: model.Meter_Point) -> bool {return a.tick < b.tick})
	m := model.Meter_Map{base, points}
	if !model.index_meters(m) {return {}, "invalid MIDI meter map"}
	return m, ""
}

@(private = "file")
imp_record_tempo :: proc(t: ^Imp_Tempo, tick: int, at_zero: bool, us: u32) -> string {
	if _, ok := imp_us_to_tempo_milli(us); !ok {
		return "MIDI tempo outside supported range (20..400 BPM)"
	}
	if tick >= model.MAX_TICK {return "MIDI tempo change exceeds timeline limit"}
	if at_zero {t.has_tick0 = true}
	// Compare the exact MIDI values before conversion to milli-BPM. Even
	// different source ticks can land on the same tick at 960 PPQ.
	if prev, found := t.us[tick]; found {
		if prev != us {return "conflicting MIDI tempos at the same Sig tick"}
		return ""
	}
	if tick > 0 && len(t.us) - int(0 in t.us) >= model.MAX_TEMPO_POINTS {
		return "too many MIDI tempo changes"
	}
	t.us[tick] = us
	return ""
}

@(private = "file")
imp_finalize_tempo :: proc(t: Imp_Tempo, temp: mem.Allocator) -> (model.Clock, string) {
	// A high-PPQ change can round to zero. Only after reading every chunk
	// can we decide whether the initial tempo is implicit.
	base := IMPORT_DEFAULT_TEMPO_MILLI
	if t.has_tick0 {
		base, _ = imp_us_to_tempo_milli(t.us[0])
	} else if us, ok := t.us[0]; ok && us != IMPORT_DEFAULT_TEMPO_US {
		return {}, "MIDI tempo change rounds onto the implicit starting tempo"
	}
	points := make([]model.Tempo_Point, len(t.us) - int(0 in t.us), temp)
	i := 0
	for tick, us in t.us {
		if tick == 0 {continue}
		milli, _ := imp_us_to_tempo_milli(us)
		points[i] = {
			tick        = tick,
			tempo_milli = milli,
		}
		i += 1
	}
	slice.sort_by(points, proc(a, b: model.Tempo_Point) -> bool {return a.tick < b.tick})
	c := model.Clock{base, points}
	if !model.index_tempos(c) {return {}, "invalid MIDI tempo map"}
	return c, ""
}

@(private = "file")
imp_finish_note :: proc(
	note: ^Note,
	start_raw: i64,
	end_raw: i64,
	source_ppq: int,
) -> (
	int,
	string,
) {
	end_sig, ok := imp_to_sig_tick(end_raw, source_ppq)
	if !ok {
		return 0, "MIDI note end tick exceeds timeline limit"
	}
	dur := end_sig - note.tick
	if dur < 0 {
		dur = 0
	}
	if end_raw > start_raw && dur == 0 {
		dur = 1
		end_sig = note.tick + 1
	}
	if note.tick + dur > model.MAX_TICK {
		return 0, "MIDI note end tick exceeds timeline limit"
	}
	note.duration = dur
	return end_sig, ""
}

@(private = "file")
imp_push :: proc(ch: ^Imp_Channel, q: ^Imp_Queue, id: int) {
	if q.last == 0 {
		q.first = id
	} else {
		ch.notes[q.last - 1].next = id
	}
	q.last = id
}

@(private = "file")
imp_pop :: proc(ch: ^Imp_Channel, q: ^Imp_Queue) -> int {
	id := q.first
	q.first = ch.notes[id - 1].next
	if q.first == 0 {q.last = 0}
	ch.notes[id - 1].next = 0
	return id
}

@(private = "file")
imp_drain :: proc(
	ch: ^Imp_Channel,
	q: ^Imp_Queue,
	raw_tick: i64,
	source_ppq: int,
) -> (
	max_end: int,
	err: string,
) {
	for q.first != 0 {
		id := imp_pop(ch, q)
		v := &ch.notes[id - 1]
		end, why := imp_finish_note(&v.note, v.start_raw, raw_tick, source_ppq)
		if why != "" {return 0, why}
		max_end = max(max_end, end)
	}
	return max_end, ""
}

// Only actual gate changes constrain controller phases. In particular,
// redundant Note Offs or All Notes Off after CC120 close no more keys.
@(private = "file")
imp_gate_order :: proc(ch: ^Imp_Channel, msg, a, b: u8) -> int {
	if msg == 0x90 && b != 0 {return 3}
	if msg == 0x80 || msg == 0x90 {return 1 if ch.held[a].first != 0 else 0}
	if msg == 0xB0 && (a == 120 || a == 123) {
		for q in ch.held {if q.first != 0 {return 1}}
	}
	return 0
}

@(private = "file")
imp_note_on :: proc(
	ch: ^Imp_Channel,
	key: u8,
	velocity: u8,
	raw_tick: i64,
	cur_sig: int,
	source_ppq: int,
	alloc: mem.Allocator,
) -> (
	int,
	string,
) {
	// Re-strike ends released notes of this pitch, leaving held keys intact.
	end, why := imp_drain(ch, &ch.pedaled[key], raw_tick, source_ppq)
	if why != "" {return 0, why}
	if ch.notes.allocator.procedure == nil {
		ch.notes = make([dynamic]Imp_Voice, 0, 16, alloc)
	}
	append(
		&ch.notes,
		Imp_Voice{note = {cur_sig, int(key), int(velocity), 0}, start_raw = raw_tick},
	)
	imp_push(ch, &ch.held[key], len(ch.notes))
	return max(end, cur_sig), ""
}

@(private = "file")
imp_note_off :: proc(ch: ^Imp_Channel, key: u8, raw_tick: i64, source_ppq: int) -> (int, string) {
	if ch.held[key].first == 0 {return 0, ""}
	id := imp_pop(ch, &ch.held[key])
	if ch.sustain_down {
		imp_push(ch, &ch.pedaled[key], id)
		return 0, ""
	}
	v := &ch.notes[id - 1]
	return imp_finish_note(&v.note, v.start_raw, raw_tick, source_ppq)
}

@(private = "file")
imp_sustain :: proc(
	ch: ^Imp_Channel,
	down: bool,
	raw_tick: i64,
	source_ppq: int,
) -> (
	int,
	string,
) {
	was_down := ch.sustain_down
	ch.sustain_down = down
	if !was_down || down {return 0, ""}
	return imp_close_all(ch, raw_tick, source_ppq, pedaled_only = true)
}

// All Notes Off (CC123) acts as one Note Off per held key, honoring CC64.
@(private = "file")
imp_release_held :: proc(
	ch: ^Imp_Channel,
	raw_tick: i64,
	source_ppq: int,
) -> (
	max_end: int,
	err: string,
) {
	for &q, key in ch.held {
		for q.first != 0 {
			end, why := imp_note_off(ch, u8(key), raw_tick, source_ppq)
			if why != "" {return 0, why}
			max_end = max(max_end, end)
		}
	}
	return max_end, ""
}

@(private = "file")
imp_close_all :: proc(
	ch: ^Imp_Channel,
	raw_tick: i64,
	source_ppq: int,
	pedaled_only := false,
) -> (
	max_end: int,
	err: string,
) {
	if len(ch.notes) == 0 {return 0, ""}
	for &q, key in ch.pedaled {
		if q.first != 0 {
			end, why := imp_drain(ch, &q, raw_tick, source_ppq)
			if why != "" {return 0, why}
			max_end = max(max_end, end)
		}
		if !pedaled_only && ch.held[key].first != 0 {
			end, why := imp_drain(ch, &ch.held[key], raw_tick, source_ppq)
			if why != "" {return 0, why}
			max_end = max(max_end, end)
		}
	}
	return max_end, ""
}

@(private = "file")
imp_sanitize_name :: proc(raw: []byte, alloc: mem.Allocator) -> string {
	buf: [128]byte
	n := 0
	i := 0
	for i < len(raw) {
		r, w := utf8.decode_rune(raw[i:])
		if w <= 0 {
			break
		}
		i += w
		if r == utf8.RUNE_ERROR && w == 1 {
			continue
		}
		if r == '\t' || r == '\r' || r == '\n' {
			r = ' '
		}
		if r < 32 || r == 127 {
			continue
		}
		if n == 0 && r == ' ' {
			continue
		}
		encoded, rw := utf8.encode_rune(r)
		if n + rw > len(buf) {
			break
		}
		copy(buf[n:n + rw], encoded[:rw])
		n += rw
	}
	for n > 0 && buf[n - 1] == ' ' {
		n -= 1
	}
	if n == 0 {
		return ""
	}
	return strings.clone(string(buf[:n]), alloc)
}
