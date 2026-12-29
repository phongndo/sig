package midi_tests

import "../../src/midi"
import be "core:encoding/endian"
import vm "core:mem/virtual"
import "core:testing"

// Read the event bytes after the track name independently of Sig's
// importer, which intentionally skips controllers.
@(private)
performance_track :: proc(data: []byte, track: int) -> string {
	pos := 14
	for i in 0 ..= track {
		if len(data) - pos < 8 || string(data[pos:pos + 4]) != "MTrk" {return ""}
		size := int(be.unchecked_get_u32be(data[pos + 4:pos + 8]))
		pos += 8
		if len(data) - pos < size {return ""}
		if i == track {
			body := data[pos:pos + size]
			if size < 4 || string(body[:3]) != "\x00\xff\x03" {return ""}
			n := int(body[3])
			if n > 127 || n > size - 4 {return ""}
			return string(body[4 + n:])
		}
		pos += size
	}
	return ""
}

@(test)
performance_expression_order :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	notes := []midi.Played_Note{{0, 8, 60, 100, 3}, {8, 4, 60, 81, 3}}
	input := midi.Expression {
		gestures = {
			{0, 2, 0xb3, 1, 77},
			{0, 4, 0xd3, 42, 0},
			{0, 4, 0xe3, 52, 18},
			{8, 6, 0xe3, 0, 64},
			{12, 10, 0xd3, 0, 0},
		},
		edges    = {{3, 5}, {7, 9}},
	}
	data, why := midi.export_performance(notes, 16, 48000, 120000, {}, input)
	if !testing.expect_value(t, why, "") {return}
	// Pressure has one data byte. Both bend bytes and ties survive.
	want :=
		"\x00\xb3\x01\x4d\x00\x93\x3c\x64\x00\xd3\x2a\x00\xe3\x34\x12" +
		"\x08\x83\x3c\x00\x00\xe3\x00\x40\x00\x93\x3c\x51" +
		"\x04\x83\x3c\x00\x00\xd3\x00\x04\xff\x2f\x00"
	testing.expect_value(t, performance_track(data, 1), want)
	song, issue := midi.decode(data)
	testing.expect(t, issue == "" && song.total_notes == 2)
	// Both frames round to tick zero. Frame order still wins over the
	// next block's ordinal, and the gate receives one tick.
	short := []midi.Played_Note{{0, 1, 60, 100, 3}}
	bend := midi.Expression {
		gestures = {{1, 2, 0xe3, 0, 0}},
		edges    = {{511, 3}},
	}
	tiny, err := midi.export_performance(short, 2, 48000, 20000, {}, bend)
	testing.expect_value(t, err, "")
	testing.expect_value(
		t,
		performance_track(tiny, 1),
		"\x00\x93\x3c\x64\x00\xe3\x00\x00\x01\x83\x3c\x00\x00\xff\x2f\x00",
	)
}

@(test)
performance_expression_channels :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	// MIDI 2 has only a controller. Typing gets MIDI 3 with a mirror of
	// the MIDI 1 wheel, even though hardware is also playing MIDI 1.
	notes := []midi.Played_Note{{0, 8, 60, 100, 0}, {0, 8, 64, 80, 16}}
	x := midi.Expression {
		gestures = {{0, 2, 0xe0, 67, 12}, {1, 6, 0xd1, 99, 0}},
		edges    = {{3, 7}, {5, 9}},
	}
	data, err := midi.export_performance(notes, 16, 48000, 120000, {}, x)
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(
		t,
		performance_track(data, 1),
		"\x00\xe0\x43\x0c\x00\x90\x3c\x64\x08\x80\x3c\x00\x08\xff\x2f\x00",
	)
	testing.expect_value(t, performance_track(data, 2), "\x01\xd1\x63\x0f\xff\x2f\x00")
	testing.expect_value(
		t,
		performance_track(data, 3),
		"\x00\xe2\x43\x0c\x00\x92\x40\x50\x08\x82\x40\x00\x08\xff\x2f\x00",
	)
	song, why := midi.decode(data)
	testing.expect(t, why == "" && song.total_notes == 2)
	// If all melodic channels are in use, typing shares MIDI 1. Do not
	// send the same channel its wheel twice across both tracks.
	full := x
	full.gestures = make([]midi.Played_Gesture, 16)
	for &g, i in full.gestures {g = {0, 2, 0xd0 | u8(i), 37, 0}}
	all, problem := midi.export_performance(notes, 16, 48000, 120000, {}, full)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect_value(
		t,
		performance_track(all, 1),
		"\x00\xd0\x25\x00\x90\x3c\x64\x08\x80\x3c\x00\x08\xff\x2f\x00",
	)
	testing.expect_value(
		t,
		performance_track(all, 17),
		"\x00\x90\x40\x50\x08\x80\x40\x00\x08\xff\x2f\x00",
	)
	// Without MIDI 1 notes the original wheel belongs directly to Typing.
	x.edges = x.edges[1:]
	one, issue := midi.export_performance(notes[1:], 16, 48000, 120000, {}, x)
	if !testing.expect_value(t, issue, "") {return}
	testing.expect_value(
		t,
		performance_track(one, 2),
		"\x00\xe0\x43\x0c\x00\x90\x40\x50\x08\x80\x40\x00\x08\xff\x2f\x00",
	)
}

@(test)
performance_expression_limits :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	frames :: 48000 * 600
	notes := make([]midi.Played_Note, midi.MAX_PLAYED_NOTES)
	for &n, i in notes {n = {u32(i * 400), 100, 67, 105, 0}}
	x := midi.Expression {
		gestures = make([]midi.Played_Gesture, midi.MAX_PLAYED_GESTURES),
		edges    = make([][2]u16, len(notes)),
	}
	for &g, i in x.gestures {g = {u32(i * 450), 2, 0xb0, 1, u8(i % 128)}}
	data, err := midi.export_performance(notes, frames, 48000, 400000, {}, x)
	if !testing.expect_value(t, err, "") {return}
	testing.expect(t, len(data) < midi.IMPORT_MAX_BYTES)
	song, why := midi.decode(data)
	testing.expect(t, why == "" && song.total_notes == len(notes))
	// A second copy routed to typing would overflow. The caller can retry
	// the unmodified gates with no expression.
	notes[1].channel = 16
	bad, issue := midi.export_performance(notes, frames, 48000, 400000, {}, x)
	testing.expect(t, bad == nil && issue != "")
	x.edges = x.edges[:1]
	for invalid in ([]midi.Played_Gesture{{0, 0, 0xb0, 64, 0}, {0, 0, 0x90, 60, 0}, {0, 0, 0xd3, 7, 2}, {0, 0, 0xe0, 128, 20}, {0, 0, 0xe0, 76, 255}, {frames, 0, 0xe0, 0, 64}}) {
		x.gestures = []midi.Played_Gesture{invalid}
		out, problem := midi.export_performance(notes[:1], frames, 48000, 120000, {}, x)
		testing.expect(t, out == nil && problem != "")
	}
}
