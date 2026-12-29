package midi_tests

import "../../src/midi"
import "../../src/model"
import vm "core:mem/virtual"
import "core:slice"
import "core:testing"

@(test)
performance_channels_and_fifo :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	// Unsorted completion order, overlapping same-pitch voices, two taps
	// sharing a sample and a retrigger exactly when both taps release.
	notes := [?]midi.Played_Note {
		{25, 25, 60, 65, 0},
		{0, 200, 60, 50, 0},
		{100, 0, 62, 90, 0},
		{100, 0, 62, 35, 0},
		{101, 1, 62, 80, 0},
		{48, 70, 60, 127, 16},
		{50, 2000, 0, 1, 15},
	}
	before := notes
	data, why := midi.export_performance(notes[:], 1000, 48_000, 120_000, {7, 8})
	if !testing.expect_value(t, why, "") {return}
	testing.expect(t, notes == before)
	smf, err := parse_smf(data)
	if !testing.expect_value(t, err, "") {return}
	if !testing.expect(t, smf.format == 1 && smf.ntrks == 4 && smf.division == 24_000) {return}
	names := [4]string{"Performance", "MIDI 1", "MIDI 16", "Typing"}
	for track, i in smf.tracks {
		testing.expect_value(t, track.name, names[i])
		testing.expect_value(t, track.events[len(track.events) - 1].tick, 1000)
	}
	clock := smf.tracks[0].events
	if !testing.expect_value(t, len(clock), 4) {return}
	testing.expect_value(t, clock[1].tempo_us, 500_000)
	testing.expect_value(t, clock[2].time_sig, [4]u8{7, 3, 12, 8})
	events := smf.tracks[1].events
	if !testing.expect_value(t, len(events), 12) {return}
	at := [10]int{0, 25, 50, 100, 100, 101, 101, 101, 102, 200}
	velocity := [10]u8{50, 65, 0, 90, 35, 0, 0, 80, 0, 0}
	for ev, i in events[1:11] {
		testing.expect_value(t, ev.tick, at[i])
		vel := velocity[i]
		testing.expect_value(t, ev.velocity, vel)
		testing.expect_value(
			t,
			ev.kind,
			SMF_Event_Kind.Note_On if vel != 0 else SMF_Event_Kind.Note_Off,
		)
	}
	// Hardware and typing retain independent, named tracks. With MIDI 1
	// occupied the typing keyboard takes the first free melodic channel.
	song, issue := midi.decode(data)
	if !testing.expect_value(t, issue, "") {return}
	if !testing.expect(t, len(song.tracks) == 3 && song.total_notes == len(notes)) {return}
	testing.expect(
		t,
		song.source_ppq == 24000 && song.tempo_milli == 120000 && song.end_tick == 40,
	)
	testing.expect_value(t, song.meter, model.Meter{7, 8})
	testing.expect(
		t,
		song.tracks[0].channel == 0 && song.tracks[1].channel == 15 && song.tracks[2].channel == 1,
	)
	testing.expect_value(t, song.tracks[1].notes[0], midi.Note{2, 0, 1, 38})
	testing.expect_value(t, song.tracks[2].notes[0], midi.Note{2, 60, 127, 3})
	// FIFO pairs release 50 with onset 0, then release 200 with onset 25.
	keys := song.tracks[0].notes
	if !testing.expect_value(t, len(keys), 5) {return}
	testing.expect_value(t, keys[0], midi.Note{0, 60, 50, 2})
	testing.expect_value(t, keys[1], midi.Note{1, 60, 65, 7})
	for key in keys[2:] {testing.expect_value(t, key.duration, 1)}
}

@(test)
performance_clock_and_take_edges :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	// Tick expectations were computed as exact rationals using the stored
	// integer microseconds per quarter. Cover half-up ties, end clipping,
	// minimum duration and multi-byte deltas at both extremes of tempo.
	for tc in ([]struct {
			rate, tempo, frames: int,
			start, duration, us: u32,
			on, off, last:       int,
		}{{48000, 60000, 200, 1, 3, 1000000, 1, 2, 100}, {192000, 20000, 1, 0, 0, 3000000, 0, 1, 1}, {192000, 20000, 115200000, 115199999, 1, 3000000, 4799999, 4800000, 4800000}, {192000, 400000, 115200000, 115199750, max(u32), 150000, 95999792, 96000000, 96000000}, {8000, 400000, 4800000, 4799750, 249, 150000, 95995000, 95999980, 96000000}, {44100, 123456, 26460000, 26459750, 249, 486003, 29629167, 29629446, 29629447}}) {
		note := [1]midi.Played_Note{{tc.start, tc.duration, 127, 127, 0}}
		data, why := midi.export_performance(note[:], tc.frames, tc.rate, tc.tempo, {})
		if !testing.expect_value(t, why, "") {return}
		smf, err := parse_smf(data)
		if !testing.expect_value(t, err, "") {return}
		if !testing.expect(
			t,
			len(smf.tracks) == 2 &&
			len(smf.tracks[0].events) == 4 &&
			len(smf.tracks[1].events) == 4,
		) {return}
		clock, keys := smf.tracks[0].events, smf.tracks[1].events
		testing.expect_value(t, clock[1].tempo_us, tc.us)
		testing.expect_value(t, clock[2].time_sig, [4]u8{4, 2, 24, 8})
		testing.expect_value(t, clock[3].tick, tc.last)
		testing.expect_value(t, keys[3].tick, tc.last)
		testing.expect_value(t, keys[1].tick, tc.on)
		testing.expect_value(t, keys[2].tick, tc.off)
	}
}

@(test)
performance_dense_unisons :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	notes := make([]midi.Played_Note, 32768)
	for &note, i in notes {note = {0, 0, 44, u8(i % 127 + 1), u8(i % 17)}}
	data, why := midi.export_performance(notes, 48000 * 600, 48000, 120000, {})
	if !testing.expect_value(t, why, "") {return}
	repeat, issue := midi.export_performance(notes, 48000 * 600, 48000, 120000, {})
	if !testing.expect(t, issue == "" && slice.equal(data, repeat) && len(data) < 1 << 20) {return}
	// Check all 17 lanes and the full ten-minute duration in Sig as well
	// as every attack and release with the independent SMF reader.
	song, result := midi.decode(data)
	if !testing.expect_value(t, result, "") {return}
	if !testing.expect_value(t, len(song.tracks), 17) {return}
	testing.expect_value(t, song.total_notes, len(notes))
	testing.expect_value(t, song.end_tick, 600 * 2 * model.PPQ)
	smf, err := parse_smf(data)
	if !testing.expect_value(t, err, "") {return}
	if !testing.expect_value(t, len(smf.tracks), 18) {return}
	for track, i in smf.tracks[1:] {
		count := (len(notes) - i + 16) / 17
		if !testing.expect_value(t, len(track.events), 2 * count + 2) {return}
		if !testing.expect_value(t, len(song.tracks[i].notes), count) {return}
		for j in 0 ..< count {
			on, off := track.events[1 + j], track.events[1 + count + j]
			got := song.tracks[i].notes[j]
			if on.tick != 0 ||
			   got != (midi.Note{0, 44, int(on.velocity), 1}) ||
			   off.tick != 1 ||
			   on.kind != .Note_On ||
			   off.kind != .Note_Off ||
			   on.channel != u8(i % 16) ||
			   off.channel != on.channel ||
			   on.velocity != notes[i + 17 * j].velocity ||
			   on.key != 44 ||
			   off.key != 44 {
				testing.expect(t, false, "wrong channel, order or time in dense performance")
				return
			}
		}
	}
}

@(test)
performance_invalid_inputs :: proc(t: ^testing.T) {
	valid := [1]midi.Played_Note{{0, 1, 0, 1, 0}}
	check :: proc(
		t: ^testing.T,
		notes: []midi.Played_Note,
		frames := 1,
		rate := 48000,
		tempo := 120000,
		meter := model.Meter{},
	) {
		data, why := midi.export_performance(notes, frames, rate, tempo, meter)
		testing.expect(t, data == nil && why != "")
	}
	check(t, nil)
	too_many := make([]midi.Played_Note, midi.MAX_PLAYED_NOTES + 1)
	defer delete(too_many)
	for &note in too_many {note = valid[0]}
	check(t, too_many)
	for bad in ([]midi.Played_Note{{1, 1, 0, 1, 0}, {max(u32), 1, 0, 1, 0}, {0, 1, 128, 1, 0}, {0, 1, 0, 0, 0}, {0, 1, 0, 128, 0}, {0, 1, 0, 1, 17}}) {
		notes := [2]midi.Played_Note{valid[0], bad}
		check(t, notes[:])
	}
	for f in ([]int{-1, 0, 48000 * 600 + 1, max(int)}) {check(t, valid[:], frames = f)}
	for r in ([]int{min(int), 7999, 192001, max(int)}) {check(t, valid[:], rate = r)}
	for tempo in ([]int{min(int), 19999, 400001, max(int)}) {check(t, valid[:], tempo = tempo)}
	for m in ([]model.Meter{{7, 0}, {0, 4}, {7, 3}, {17, 4}, {9, 2}}) {check(t, valid[:], meter = m)}
}

@(test)
performance_project_clock :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	// At 60 BPM one project tick spans 50 frames. Exercise every frame
	// remainder, including half-ticks, through the full import budget.
	notes := make([]midi.Played_Note, midi.MAX_PLAYED_NOTES)
	for &n, i in notes {n = {u32(i * 77), 53, 72, 101, 9}}
	frames := int(notes[len(notes) - 1].start_frame) + 50
	data, why := midi.export_performance(notes, frames, 48_000, 60_000, {3, 4})
	if !testing.expect_value(t, why, "") {return}
	song, issue := midi.decode(data)
	if !testing.expect_value(t, issue, "") {return}
	if !testing.expect(
		t,
		len(song.tracks) == 1 && len(song.tracks[0].notes) == len(notes),
	) {return}
	testing.expect(t, song.tracks[0].channel == 9 && song.end_tick == (frames + 25) / 50)
	for note, i in song.tracks[0].notes {
		frame := int(notes[i].start_frame)
		end := min(frames, frame + 53)
		start_tick := (frame + 25) / 50
		end_tick := (end + 25) / 50
		if !testing.expect(
			t,
			note.tick == start_tick && note.duration == end_tick - start_tick,
		) {return}
		if !testing.expect(
			t,
			abs(model.frame(note.tick, song.tempo_milli, 48000) - frame) <= 25,
		) {return}
	}
}
