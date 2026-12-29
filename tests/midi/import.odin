package midi_tests

import "../../src/midi"
import "../../src/model"
import be "core:encoding/endian"
import vm "core:mem/virtual"
import "core:strings"
import "core:testing"

@(private = "file")
imp_put_vlq :: proc(buf: ^[dynamic]byte, val: u32) {
	tmp: [4]byte
	n := 0
	v := val
	tmp[n] = byte(v & 0x7F)
	n += 1
	v >>= 7
	for v > 0 {
		tmp[n] = byte((v & 0x7F) | 0x80)
		n += 1
		v >>= 7
	}
	for i := n - 1; i >= 0; i -= 1 {
		append(buf, tmp[i])
	}
}

@(private = "file")
imp_put_u16be :: proc(buf: ^[dynamic]byte, v: u16) {
	b: [2]byte
	be.unchecked_put_u16be(b[:], v)
	append(buf, ..b[:])
}

@(private = "file")
imp_put_u32be :: proc(buf: ^[dynamic]byte, v: u32) {
	b: [4]byte
	be.unchecked_put_u32be(b[:], v)
	append(buf, ..b[:])
}

@(private = "file")
imp_put_meta :: proc(buf: ^[dynamic]byte, delta: u32, meta_type: byte, payload: []byte) {
	imp_put_vlq(buf, delta)
	append(buf, 0xFF, meta_type)
	imp_put_vlq(buf, u32(len(payload)))
	append(buf, ..payload)
}

@(private = "file")
imp_put_tempo :: proc(buf: ^[dynamic]byte, delta: u32, us: u32) {
	p := [3]byte{byte((us >> 16) & 0xFF), byte((us >> 8) & 0xFF), byte(us & 0xFF)}
	imp_put_meta(buf, delta, 0x51, p[:])
}

@(private = "file")
imp_put_timesig :: proc(buf: ^[dynamic]byte, delta: u32, nn, dd: byte) {
	p := [4]byte{nn, dd, 24, 8}
	imp_put_meta(buf, delta, 0x58, p[:])
}

@(private = "file")
imp_put_eot :: proc(buf: ^[dynamic]byte, delta: u32 = 0) {
	imp_put_meta(buf, delta, 0x2F, nil)
}

@(private = "file")
imp_put_note_on :: proc(buf: ^[dynamic]byte, delta: u32, ch, key, vel: byte) {
	imp_put_vlq(buf, delta)
	append(buf, 0x90 | (ch & 0x0F), key, vel)
}

@(private = "file")
imp_put_note_off :: proc(buf: ^[dynamic]byte, delta: u32, ch, key, vel: byte) {
	imp_put_vlq(buf, delta)
	append(buf, 0x80 | (ch & 0x0F), key, vel)
}

@(private = "file")
imp_put_cc :: proc(buf: ^[dynamic]byte, delta: u32, ch, cc, val: byte) {
	imp_put_vlq(buf, delta)
	append(buf, 0xB0 | (ch & 0x0F), cc, val)
}

@(private = "file")
imp_build_smf :: proc(format, division: u16, tracks: [][]byte) -> []byte {
	buf := make([dynamic]byte, 0, 256)
	append(&buf, ..transmute([]byte)string("MThd"))
	imp_put_u32be(&buf, 6)
	imp_put_u16be(&buf, format)
	imp_put_u16be(&buf, u16(len(tracks)))
	imp_put_u16be(&buf, division)
	for tr in tracks {
		append(&buf, ..transmute([]byte)string("MTrk"))
		imp_put_u32be(&buf, u32(len(tr)))
		append(&buf, ..tr)
	}
	return buf[:]
}

@(test)
import_raw_hex_sequence :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// Hand-assembled raw SMF format 0, 480 PPQ, 120 BPM, 4/4, name "Lead",
	// running status Note On + 0-velocity Note Off on channel 0.
	raw := []byte {
		// MThd len=6, format=0, ntrks=1, division=480 (0x01E0)
		'M',
		'T',
		'h',
		'd',
		0x00,
		0x00,
		0x00,
		0x06,
		0x00,
		0x00,
		0x00,
		0x01,
		0x01,
		0xE0,
		// MTrk len=43 (0x2B)
		'M',
		'T',
		'r',
		'k',
		0x00,
		0x00,
		0x00,
		0x2B,
		// delta=0, FF 03 04 "Lead" (8 bytes)
		0x00,
		0xFF,
		0x03,
		0x04,
		'L',
		'e',
		'a',
		'd',
		// delta=0, FF 51 03 07 A1 20 (500_000 us = 120 BPM) (7 bytes)
		0x00,
		0xFF,
		0x51,
		0x03,
		0x07,
		0xA1,
		0x20,
		// delta=0, FF 58 04 04 02 18 08 (4/4) (8 bytes)
		0x00,
		0xFF,
		0x58,
		0x04,
		0x04,
		0x02,
		0x18,
		0x08,
		// delta=0, 90 3C 64 (C4 vel 100, sets running status 0x90) (4 bytes)
		0x00,
		0x90,
		0x3C,
		0x64,
		// delta=240 (0x81 0x70), running status 90: 40 50 (E4 vel 80) (4 bytes)
		0x81,
		0x70,
		0x40,
		0x50,
		// delta=240 (0x81 0x70), running status 90: 3C 00 (C4 off at raw 480) (4 bytes)
		0x81,
		0x70,
		0x3C,
		0x00,
		// delta=240 (0x81 0x70), running status 90: 40 00 (E4 off at raw 720) (4 bytes)
		0x81,
		0x70,
		0x40,
		0x00,
		// delta=0, FF 2F 00 (End of Track) (4 bytes)
		0x00,
		0xFF,
		0x2F,
		0x00,
	}

	song, err := midi.decode(raw)
	testing.expect_value(t, err, "")
	testing.expect_value(t, song.format, 0)
	testing.expect_value(t, song.source_ppq, 480)
	testing.expect_value(t, song.tempo_milli, 120_000)
	testing.expect_value(t, song.name, "Lead")
	testing.expect_value(t, song.total_notes, 2)
	testing.expect_value(t, song.end_tick, 1440)
	if !testing.expect_value(t, len(song.tracks), 1) {return}

	tr := song.tracks[0]
	testing.expect_value(t, tr.name, "Lead")
	testing.expect_value(t, tr.channel, 0)
	testing.expect_value(t, tr.source_track, 0)
	if !testing.expect_value(t, len(tr.notes), 2) {return}
	testing.expect_value(
		t,
		tr.notes[0],
		midi.Note{tick = 0, key = 60, velocity = 100, duration = 960},
	)
	testing.expect_value(
		t,
		tr.notes[1],
		midi.Note{tick = 480, key = 64, velocity = 80, duration = 960},
	)
}

@(test)
import_format0_multichannel_and_format1_multitrack :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// Format 0 with notes on channels 9 (drums) and 0 (piano), plus ignored messages.
	tr0 := make([dynamic]byte)
	imp_put_meta(&tr0, 0, 0x03, transmute([]byte)string("Groove"))
	imp_put_tempo(&tr0, 0, 468_750) // 128 BPM
	imp_put_timesig(&tr0, 0, 4, 2)
	// Program change (1 data byte) + running status program change, then pitch bend, aftertouch, SysEx.
	imp_put_vlq(&tr0, 0)
	append(&tr0, 0xC0, 0x01, 0x00, 0x02) // PC ch0 = 1, running PC ch0 = 2
	imp_put_vlq(&tr0, 0)
	append(&tr0, 0xD0, 0x20, 0x00, 0x30) // Channel pressure + running
	imp_put_vlq(&tr0, 0)
	append(&tr0, 0xE0, 0x00, 0x40) // Pitch bend
	imp_put_vlq(&tr0, 0)
	append(&tr0, 0xA0, 0x3C, 0x10) // Poly aftertouch
	imp_put_vlq(&tr0, 0)
	append(&tr0, 0xF0, 0x03, 0x7E, 0x7F, 0xF7) // SysEx
	// Notes on ch 9 and ch 0
	imp_put_note_on(&tr0, 0, 9, 36, 127)
	imp_put_note_on(&tr0, 0, 0, 60, 90)
	imp_put_note_off(&tr0, 120, 9, 36, 0)
	imp_put_note_off(&tr0, 360, 0, 60, 64)
	imp_put_eot(&tr0, 0)

	f0 := imp_build_smf(0, 480, [][]byte{tr0[:]})
	s0, err0 := midi.decode(f0)
	testing.expect_value(t, err0, "")
	testing.expect_value(t, s0.tempo_milli, 128_000)
	testing.expect_value(t, s0.name, "Groove")
	if !testing.expect_value(t, len(s0.tracks), 2) {return}
	// Deterministic channel order: 0 then 9.
	testing.expect_value(t, s0.tracks[0].channel, 0)
	testing.expect_value(t, s0.tracks[0].name, "Groove")
	testing.expect_value(t, s0.tracks[0].notes[0], midi.Note{0, 60, 90, 960})
	testing.expect_value(t, s0.tracks[1].channel, 9)
	testing.expect_value(t, s0.tracks[1].name, "Groove")
	testing.expect_value(t, s0.tracks[1].notes[0], midi.Note{0, 36, 127, 240})

	// Format 1: conductor track 0 (no notes), Piano track 1 (ch 0), Empty track 2, Split track 3 (ch 2 & ch 5).
	cond := make([dynamic]byte)
	imp_put_meta(&cond, 0, 0x03, transmute([]byte)string("Song Title"))
	imp_put_tempo(&cond, 0, 428_571) // 140 BPM
	imp_put_timesig(&cond, 0, 4, 2)
	// Logic/Pro Tools style SMPTE offset (ignored) + channel prefix + MIDI port.
	imp_put_meta(&cond, 0, 0x54, []byte{0x21, 0x00, 0x00, 0x00, 0x00})
	imp_put_meta(&cond, 0, 0x20, []byte{0x00})
	imp_put_meta(&cond, 0, 0x21, []byte{0x00})
	imp_put_eot(&cond, 0)

	piano := make([dynamic]byte)
	imp_put_meta(&piano, 0, 0x03, transmute([]byte)string("Piano"))
	imp_put_note_on(&piano, 0, 0, 60, 100)
	imp_put_note_on(&piano, 240, 0, 67, 85)
	imp_put_note_off(&piano, 240, 0, 67, 0) // B ends at 480 before A
	imp_put_note_off(&piano, 480, 0, 60, 0) // A ends at 960
	imp_put_eot(&piano, 0)

	empty_tr := make([dynamic]byte)
	imp_put_meta(&empty_tr, 0, 0x03, transmute([]byte)string("Markers"))
	imp_put_meta(&empty_tr, 960, 0x06, transmute([]byte)string("Chorus"))
	imp_put_eot(&empty_tr, 0)

	split := make([dynamic]byte)
	imp_put_meta(&split, 0, 0x03, transmute([]byte)string("Strings"))
	imp_put_note_on(&split, 0, 5, 55, 70)
	imp_put_note_on(&split, 0, 2, 72, 75)
	imp_put_note_off(&split, 960, 2, 72, 0)
	imp_put_note_off(&split, 0, 5, 55, 0)
	imp_put_eot(&split, 0)

	f1 := imp_build_smf(1, 960, [][]byte{cond[:], piano[:], empty_tr[:], split[:]})
	s1, err1 := midi.decode(f1)
	testing.expect_value(t, err1, "")
	testing.expect_value(t, s1.format, 1)
	testing.expect_value(t, s1.tempo_milli, 140_000)
	testing.expect_value(t, s1.name, "Song Title")
	testing.expect_value(t, s1.total_notes, 4)
	if !testing.expect_value(t, len(s1.tracks), 3) {return}

	// Track 1 ch 0: onset order preserved even though second note ended first.
	testing.expect_value(t, s1.tracks[0].source_track, 1)
	testing.expect_value(t, s1.tracks[0].name, "Piano")
	testing.expect_value(t, s1.tracks[0].channel, 0)
	testing.expect_value(t, s1.tracks[0].notes[0], midi.Note{0, 60, 100, 960})
	testing.expect_value(t, s1.tracks[0].notes[1], midi.Note{240, 67, 85, 240})

	// Track 3 split into ch 2 and ch 5.
	testing.expect_value(t, s1.tracks[1].source_track, 3)
	testing.expect_value(t, s1.tracks[1].name, "Strings")
	testing.expect_value(t, s1.tracks[1].channel, 2)
	testing.expect_value(t, s1.tracks[1].notes[0], midi.Note{0, 72, 75, 960})

	testing.expect_value(t, s1.tracks[2].source_track, 3)
	testing.expect_value(t, s1.tracks[2].name, "Strings")
	testing.expect_value(t, s1.tracks[2].channel, 5)
	testing.expect_value(t, s1.tracks[2].notes[0], midi.Note{0, 55, 70, 960})
}

@(test)
import_note_matching_sustain_and_edge_cases :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tr := make([dynamic]byte)
	// Orphan Note Off ignored cleanly.
	imp_put_note_off(&tr, 0, 0, 60, 0)

	// Stacked same-pitch FIFO matching on ch 0:
	// On 60 at 0 (v=100), On 60 at 240 (v=80), Off 60 at 480 (ends first -> dur 480),
	// Off 60 at 960 (ends second -> dur 720).
	imp_put_note_on(&tr, 0, 0, 60, 100)
	imp_put_note_on(&tr, 240, 0, 60, 80)
	imp_put_note_off(&tr, 240, 0, 60, 0)
	imp_put_note_on(&tr, 480, 0, 60, 0) // 0-velocity Note Off

	// Zero-length MIDI note at tick 960 -> duration 0 (one-shot).
	imp_put_note_on(&tr, 0, 0, 62, 110)
	imp_put_note_off(&tr, 0, 0, 62, 0)

	// Sustain pedal CC64 on ch 1 (at tick 960):
	// - Pedal down at 960
	// - C4 (60) On at 960, Off at 1200 -> sustained
	// - E4 (64) On at 1200, held past pedal up until 2400 -> NOT cut by pedal up!
	// - C4 (60) re-struck at 1440 -> closes prior sustained C4 at 1440 (dur 480)
	// - C4 (60) Off at 1680 -> sustained until pedal up at 1920 (dur 480)
	// - Pedal up at 1920 -> ends sustained C4, leaves held E4 active
	// - E4 (64) Off at 2400 (dur 1200)
	imp_put_cc(&tr, 0, 1, 64, 127)
	imp_put_note_on(&tr, 0, 1, 60, 90)
	imp_put_note_off(&tr, 240, 1, 60, 0) // tick 1200
	imp_put_note_on(&tr, 0, 1, 64, 95) // tick 1200
	imp_put_note_on(&tr, 240, 1, 60, 85) // tick 1440 (re-strike)
	imp_put_note_off(&tr, 240, 1, 60, 0) // tick 1680
	imp_put_cc(&tr, 240, 1, 64, 0) // tick 1920 (pedal up)
	imp_put_note_off(&tr, 480, 1, 64, 0) // tick 2400

	// Unclosed note on ch 2 (starts at 2400, closed by EOT at 3840 -> dur 1440).
	imp_put_note_on(&tr, 0, 2, 48, 100)
	// Channel isolation: Note Off on ch 3 must not affect ch 2; CC64 down on ch 3
	// sustains ch 3's released note until EOT at 3840.
	imp_put_note_off(&tr, 100, 3, 48, 0) // wrong channel for ch 2's note
	imp_put_cc(&tr, 0, 3, 64, 127)
	imp_put_note_on(&tr, 0, 3, 52, 88) // tick 2500
	imp_put_note_off(&tr, 100, 3, 52, 0) // tick 2600 -> sustained until EOT
	imp_put_eot(&tr, 1240) // EOT at 3840

	raw := imp_build_smf(0, 960, [][]byte{tr[:]})
	song, err := midi.decode(raw)
	testing.expect_value(t, err, "")
	testing.expect_value(t, song.end_tick, 3840)
	if !testing.expect_value(t, len(song.tracks), 4) {return}

	// Channel 0: FIFO + zero-length note
	ch0 := song.tracks[0]
	testing.expect_value(t, ch0.channel, 0)
	if !testing.expect_value(t, len(ch0.notes), 3) {return}
	testing.expect_value(t, ch0.notes[0], midi.Note{0, 60, 100, 480})
	testing.expect_value(t, ch0.notes[1], midi.Note{240, 60, 80, 720})
	testing.expect_value(t, ch0.notes[2], midi.Note{960, 62, 110, 0})

	// Channel 1: Sustain pedal behavior
	ch1 := song.tracks[1]
	testing.expect_value(t, ch1.channel, 1)
	if !testing.expect_value(t, len(ch1.notes), 3) {return}
	testing.expect_value(t, ch1.notes[0], midi.Note{960, 60, 90, 480})
	testing.expect_value(t, ch1.notes[1], midi.Note{1200, 64, 95, 1200})
	testing.expect_value(t, ch1.notes[2], midi.Note{1440, 60, 85, 480})

	// Channel 2: Unclosed note closed at EOT (unaffected by ch 3 Note Off)
	ch2 := song.tracks[2]
	testing.expect_value(t, ch2.channel, 2)
	if !testing.expect_value(t, len(ch2.notes), 1) {return}
	testing.expect_value(t, ch2.notes[0], midi.Note{2400, 48, 100, 1440})

	// Channel 3: Sustained note with pedal still down closes at EOT
	ch3 := song.tracks[3]
	testing.expect_value(t, ch3.channel, 3)
	if !testing.expect_value(t, len(ch3.notes), 1) {return}
	testing.expect_value(t, ch3.notes[0], midi.Note{2500, 52, 88, 1340})
}

@(test)
import_sustain_channel_mode_ccs :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tr := make([dynamic]byte)
	// CC121 resets sustain pedal; CC123 releases held notes; CC120 kills all notes immediately.
	imp_put_cc(&tr, 0, 0, 64, 64) // threshold 64 is ON
	imp_put_note_on(&tr, 0, 0, 60, 100)
	imp_put_note_off(&tr, 100, 0, 60, 0) // sustained
	imp_put_cc(&tr, 200, 0, 121, 0) // tick 300: reset controllers -> ends sustained C4 (dur 300)

	imp_put_cc(&tr, 0, 0, 64, 127) // sustain ON at 300
	imp_put_note_on(&tr, 0, 0, 64, 90) // held at 300
	imp_put_cc(&tr, 100, 0, 123, 0) // tick 400: All Notes Off moves held to sustained
	imp_put_cc(&tr, 200, 0, 120, 0) // tick 600: All Sound Off kills sustained E4 (dur 300)
	imp_put_eot(&tr, 0)

	song, err := midi.decode(imp_build_smf(0, 960, [][]byte{tr[:]}))
	testing.expect_value(t, err, "")
	if !testing.expect_value(t, len(song.tracks), 1) {return}
	if !testing.expect_value(t, len(song.tracks[0].notes), 2) {return}
	testing.expect_value(t, song.tracks[0].notes[0], midi.Note{0, 60, 100, 300})
	testing.expect_value(t, song.tracks[0].notes[1], midi.Note{300, 64, 90, 300})
}

@(test)
import_clocks_ppq_and_non_accumulating_rounding :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// 1. PPQ = 384 (1 raw tick = 2.5 Sig ticks).
	// 100 consecutive delta=1 steps must end at exact 250 (not 300 from delta rounding drift).
	tr := make([dynamic]byte)
	for i in 0 ..< 100 {
		imp_put_note_on(&tr, 1 if i > 0 else 0, 0, 60, 100)
		imp_put_note_off(&tr, 0, 0, 60, 0)
	}
	// Plus one note at raw_tick = 100 (after 1 more delta=1 -> raw 100), duration 384 -> 960.
	imp_put_note_on(&tr, 1, 0, 64, 100)
	imp_put_note_off(&tr, 384, 0, 64, 0)
	imp_put_eot(&tr, 0)

	s384, err := midi.decode(imp_build_smf(0, 384, [][]byte{tr[:]}))
	testing.expect_value(t, err, "")
	if !testing.expect_value(t, len(s384.tracks), 1) {return}
	notes := s384.tracks[0].notes
	testing.expect_value(t, notes[0].tick, 0)
	testing.expect_value(t, notes[1].tick, 3) // 2.5 rounds half-up to 3
	testing.expect_value(t, notes[2].tick, 5) // exact 5, not 6!
	testing.expect_value(t, notes[3].tick, 8) // 7.5 -> 8
	testing.expect_value(t, notes[4].tick, 10) // exact 10, not 12!
	testing.expect_value(t, notes[100].tick, 250) // exact 100 * 960 / 384 = 250
	testing.expect_value(t, notes[100].duration, 960) // exact 1 beat

	// 2. Standard and exotic PPQs: 1, 96, 120, 192, 240, 480, 960, 1920, 32767.
	ppqs := []u16{1, 96, 120, 192, 240, 480, 960, 1920, 32767}
	for ppq in ppqs {
		buf := make([dynamic]byte)
		imp_put_note_on(&buf, 0, 0, 60, 100)
		imp_put_note_off(&buf, u32(ppq), 0, 60, 0) // 1 quarter note
		imp_put_eot(&buf, 0)
		s, e := midi.decode(imp_build_smf(0, ppq, [][]byte{buf[:]}))
		testing.expect_value(t, e, "")
		testing.expect_value(t, s.source_ppq, int(ppq))
		testing.expect_value(t, s.tracks[0].notes[0].duration, model.PPQ)
	}

	// 3. Very high PPQ (15360): 1 raw tick non-zero note must clamp to duration 1 (not 0 one-shot).
	hi := make([dynamic]byte)
	imp_put_note_on(&hi, 0, 0, 60, 100)
	imp_put_note_off(&hi, 1, 0, 60, 0)
	imp_put_eot(&hi, 0)
	shi, ehi := midi.decode(imp_build_smf(0, 15360, [][]byte{hi[:]}))
	testing.expect_value(t, ehi, "")
	testing.expect_value(t, shi.tracks[0].notes[0], midi.Note{0, 60, 100, 1})
	testing.expect_value(t, shi.end_tick, 1)
}

@(test)
import_name_sanitization :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// Control chars, NUL terminator, tabs, invalid UTF-8, valid multi-byte UTF-8.
	tr0 := make([dynamic]byte)
	imp_put_meta(
		&tr0,
		0,
		0x03,
		[]byte{' ', '\t', 'C', 'a', 'f', 0xC3, 0xA9, 0xFF, '\r', 'K', 'e', 'y', 's', 0x00, ' '},
	)
	imp_put_note_on(&tr0, 0, 0, 60, 100)
	imp_put_note_off(&tr0, 480, 0, 60, 0)
	imp_put_eot(&tr0, 0)

	// Overlong >128 byte UTF-8 name must truncate cleanly at rune boundary <= 128 bytes.
	tr1 := make([dynamic]byte)
	long_name := strings.repeat("é", 80) // 160 bytes (80 x 2-byte UTF-8 runes)
	imp_put_meta(&tr1, 0, 0x03, transmute([]byte)long_name)
	imp_put_note_on(&tr1, 0, 1, 64, 100)
	imp_put_note_off(&tr1, 480, 1, 64, 0)
	imp_put_eot(&tr1, 0)

	s, err := midi.decode(imp_build_smf(1, 960, [][]byte{tr0[:], tr1[:]}))
	testing.expect_value(t, err, "")
	testing.expect_value(t, s.tracks[0].name, "Café Keys")
	testing.expect(t, model.valid_name(s.tracks[0].name))
	testing.expect_value(t, len(s.tracks[1].name), 128)
	testing.expect(t, model.valid_name(s.tracks[1].name))
}

@(test)
import_tempo_and_meter_validation :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// Default tempo (no FF 51) and default 4/4 (no FF 58), valid empty file (0 notes).
	empty := make([dynamic]byte)
	imp_put_eot(&empty, 0)
	s0, err0 := midi.decode(imp_build_smf(0, 960, [][]byte{empty[:]}))
	testing.expect_value(t, err0, "")
	testing.expect_value(t, s0.tempo_milli, 120_000)
	testing.expect_value(t, s0.meter, model.Meter{4, 4})
	testing.expect_value(t, len(s0.tracks), 0)

	// Boundary valid tempos: 20 BPM (3_000_000 us) and 400 BPM (150_000 us).
	for tc in ([][2]int{{3_000_000, 20_000}, {666_667, 90_000}, {150_000, 400_000}}) {
		tr := make([dynamic]byte)
		imp_put_tempo(&tr, 0, u32(tc[0]))
		imp_put_timesig(&tr, 0, 4, 2)
		imp_put_tempo(&tr, 480, u32(tc[0])) // redundant identical tempo allowed
		imp_put_timesig(&tr, 0, 4, 2) // redundant 4/4 allowed
		imp_put_eot(&tr, 0)
		s, err := midi.decode(imp_build_smf(0, 960, [][]byte{tr[:]}))
		testing.expect_value(t, err, "")
		testing.expect_value(t, s.tempo_milli, tc[1])
		if !testing.expect_value(t, len(s.tempo_points), 1) {return}
		testing.expect_value(t, s.tempo_points[0].tempo_milli, tc[1])
	}

	// Tick 480 switches to 140 BPM after the implicit or explicit opening.
	for explicit in ([2]bool{true, false}) {
		tr := make([dynamic]byte)
		if explicit {imp_put_tempo(&tr, 0, 600_000)}
		imp_put_tempo(&tr, 480, 428_571)
		imp_put_eot(&tr, 0)
		s, err := midi.decode(imp_build_smf(0, 960, {tr[:]}))
		if !testing.expect_value(t, err, "") {return}
		testing.expect_value(t, s.tempo_milli, 100_000 if explicit else 120_000)
		if !testing.expect_value(t, len(s.tempo_points), 1) {return}
		testing.expect_value(t, s.tempo_points[0].tick, 480)
		testing.expect_value(t, s.tempo_points[0].tempo_milli, 140_000)
	}

	// Conflicting tick-0 tempos across two tracks.
	ta := make([dynamic]byte)
	imp_put_tempo(&ta, 0, 500_000)
	imp_put_eot(&ta, 0)
	tb := make([dynamic]byte)
	imp_put_tempo(&tb, 0, 400_000)
	imp_put_eot(&tb, 0)
	_, err := midi.decode(imp_build_smf(1, 960, [][]byte{ta[:], tb[:]}))
	testing.expect(t, strings.contains(err, "tempo"))

	// Out-of-range tempos: 0 us, <20 BPM (19.999 BPM = 3_000_076 us, 10 BPM), >400 BPM.
	for bad_us in ([]u32{0, 3_000_076, 6_000_000, 149_999, 120_000}) {
		tr := make([dynamic]byte)
		imp_put_tempo(&tr, 0, bad_us)
		imp_put_eot(&tr, 0)
		_, e := midi.decode(imp_build_smf(0, 960, [][]byte{tr[:]}))
		testing.expect(t, e != "")
	}

	// Invalid numerators, more than 64 sixteenths, and out-of-range
	// denominator exponents (including a shift wider than the machine word).
	for bad_sig in ([][2]byte{{0, 2}, {17, 4}, {9, 1}, {4, 0}, {4, 5}, {4, 255}}) {
		tr := make([dynamic]byte)
		imp_put_timesig(&tr, 0, bad_sig[0], bad_sig[1])
		imp_put_eot(&tr, 0)
		_, e := midi.decode(imp_build_smf(0, 960, [][]byte{tr[:]}))
		testing.expect(t, strings.contains(e, "time signature"))
	}

	// A signature at the exact track end starts another bar.
	m_change := make([dynamic]byte)
	imp_put_timesig(&m_change, 0, 4, 2)
	imp_put_timesig(&m_change, 3840, 3, 2)
	imp_put_eot(&m_change, 0)
	changed, why := midi.decode(imp_build_smf(0, 960, {m_change[:]}))
	if !testing.expect_value(t, why, "") {return}
	if !testing.expect_value(t, len(changed.meter_points), 1) {return}
	testing.expect_value(t, changed.meter_points[0], model.Meter_Point{3840, 3, 4, 2})
}

@(test)
import_tempo_chunks :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// Format 1. Changes can arrive out of order, once per track. Convert
	// absolute 1920 PPQ ticks half up, just as for the note endpoints.
	a_track, b_track := make([dynamic]byte), make([dynamic]byte)
	imp_put_tempo(&a_track, 1919, 1_000_000)
	imp_put_tempo(&a_track, 1920, 750_000)
	imp_put_eot(&a_track)
	imp_put_tempo(&b_track, 0, 600_000)
	imp_put_note_on(&b_track, 0, 0, 60, 90)
	imp_put_tempo(&b_track, 959, 500_000)
	imp_put_tempo(&b_track, 961, 1_000_000)
	imp_put_note_off(&b_track, 1919, 0, 60, 0)
	imp_put_eot(&b_track)
	for swap in ([2]bool{true, false}) {
		parts := [][]byte{a_track[:], b_track[:]}
		if swap {parts[0], parts[1] = parts[1], parts[0]}
		s, err := midi.decode(imp_build_smf(1, 1920, parts))
		if !testing.expect_value(t, err, "") {return}
		c := model.Clock{s.tempo_milli, s.tempo_points}
		testing.expect(t, model.valid_clock(c))
		testing.expect_value(t, len(c.points), 3)
		testing.expect_value(t, model.tempo_at(c, 479), 100_000)
		testing.expect_value(t, model.tempo_at(c, 480), 120_000)
		testing.expect_value(t, model.tempo_at(c, 960), 60_000)
		testing.expect_value(t, model.tempo_at(c, 1920), 80_000)
		testing.expect_value(t, model.frame(1920, c, 48000), 74_400)
		testing.expect_value(t, s.tracks[0].notes[0].duration, 1920)
	}

	// Reject different µs values even when their milli-BPM rounds equal.
	// Include a collision with the implicit default tempo at the origin.
	for pair in ([][2]u32{{33, 0}, {33, 1}, {1, 0}}) {
		tr := make([dynamic]byte)
		imp_put_tempo(&tr, pair[0], 1_000_000)
		if pair[0] > 1 {imp_put_tempo(&tr, pair[1], 1_000_001)}
		imp_put_eot(&tr)
		_, err := midi.decode(imp_build_smf(0, 32767, {tr[:]}))
		testing.expect(t, strings.contains(err, "tempo"))
	}
}

@(test)
import_tempo_budget :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	tr := make([dynamic]byte)
	for i in 0 ..= model.MAX_TEMPO_POINTS {
		imp_put_tempo(&tr, 1, 500_000 + u32(i))
	}
	imp_put_eot(&tr)
	_, err := midi.decode(imp_build_smf(0, 960, {tr[:]}))
	testing.expect(t, strings.contains(err, "too many MIDI tempo"))
	clear(&tr)
	for _ in 0 ..< 3 {imp_put_cc(&tr, midi.MAX_VLQ, 0, 7, 100)}
	imp_put_tempo(&tr, model.MAX_TICK - 3 * midi.MAX_VLQ, 600_000)
	imp_put_eot(&tr)
	_, err = midi.decode(imp_build_smf(0, 960, {tr[:]}))
	testing.expect(t, strings.contains(err, "timeline"))
}

@(test)
import_constant_meter :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	// Track order must not decide the effective signature. A raw tick of
	// one at 32767 PPQ rounds to zero in Sig, but is a later declaration.
	initial, late, conflict: [dynamic]byte
	imp_put_timesig(&initial, 0, 7, 3)
	imp_put_timesig(&initial, 0, 7, 3)
	imp_put_eot(&initial)
	imp_put_timesig(&late, 1, 7, 3)
	imp_put_eot(&late)
	imp_put_timesig(&conflict, 0, 5, 3)
	imp_put_eot(&conflict)
	for tracks in ([][][]byte{{initial[:], late[:]}, {late[:], initial[:]}}) {
		song, why := midi.decode(imp_build_smf(1, 32767, tracks))
		testing.expect_value(t, why, "")
		testing.expect_value(t, song.meter, model.Meter{7, 8})
	}
	for tracks in ([][][]byte{{late[:]}, {initial[:], conflict[:]}, {late[:], conflict[:]}}) {
		_, why := midi.decode(imp_build_smf(1, 32767, tracks))
		testing.expect(t, strings.contains(why, "time signature"))
	}
}

@(test)
import_meter_order_and_limits :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	// 18 and 34 source ticks both land on tick 1. A repeated signature
	// one tick later still starts bar 3, even in a different chunk.
	varied, late: [dynamic]byte
	imp_put_timesig(&varied, 18, 7, 3)
	imp_put_timesig(&varied, 34, 7, 3)
	imp_put_eot(&varied)
	imp_put_timesig(&late, 34, 7, 3)
	imp_put_timesig(&late, 68, 1, 4)
	imp_put_eot(&late)
	for chunks in ([][][]byte{{varied[:], late[:]}, {late[:], varied[:]}}) {
		s, why := midi.decode(imp_build_smf(1, 32767, chunks))
		if !testing.expect_value(t, why, "") {return}
		m := model.Meter_Map{s.meter, s.meter_points}
		testing.expect(t, model.valid_meters(m))
		testing.expect_value(t, s.meter, model.Meter{4, 4})
		if !testing.expect_value(t, len(m.points), 3) {return}
		testing.expect_value(t, m.points[0], model.Meter_Point{1, 7, 8, 2})
		testing.expect_value(t, m.points[1], model.Meter_Point{2, 7, 8, 3})
		testing.expect_value(t, m.points[2], model.Meter_Point{3, 1, 16, 4})
		testing.expect_value(t, model.grid_tick(m, 1, 1, 1), -1)
		testing.expect_value(t, model.grid_tick(m, 4, 1, 0), 3)
	}
	late[4] = 3
	_, conflict := midi.decode(imp_build_smf(1, 32767, {late[:], varied[:]}))
	testing.expect(t, strings.contains(conflict, "conflicting MIDI time signatures"))

	tr := make([dynamic]byte)
	for _ in 0 ..= model.MAX_METER_POINTS {imp_put_timesig(&tr, 1, 4, 2)}
	imp_put_eot(&tr)
	_, err := midi.decode(imp_build_smf(0, 960, {tr[:]}))
	testing.expect(t, strings.contains(err, "too many MIDI meter changes"))
	clear(&tr)
	for _ in 0 ..< 3 {imp_put_cc(&tr, midi.MAX_VLQ, 0, 7, 100)}
	imp_put_timesig(&tr, model.MAX_TICK - 3 * midi.MAX_VLQ, 4, 2)
	imp_put_eot(&tr)
	_, err = midi.decode(imp_build_smf(0, 960, {tr[:]}))
	testing.expect(t, strings.contains(err, "timeline"))
}

@(test)
import_rejects_malformed_and_leaks_nothing :: proc(t: ^testing.T) {
	// Intentionally runs under the default tracking allocator (no arena)
	// to prove decode makes zero leaked allocations on every error path.
	eot := []byte{0x00, 0xFF, 0x2F, 0x00}

	make_raw :: proc(format, ntrks, div: u16, body: []byte) -> []byte {
		b := make([]byte, 14 + len(body))
		copy(b[0:4], "MThd")
		be.unchecked_put_u32be(b[4:8], 6)
		be.unchecked_put_u16be(b[8:10], format)
		be.unchecked_put_u16be(b[10:12], ntrks)
		be.unchecked_put_u16be(b[12:14], div)
		copy(b[14:], body)
		return b
	}

	make_trk :: proc(payload: []byte) -> []byte {
		b := make([]byte, 8 + len(payload))
		copy(b[0:4], "MTrk")
		be.unchecked_put_u32be(b[4:8], u32(len(payload)))
		copy(b[8:], payload)
		return b
	}

	// Empty, truncated header, wrong magic, wrong header len.
	_, err := midi.decode(nil)
	testing.expect(t, err != "")
	_, err = midi.decode([]byte{'M', 'T', 'h', 'd', 0, 0, 0, 6})
	testing.expect(t, err != "")
	_, err = midi.decode([]byte{'R', 'I', 'F', 'F', 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xE0})
	testing.expect(t, err != "")
	_, err = midi.decode([]byte{'M', 'T', 'h', 'd', 0, 0, 0, 7, 0, 0, 0, 1, 1, 0xE0, 0})
	testing.expect(t, err != "")

	// Unsupported format 2, format 3, format 0 with 2 tracks, 0 tracks.
	{
		trk := make_trk(eot)
		defer delete(trk)
		for tc in ([][3]u16{{2, 1, 480}, {3, 1, 480}, {0, 2, 480}, {1, 0, 480}}) {
			raw := make_raw(tc[0], tc[1], tc[2], trk)
			defer delete(raw)
			_, e := midi.decode(raw)
			testing.expect(t, e != "")
		}
		// SMPTE divisions and PPQ=0.
		for div in ([]u16{0xE728, 0xE820, 0x8000, 0x0000}) {
			raw := make_raw(0, 1, div, trk)
			defer delete(raw)
			_, e := midi.decode(raw)
			testing.expect(t, e != "")
			if div & 0x8000 != 0 {
				testing.expect(t, strings.contains(e, "SMPTE"))
			}
		}
	}

	// Bad chunk tag, truncated chunk length, 0xFFFFFFFF length overflow, trailing bytes.
	{
		bad_tag := []byte{'X', 'T', 'r', 'k', 0, 0, 0, 4, 0, 0xFF, 0x2F, 0}
		raw := make_raw(0, 1, 480, bad_tag)
		defer delete(raw)
		_, e := midi.decode(raw)
		testing.expect(t, e != "")
	}
	{
		huge_len := []byte{'M', 'T', 'r', 'k', 0xFF, 0xFF, 0xFF, 0xFF, 0, 0xFF, 0x2F, 0}
		raw := make_raw(0, 1, 480, huge_len)
		defer delete(raw)
		_, e := midi.decode(raw)
		testing.expect(t, e != "")
	}
	{
		trailing := []byte{'M', 'T', 'r', 'k', 0, 0, 0, 4, 0, 0xFF, 0x2F, 0, 0x00}
		raw := make_raw(0, 1, 480, trailing)
		defer delete(raw)
		_, e := midi.decode(raw)
		testing.expect(t, e != "")
	}

	// Track-internal malformed byte sequences.
	bad_tracks := [][]byte {
		{}, // empty track (missing EOT)
		{0x00, 0x90, 0x3C, 0x64}, // missing EOT
		{0x00, 0xFF, 0x2F, 0x01, 0x00}, // non-zero EOT length
		{0x00, 0xFF, 0x2F, 0x00, 0x00}, // trailing data after EOT
		{0x81}, // truncated VLQ
		{0x81, 0x80, 0x80, 0x80, 0x00, 0xFF, 0x2F, 0x00}, // 5-byte overflowing VLQ
		{0x00, 0x3C, 0x64, 0x00, 0xFF, 0x2F, 0x00}, // running status with no prior status
		// Running status cancelled by Meta event:
		{0x00, 0x90, 0x3C, 0x64, 0x00, 0xFF, 0x01, 0x00, 0x00, 0x3C, 0x00, 0x00, 0xFF, 0x2F, 0x00},
		// Running status cancelled by SysEx:
		{0x00, 0x90, 0x3C, 0x64, 0x00, 0xF0, 0x01, 0xF7, 0x00, 0x3C, 0x00, 0x00, 0xFF, 0x2F, 0x00},
		// High-bit data byte in 1st or 2nd data byte:
		{0x00, 0x90, 0x80, 0x64, 0x00, 0xFF, 0x2F, 0x00},
		{0x00, 0x90, 0x3C, 0x80, 0x00, 0xFF, 0x2F, 0x00},
		// Truncated channel message:
		{0x00, 0x90, 0x3C},
		{0x00, 0xC0},
		// Invalid system common / realtime status bytes in SMF:
		{0x00, 0xF1, 0x00, 0x00, 0xFF, 0x2F, 0x00},
		{0x00, 0xF2, 0x00, 0x00, 0x00, 0xFF, 0x2F, 0x00},
		{0x00, 0xF8, 0x00, 0xFF, 0x2F, 0x00},
		// Malformed meta events:
		{0x00, 0xFF, 0x80, 0x00, 0x00, 0xFF, 0x2F, 0x00}, // meta type >= 0x80
		{0x00, 0xFF, 0x51, 0x02, 0x07, 0xA1, 0x00, 0xFF, 0x2F, 0x00}, // bad tempo len
		{0x00, 0xFF, 0x58, 0x03, 0x04, 0x02, 0x18, 0x00, 0xFF, 0x2F, 0x00}, // bad timesig len
		{0x00, 0xFF, 0x54, 0x04, 0, 0, 0, 0, 0x00, 0xFF, 0x2F, 0x00}, // bad smpte offset len
		{0x00, 0xFF, 0x20, 0x02, 0, 0, 0x00, 0xFF, 0x2F, 0x00}, // bad channel prefix len
		{0x00, 0xFF, 0x21, 0x02, 0, 0, 0x00, 0xFF, 0x2F, 0x00}, // bad midi port len
		{0x00, 0xFF, 0x03, 0x10, 'A', 'B'}, // truncated meta payload
		{0x00, 0xF0, 0x10, 0x01, 0x02}, // truncated SysEx
		// Different values on the same nonzero tick, after staging the map.
		{1, 0xFF, 0x51, 3, 7, 0xA1, 0x20, 0, 0xFF, 0x51, 3, 7, 0xA1, 0x21, 0, 0xFF, 0x2F, 0},
		// Timeline overflow via repeated huge VLQ deltas:
		{
			0xFF,
			0xFF,
			0xFF,
			0x7F,
			0xB0,
			0x07,
			0x40,
			0xFF,
			0xFF,
			0xFF,
			0x7F,
			0xB0,
			0x07,
			0x40,
			0xFF,
			0xFF,
			0xFF,
			0x7F,
			0xB0,
			0x07,
			0x40,
			0xFF,
			0xFF,
			0xFF,
			0x7F,
			0xB0,
			0x07,
			0x40,
			0x00,
			0xFF,
			0x2F,
			0x00,
		},
	}
	for payload in bad_tracks {
		trk := make_trk(payload)
		raw := make_raw(0, 1, 960, trk)
		_, e := midi.decode(raw)
		testing.expect(t, e != "")
		delete(raw)
		delete(trk)
	}
}

@(test)
import_limits_notes_tracks_events_bytes_and_timeline :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// 1. Byte limit (> 1 MiB rejected).
	oversized := make([]byte, midi.IMPORT_MAX_BYTES + 1)
	_, err := midi.decode(oversized)
	testing.expect(t, err != "")

	// 2. Accept a full project of notes and reject even one extra.
	build_n_notes :: proc(count: int) -> []byte {
		tr := make([dynamic]byte, 0, count * 8 + 8)
		for i in 0 ..< count {
			imp_put_note_on(&tr, 1 if i > 0 else 0, 0, byte(36 + (i % 48)), 100)
			imp_put_note_off(&tr, 1, 0, byte(36 + (i % 48)), 0)
		}
		imp_put_eot(&tr, 0)
		return imp_build_smf(0, 960, [][]byte{tr[:]})
	}
	s_ok, err_ok := midi.decode(build_n_notes(midi.IMPORT_MAX_NOTES))
	testing.expect_value(t, err_ok, "")
	testing.expect_value(t, s_ok.total_notes, midi.IMPORT_MAX_NOTES)

	_, err_many := midi.decode(build_n_notes(midi.IMPORT_MAX_NOTES + 1))
	testing.expect(t, strings.contains(err_many, "65536"))

	// 3. Source track limit (257 MTrk chunks accepted including conductor).
	empty := []byte{0x00, 0xFF, 0x2F, 0x00}
	chunks := make([][]byte, midi.IMPORT_MAX_TRACKS + 1)
	for i in 0 ..< len(chunks) {
		chunks[i] = empty
	}
	_, allowed := midi.decode(imp_build_smf(1, 960, chunks[:midi.IMPORT_MAX_TRACKS]))
	testing.expect_value(t, allowed, "")
	_, err_trks := midi.decode(imp_build_smf(1, 960, chunks))
	testing.expect(t, strings.contains(err_trks, "257"))

	// 4. Output (source_track, channel) limit: 16*16 = 256 succeeds; 17*16 = 272 rejected.
	all_ch := make([dynamic]byte)
	for ch in 0 ..< 16 {
		imp_put_note_on(&all_ch, 0, byte(ch), 60, 100)
		imp_put_note_off(&all_ch, 10, byte(ch), 60, 0)
	}
	imp_put_eot(&all_ch, 0)

	tracks_16 := make([][]byte, 16)
	for i in 0 ..< 16 {tracks_16[i] = all_ch[:]}
	s256, err256 := midi.decode(imp_build_smf(1, 960, tracks_16))
	testing.expect_value(t, err256, "")
	testing.expect_value(t, len(s256.tracks), 256)

	tracks_17 := make([][]byte, 17)
	for i in 0 ..< 17 {tracks_17[i] = all_ch[:]}
	_, err272 := midi.decode(imp_build_smf(1, 960, tracks_17))
	testing.expect(t, strings.contains(err272, "256"))

	// 5. Event limit (even with 0 notes).
	ev_tr := make([dynamic]byte, 0, midi.IMPORT_MAX_EVENTS * 2 + 8)
	imp_put_vlq(&ev_tr, 0)
	append(&ev_tr, 0xC0, 0x00) // Program Change sets running status
	for _ in 0 ..< midi.IMPORT_MAX_EVENTS - 2 {
		append(&ev_tr, 0x00, 0x00) // 2 bytes per running PC event
	}
	imp_put_eot(&ev_tr, 0)
	_, at_limit := midi.decode(imp_build_smf(0, 960, [][]byte{ev_tr[:]}))
	testing.expect_value(t, at_limit, "")
	resize(&ev_tr, len(ev_tr) - 4)
	append(&ev_tr, 0x00, 0x00)
	imp_put_eot(&ev_tr, 0)
	_, err_ev := midi.decode(imp_build_smf(0, 960, [][]byte{ev_tr[:]}))
	testing.expect(t, strings.contains(err_ev, "event"))

	// 6. Timeline boundary: note at MAX_TICK-1 with dur 1 succeeds; note at MAX_TICK rejected.
	build_at_tick :: proc(target_tick: int, dur: u32) -> []byte {
		tr := make([dynamic]byte)
		rem := target_tick
		for rem > 0x0FFFFFFF {
			imp_put_cc(&tr, 0x0FFFFFFF, 0, 7, 100)
			rem -= 0x0FFFFFFF
		}
		imp_put_note_on(&tr, u32(rem), 0, 60, 100)
		imp_put_note_off(&tr, dur, 0, 60, 0)
		imp_put_eot(&tr, 0)
		return imp_build_smf(0, 960, [][]byte{tr[:]})
	}
	s_max, err_max := midi.decode(build_at_tick(model.MAX_TICK - 1, 1))
	testing.expect_value(t, err_max, "")
	testing.expect_value(t, s_max.tracks[0].notes[0], midi.Note{model.MAX_TICK - 1, 60, 100, 1})
	testing.expect_value(t, s_max.end_tick, model.MAX_TICK)

	_, err_over := midi.decode(build_at_tick(model.MAX_TICK, 0))
	testing.expect(t, strings.contains(err_over, "timeline"))
}

@(test)
import_roundtrip_with_encode :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p := model.Project {
		name        = "Roundtrip",
		tempo_milli = 126_500,
		tracks      = []model.Track{{id = "t1", name = "Keys"}},
		samples     = []model.Sample{{id = "s1", name = "Rhodes"}},
		patterns    = []model.Pattern {
			{
				id = "p1",
				name = "Main",
				length = model.BAR,
				notes = []model.Note {
					{id = "n1", sample = "s1", tick = 0, key = 60, velocity = 100, duration = 480},
					{id = "n2", sample = "s1", tick = 960, key = 64, velocity = 90, duration = 0},
					{
						id = "n3",
						sample = "s1",
						tick = 1920,
						key = 67,
						velocity = 110,
						duration = 960,
					},
				},
			},
		},
		clips       = []model.Clip{{id = "c1", track = "t1", pattern = "p1", tick = 0}},
	}
	raw, warnings, enc_err := midi.encode(&p, 240)
	testing.expect_value(t, enc_err, "")
	testing.expect_value(t, warnings, 0)

	song, dec_err := midi.decode(raw)
	testing.expect_value(t, dec_err, "")
	testing.expect_value(t, song.name, "Roundtrip")
	testing.expect_value(t, song.tempo_milli, 126_500)
	testing.expect_value(t, song.format, 1)
	testing.expect_value(t, song.source_ppq, model.PPQ)
	if !testing.expect_value(t, len(song.tracks), 1) {return}
	testing.expect_value(t, song.tracks[0].name, "Keys / Rhodes")
	testing.expect_value(t, song.tracks[0].channel, 0)
	if !testing.expect_value(t, len(song.tracks[0].notes), 3) {return}
	testing.expect_value(t, song.tracks[0].notes[0], midi.Note{0, 60, 100, 480})
	testing.expect_value(t, song.tracks[0].notes[1], midi.Note{960, 64, 90, 240})
	testing.expect_value(t, song.tracks[0].notes[2], midi.Note{1920, 67, 110, 960})
}

@(test)
dense_fifo_and_pedal :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	N :: midi.IMPORT_MAX_NOTES - 2
	tr := make([dynamic]byte, 0, 4 * midi.IMPORT_MAX_EVENTS)
	for i in 0 ..< N {
		imp_put_note_on(&tr, 0, 15, 127, byte(1 + i % 127))
	}
	// Overlapping unisons release FIFO. Sustain the rest, then send
	// thousands of redundant All Notes Off messages with the pedal down.
	for _ in 0 ..< N / 2 {imp_put_note_off(&tr, 1, 15, 127, 0)}
	imp_put_note_on(&tr, 0, 15, 0, 90)
	imp_put_cc(&tr, 0, 15, 64, 127)
	for _ in 0 ..< N {imp_put_cc(&tr, 0, 15, 123, 0)}
	imp_put_note_on(&tr, 10, 15, 127, 100)
	imp_put_cc(&tr, 20, 15, 121, 0)
	imp_put_cc(&tr, 30, 15, 120, 0)
	imp_put_eot(&tr, 1)

	song, why := midi.decode(imp_build_smf(0, 960, [][]byte{tr[:]}))
	if !testing.expect_value(t, why, "") {return}
	if !testing.expect_value(t, len(song.tracks), 1) {return}
	got := song.tracks[0].notes
	if !testing.expect_value(t, len(got), N + 2) {return}
	for n, i in got[:N] {
		duration := i + 1 if i < N / 2 else N / 2 + 10
		if !testing.expect_value(t, n, midi.Note{0, 127, 1 + i % 127, duration}) {return}
	}
	testing.expect_value(t, got[N], midi.Note{N / 2, 0, 90, 30})
	testing.expect_value(t, got[N + 1], midi.Note{N / 2 + 10, 127, 100, 50})
}

@(test)
expression_import_ties_and_limits :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// Interleaved attacks and releases within a tie group cannot be
	// represented by one of the three phases, even after rounding.
	for body in ([][]byte {
			{0, 0x90, 60, 120, 0, 0xd0, 1, 0, 0x90, 63, 100, 1, 0xff, 47, 0},
			{0, 0x90, 60, 120, 0, 63, 100, 1, 0x80, 60, 0, 0, 0xb0, 64, 100, 0, 0x80, 63, 0, 1, 0xff, 47, 0},
			{0, 0x90, 60, 120, 1, 0xe0, 1, 2, 1, 0x90, 64, 120, 127, 0xff, 47, 0},
			{0, 0xb1, 1, 64, 0, 0x90, 60, 100, 127, 0xff, 47, 0}, // controller-only channel
		}) {
		data := imp_build_smf(0, 32767, {body})
		_, why := midi.decode(data, true)
		testing.expect(t, why != "")
		_, legacy := midi.decode(data)
		testing.expect_value(t, legacy, "")
	}
	// An unfinished pedal needs space for the EOT cleanup as well.
	buf := make([dynamic]byte)
	imp_put_note_on(&buf, 0, 1, 60, 90)
	for i in 0 ..< model.MAX_EXPRESSION_EVENTS - 2 {imp_put_cc(&buf, 1, 1, 1, byte(i % 128))}
	imp_put_cc(&buf, 1, 1, 64, 100)
	imp_put_note_off(&buf, 1, 1, 60, 0)
	at := len(buf)
	imp_put_eot(&buf, 2)
	song, ok := midi.decode(imp_build_smf(0, 960, {buf[:]}), true)
	if !testing.expect_value(t, ok, "") {return}
	events := song.tracks[0].expression
	if !testing.expect_value(t, len(events), model.MAX_EXPRESSION_EVENTS) {return}
	last := events[len(events) - 1]
	testing.expect(t, last.kind == "sustain" && last.value == 0 && last.tick == song.end_tick)
	testing.expect_value(t, song.tracks[0].notes[0].duration, song.end_tick - 2)
	resize(&buf, at)
	imp_put_cc(&buf, 1, 1, 1, 60)
	imp_put_eot(&buf, 1)
	_, err := midi.decode(imp_build_smf(0, 960, {buf[:]}), true)
	testing.expect(t, err != "")
}

@(test)
expression_all_sound_off :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	// Hold one note via CC123 and keep the other physically down. CC120
	// must end both, without resetting the pedal or modulation. The new
	// strike on the same tick should sustain until CC121 resets both.
	tr := make([dynamic]byte)
	imp_put_cc(&tr, 0, 15, 64, 91)
	imp_put_cc(&tr, 0, 15, 1, 127)
	imp_put_note_on(&tr, 0, 15, 60, 100)
	imp_put_cc(&tr, 2, 15, 123, 0)
	imp_put_note_on(&tr, 2, 15, 62, 100)
	imp_put_cc(&tr, 1, 15, 120, 0)
	// Redundant offs after a panic no longer have physical gates.
	imp_put_note_off(&tr, 0, 15, 62, 0)
	imp_put_note_on(&tr, 0, 15, 60, 0)
	imp_put_cc(&tr, 0, 15, 123, 0)
	imp_put_note_on(&tr, 0, 15, 60, 100)
	imp_put_note_off(&tr, 2, 15, 60, 0)
	imp_put_cc(&tr, 2, 15, 121, 0)
	imp_put_eot(&tr, 3)
	file := imp_build_smf(0, 960, {tr[:]})
	baked, err := midi.decode(file)
	if !testing.expect_value(t, err, "") {return}
	raw, why := midi.decode(file, true)
	if !testing.expect_value(t, why, "") {return}
	part := raw.tracks[0]
	if !testing.expect_value(t, len(part.notes), 3) ||
	   !testing.expect_value(t, len(part.expression), 6) {return}
	testing.expect_value(
		t,
		part.expression[2],
		model.Expression_Event{"e2", "sustain", "attack", 5, 0},
	)
	testing.expect_value(
		t,
		part.expression[3],
		model.Expression_Event{"e3", "sustain", "attack", 5, 91},
	)
	testing.expect_value(
		t,
		part.expression[5],
		model.Expression_Event{"e5", "mod", "before", 9, 0},
	)
	p := base_project()
	p.tracks[0].midi_channel = 16
	pat := &p.patterns[0]
	pat.length, pat.expression = raw.end_tick, part.expression
	pat.notes = make([]model.Note, 3)
	physical, held := [3]int{2, 1, 2}, [3]int{5, 1, 4}
	ids := [3]string{"a", "b", "c"}
	for n, i in part.notes {
		testing.expect_value(t, n.duration, physical[i])
		testing.expect_value(t, baked.tracks[0].notes[i].duration, held[i])
		pat.notes[i] = {ids[i], "s1", n.tick, n.key, n.velocity, n.duration, ""}
	}
	p.clips = {{"gap", "t1", "p1", 27, false}, {"next", "t1", "p1", 12, false}, p.clips[0]}
	wire, overlaps, error := midi.encode(&p, 240)
	if !testing.expect(t, error == "" && overlaps == 0) {return}
	again, issue := midi.decode(wire)
	if !testing.expect_value(t, issue, "") {return}
	notes := again.tracks[0].notes
	if !testing.expect_value(t, len(notes), 9) {return}
	starts := [3]int{0, 12, 27}
	for n, i in notes {
		expected := baked.tracks[0].notes[i % 3]
		expected.tick += starts[i / 3]
		testing.expect_value(t, n, expected)
	}
}

@(test)
expression_panic_rounding_and_budget :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	// At high PPQ this gate becomes one Sig tick. Restoring a down
	// pedal at tick zero would catch its release a tick after CC120.
	for pedal in ([2]byte{63, 64}) {
		tr := make([dynamic]byte)
		imp_put_cc(&tr, 0, 0, 64, pedal)
		imp_put_note_on(&tr, 0, 0, 60, 127)
		imp_put_cc(&tr, 1, 0, 120, 0)
		imp_put_eot(&tr, 32767)
		file := imp_build_smf(0, 32767, {tr[:]})
		song, why := midi.decode(file)
		if !testing.expect_value(t, why, "") {return}
		testing.expect_value(t, song.tracks[0].notes[0].duration, 1)
		result, err := midi.decode(file, true)
		if pedal == 64 {
			testing.expect(t, strings.contains(err, "All Sound Off"))
		} else if testing.expect_value(t, err, "") {
			testing.expect_value(t, len(result.tracks[0].expression), 1)
		}
	}
	// Reserve room for a pedal down, lift, restore, and track-end lift.
	tr := make([dynamic]byte)
	imp_put_note_on(&tr, 0, 0, 60, 127)
	for _ in 0 ..< model.MAX_EXPRESSION_EVENTS - 4 {imp_put_cc(&tr, 0, 0, 1, 0)}
	imp_put_cc(&tr, 1, 0, 64, 64)
	imp_put_cc(&tr, 1, 0, 120, 0)
	at := len(tr)
	imp_put_eot(&tr, 3)
	song, why := midi.decode(imp_build_smf(0, 960, {tr[:]}), true)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, len(song.tracks[0].expression), model.MAX_EXPRESSION_EVENTS)
	resize(&tr, at)
	imp_put_cc(&tr, 1, 0, 1, 0)
	imp_put_eot(&tr, 2)
	_, err := midi.decode(imp_build_smf(0, 960, {tr[:]}), true)
	testing.expect(t, strings.contains(err, "16384"))
}
