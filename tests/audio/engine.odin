package audio_tests

import "../../src/audio"
import "../../src/model"
import le "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

project :: proc(t: ^testing.T, pcm: []byte) -> (p: model.Project, root: string) {
	dir, err := os.mkdir_temp("", "sig audio test-*", context.allocator)
	assert(err == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", dir)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/pulse.wav", dir), pcm) == nil)
	p = {
		name        = "Check",
		tempo_milli = 120000,
		tracks      = make([]model.Track, 1),
		patterns    = make([]model.Pattern, 1),
		samples     = make([]model.Sample, 1),
		clips       = make([]model.Clip, 1),
	}
	p.samples[0].id = "pulse"
	p.tracks[0].id = "source"
	p.clips[0] = {"c", "source", "pattern", 0, false}
	p.patterns[0] = {
		id     = "pattern",
		length = 100,
		notes  = make([]model.Note, 1),
	}
	p.patterns[0].notes[0] = {"n", "pulse", 0, 60, 127, 0, ""}
	return p, dir
}

@(test)
exact_onsets_mix_export :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	// Independent PCM16 impulse, amplitude 1/2, one sample.
	raw := audio.fixture()[:46]
	le.unchecked_put_u32le(raw[4:], 38)
	le.unchecked_put_u32le(raw[40:], 2)
	le.unchecked_put_u16le(raw[44:], 16384)
	p, root := project(t, raw)
	defer os.remove_all(root)
	p.tracks[0].pan = -1
	p.patterns[0].notes = []model.Note {
		{"a", "pulse", 1, 60, 127, 0, ""},
		{"b", "pulse", 1, 60, 127, 0, ""},
		{"c", "pulse", 1, 60, 127, 0, ""},
	}
	p.clips = []model.Clip {
		{"c", "source", "pattern", 2, false},
		{"d", "source", "pattern", 102, false},
	}
	output := fmt.aprintf("%s/résult 1.wav", root)
	stats, err := audio.render(&p, root, output, 48000)
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(t, stats.frames, 5050)
	testing.expect_value(t, stats.peak, 1.5)
	testing.expect_value(t, stats.clipped_frames, 2)
	testing.expect(t, abs(stats.rms - math.sqrt(4.5 / 10100.0)) < 1e-12)
	meter, meter_err := audio.render(&p, root, "", 48000)
	testing.expect_value(t, meter_err, "")
	testing.expect_value(t, meter, stats)
	// Verify bytes directly, independently of the production decoder.
	data, io_err := os.read_entire_file(output, context.allocator)
	testing.expect(t, io_err == nil)
	if !testing.expect_value(t, len(data), 44 + 4 * 5050) {return}
	testing.expect(t, string(data[:4]) == "RIFF" && string(data[8:16]) == "WAVEfmt ")
	testing.expect_value(t, int(le.unchecked_get_u32le(data[4:])), len(data) - 8)
	testing.expect_value(t, le.unchecked_get_u16le(data[20:]), 1)
	testing.expect_value(t, le.unchecked_get_u16le(data[22:]), 2)
	testing.expect_value(t, le.unchecked_get_u32le(data[24:]), 48000)
	testing.expect_value(t, le.unchecked_get_u32le(data[40:]), 4 * 5050)
	for i in 0 ..< stats.frames {
		frame := le.unchecked_get_u32le(data[44 + 4 * i:])
		want: u32 = 32767 if i == 75 || i == 2575 else 0
		if !testing.expect_value(t, frame, want) {return}
	}
	p.tracks[0].pan = 1
	p.tracks[0].gain_db = -6.020599913279624
	_, err = audio.render(&p, root, output, 48000)
	testing.expect(t, err != "")
	again, _ := os.read_entire_file(output, context.allocator)
	testing.expect(t, slice.equal(again, data))
	first, preview_err := audio.preview(&p, root, "", 48000, 76)
	testing.expect_value(t, preview_err, "")
	testing.expect_value(t, first.frames, 76)
	testing.expect_value(t, first.peak, 0.75)
}

@(test)
block_and_seek_equivalence :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := project(t, audio.fixture())
	defer os.remove_all(root)
	p.tempo_milli = 137991
	p.patterns[0].notes = []model.Note {
		{"a", "pulse", 95, 79, 127, 0, ""},
		{"b", "pulse", 20, 53, 91, 0, ""},
		{"c", "pulse", 20, 59, 90, 0, ""},
	}
	p.clips = []model.Clip {
		{"later", "source", "pattern", 100, false},
		{"first", "source", "pattern", 0, false},
	}
	for rate in ([]int{8000, 44100, 48000, 96000, 192000}) {
		plan, err := audio.compile(&p, root, rate)
		if !testing.expect_value(t, err, "") {return}
		testing.expect(t, plan.frames > plan.length)
		testing.expect(t, plan.voices >= 2)
		full := make([][2]f32, plan.frames + 17)
		blocks := make([][2]f32, len(full))
		cursor: audio.Cursor
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			audio.process(plan, &cursor, full, false)
			audio.seek(plan, &cursor, -1)
			for i := 0; i < len(full); {
				count := min(1 + (i * 32771) % 257, len(full) - i)
				audio.process(plan, &cursor, blocks[i:i + count], false)
				i += count
			}
		}
		testing.expect_value(t, cursor.frame, plan.frames)
		testing.expect(t, slice.equal(full, blocks))
		for offset := 0; offset < len(full) - 17; offset += 37 {
			audio.seek(plan, &cursor, offset)
			audio.process(plan, &cursor, blocks[:17], false)
			if !testing.expect(t, slice.equal(full[offset:offset + 17], blocks[:17])) {return}
		}
		loops := make([][2]f32, plan.length * 3 + 8)
		audio.seek(plan, &cursor, plan.length - 3)
		audio.process(plan, &cursor, loops, true)
		testing.expect_value(t, cursor.frame, 5)
		for frame, i in loops {
			if !testing.expect_value(t, frame, full[(i + plan.length - 3) % plan.length]) {return}
		}
	}
}

@(test)
malformed_and_resource_bounds :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	raw := audio.fixture()
	testing.expect_value(t, audio.validate(raw), "")
	for n in 0 ..< len(raw) {
		if !testing.expect(t, audio.validate(raw[:n]) != "") {return}
	}
	for at in ([]int{0, 4, 8, 12, 16, 20, 22, 24, 28, 32, 34, 36, 40}) {
		old := raw[at]
		raw[at] ~= 0xff
		testing.expectf(t, audio.validate(raw) != "", "invalid header accepted at %d", at)
		raw[at] = old
	}
	p, root := project(t, raw)
	defer os.remove_all(root)
	_, err := audio.compile(&p, root, 0)
	testing.expect(t, err != "")
	p.patterns[0].notes = make([]model.Note, audio.MAX_EVENTS + 1)
	_, err = audio.compile(&p, root, 48000)
	testing.expect(t, strings.contains(err, "262144"))
	p.patterns[0].notes = p.patterns[0].notes[:audio.MAX_VOICES + 1]
	for &note, i in p.patterns[0].notes {
		note = {fmt.aprintf("n%d", i), "pulse", 0, 60, 127, 0, ""}
	}
	_, err = audio.compile(&p, root, 48000)
	testing.expect(t, strings.contains(err, fmt.tprintf("%d overlapping", audio.MAX_VOICES)))
	p.patterns[0].notes = p.patterns[0].notes[:audio.MAX_VOICES]
	plan, ok := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, ok, "") {return}
	testing.expect_value(t, plan.voices, audio.MAX_VOICES)
	p.patterns[0].length = model.MAX_TICK
	_, err = audio.render(&p, root, "", 48000)
	testing.expect(t, strings.contains(err, "10 minutes"))
	asset := fmt.aprintf("%s/assets/pulse.wav", root)
	outside := fmt.aprintf("%s/external.wav", root)
	testing.expect(t, os.rename(asset, outside) == nil)
	_, err = audio.compile(&p, root, 48000)
	testing.expect(t, strings.contains(err, "assets/pulse.wav"))
	testing.expect(t, os.symlink(outside, asset) == nil)
	_, err = audio.compile(&p, root, 48000)
	testing.expect(t, strings.contains(err, "symlink"))
}

@(test)
pcm_widths_and_pitch :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	for width in 1 ..= 4 {
		// One frame, stereo PCM (-1, +0.5). Include odd-length metadata
		// with a pad byte, and use the extensible format for 24-bit.
		extra := 24 if width == 3 else 0
		offset := 54 + extra
		raw := make([]byte, offset + 2 * width)
		copy(raw, "RIFF....WAVEfmt ")
		le.unchecked_put_u32le(raw[4:], u32(len(raw) - 8))
		le.unchecked_put_u32le(raw[16:], u32(16 + extra))
		le.unchecked_put_u16le(raw[20:], 1)
		le.unchecked_put_u16le(raw[22:], 2)
		le.unchecked_put_u32le(raw[24:], 48000)
		le.unchecked_put_u32le(raw[28:], u32(96000 * width))
		le.unchecked_put_u16le(raw[32:], u16(2 * width))
		le.unchecked_put_u16le(raw[34:], u16(width * 8))
		if extra != 0 {
			le.unchecked_put_u16le(raw[20:], 0xfffe)
			le.unchecked_put_u16le(raw[36:], 22)
			le.unchecked_put_u16le(raw[38:], 24)
			copy(raw[44:], "\x01\x00\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71")
		}
		copy(raw[36 + extra:], "JUNK\x01\x00\x00\x00x\x00data")
		le.unchecked_put_u32le(raw[offset - 4:], u32(2 * width))
		raw[offset + width - 1] = 0 if width == 1 else 128
		raw[len(raw) - 1] = 192 if width == 1 else 64
		p, root := project(t, raw)
		defer os.remove_all(root)
		p.patterns[0].notes[0].key = 48
		plan, err := audio.compile(&p, root, 48000)
		if !testing.expect_value(t, err, "") {return}
		// Compiled audio must survive project/asset changes.
		p.patterns[0].notes[0].velocity = 1
		testing.expect(t, os.remove(fmt.aprintf("%s/assets/pulse.wav", root)) == nil)
		cursor: audio.Cursor
		out: [3][2]f32
		audio.process(plan, &cursor, out[:], false)
		testing.expect_value(t, out[0], [2]f32{-1, 0.5})
		testing.expect_value(t, out[1], [2]f32{-0.5, 0.25})
		testing.expect_value(t, out[2], [2]f32{})
	}
}

@(test)
percussion_signals :: proc(t: ^testing.T) {
	for kind in ([3]string{"kick", "snare", "hat"}) {
		a, err := audio.percussion(kind)
		defer delete(a)
		b, _ := audio.percussion(kind)
		defer delete(b)
		testing.expect_value(t, err, "")
		testing.expect_value(t, audio.validate(a), "")
		testing.expect(t, string(a) == string(b))
		testing.expect(t, a[44] == 0 && a[45] == 0 && a[len(a) - 2] == 0 && a[len(a) - 1] == 0)
		peak := 0
		for i := 44; i < len(a); i += 2 {
			peak = max(peak, abs(int(i16(u16(a[i]) | u16(a[i + 1]) << 8))))
		}
		testing.expect(t, peak > 5000 && peak < 32000)
	}
}

@(test)
mute_and_solo_routing :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// One-sample PCM16 impulse, amplitude 0.5.
	raw := audio.fixture()[:46]
	le.unchecked_put_u32le(raw[4:], 38)
	le.unchecked_put_u32le(raw[40:], 2)
	le.unchecked_put_u16le(raw[44:], 16384)
	p, root := project(t, raw)
	defer os.remove_all(root)

	p.tracks = []model.Track {
		{id = "left", name = "Left", pan = -1},
		{id = "right", name = "Right", pan = 1},
		{id = "tail", name = "Tail", pan = 0},
		{id = "empty", name = "Empty", pan = 0},
	}
	p.patterns = []model.Pattern {
		{
			id = "short",
			name = "Short",
			length = 100,
			notes = []model.Note{{"n0", "pulse", 0, 60, 127, 0, ""}},
		},
		{
			id = "long",
			name = "Long",
			length = 200,
			notes = []model.Note{{"n1", "pulse", 0, 60, 127, 0, ""}},
		},
	}
	p.clips = []model.Clip {
		{"c_left", "left", "short", 0, false},
		{"c_right", "right", "short", 0, false},
		{"c_tail", "tail", "long", 100, false},
	}

	want_len := model.frame(300, p.tempo_milli, 48000) // 7500 frames
	tail_at := model.frame(100, p.tempo_milli, 48000) // 2500 frames

	sample_at := proc(t: ^testing.T, p: ^model.Project, root: string) -> (^audio.Plan, [][2]f32) {
		plan, err := audio.compile(p, root, 48000)
		testing.expect_value(t, err, "")
		buf := make([][2]f32, plan.frames)
		cursor: audio.Cursor
		audio.process(plan, &cursor, buf, false)
		return plan, buf
	}

	// Baseline: all tracks audible; left + right overlap on lanes 0 and 1.
	plan, buf := sample_at(t, &p, root)
	testing.expect_value(t, plan.length, want_len)
	testing.expect_value(t, plan.frames, want_len)
	testing.expect_value(t, plan.voices, 2)
	testing.expect_value(t, buf[0], [2]f32{0.5, 0.5})
	testing.expect_value(t, buf[tail_at], [2]f32{0.5, 0.5})

	// Mute left: right + tail remain non-overlapping on a single lane.
	p.tracks[0].muted = true
	plan, buf = sample_at(t, &p, root)
	testing.expect_value(t, plan.length, want_len)
	testing.expect_value(t, plan.voices, 1)
	testing.expect_value(t, buf[0], [2]f32{0, 0.5})
	testing.expect_value(t, buf[tail_at], [2]f32{0.5, 0.5})

	// Mute longest track: arrangement duration is preserved.
	p.tracks[0].muted = false
	p.tracks[2].muted = true
	plan, buf = sample_at(t, &p, root)
	testing.expect_value(t, plan.length, want_len)
	testing.expect_value(t, plan.frames, want_len)
	testing.expect_value(t, plan.voices, 2)
	testing.expect_value(t, buf[0], [2]f32{0.5, 0.5})
	testing.expect_value(t, buf[tail_at], [2]f32{0, 0})

	// Solo single track: silences non-solo tracks while keeping arrangement duration.
	p.tracks[2].muted = false
	p.tracks[0].solo = true
	plan, buf = sample_at(t, &p, root)
	testing.expect_value(t, plan.length, want_len)
	testing.expect_value(t, plan.frames, want_len)
	testing.expect_value(t, plan.voices, 1)
	testing.expect_value(t, buf[0], [2]f32{0.5, 0})
	testing.expect_value(t, buf[tail_at], [2]f32{0, 0})

	// Multiple soloed tracks: both play, non-soloed track stays silent.
	p.tracks[2].solo = true
	plan, buf = sample_at(t, &p, root)
	testing.expect_value(t, plan.length, want_len)
	testing.expect_value(t, plan.voices, 1)
	testing.expect_value(t, buf[0], [2]f32{0.5, 0})
	testing.expect_value(t, buf[tail_at], [2]f32{0.5, 0.5})

	// Mute overrides solo on the same track; other soloed track still plays.
	p.tracks[0].muted = true
	plan, buf = sample_at(t, &p, root)
	testing.expect_value(t, plan.length, want_len)
	testing.expect_value(t, plan.voices, 1)
	testing.expect_value(t, buf[0], [2]f32{0, 0})
	testing.expect_value(t, buf[tail_at], [2]f32{0.5, 0.5})

	// Solo + mute on only soloed track -> complete silence with preserved duration and loop wrap.
	p.tracks[2].solo = false
	plan, buf = sample_at(t, &p, root)
	testing.expect_value(t, plan.length, want_len)
	testing.expect_value(t, plan.frames, want_len)
	testing.expect_value(t, plan.voices, 0)
	stats, render_err := audio.render(&p, root, "", 48000)
	testing.expect_value(t, render_err, "")
	testing.expect_value(t, stats.frames, want_len)
	testing.expect_value(t, stats.peak, 0.0)
	testing.expect_value(t, stats.rms, 0.0)
	testing.expect_value(t, stats.clipped_frames, 0)
	loop_buf := make([][2]f32, want_len + 5)
	cursor: audio.Cursor
	audio.process(plan, &cursor, loop_buf, true)
	testing.expect_value(t, cursor.frame, 5)

	// Solo on empty track silences all clips while preserving arrangement duration.
	p.tracks[0].solo = false
	p.tracks[0].muted = false
	p.tracks[3].solo = true
	plan, buf = sample_at(t, &p, root)
	testing.expect_value(t, plan.length, want_len)
	testing.expect_value(t, plan.frames, want_len)
	testing.expect_value(t, plan.voices, 0)
	testing.expect_value(t, buf[0], [2]f32{0, 0})
	testing.expect_value(t, buf[tail_at], [2]f32{0, 0})

	// Silenced track does not consume voice lanes or trigger voice overflow.
	p.tracks[3].solo = false
	p.tracks[0].muted = true
	heavy := make([]model.Note, audio.MAX_VOICES)
	for &note, i in heavy {
		note = {fmt.aprintf("h%d", i), "pulse", 0, 60, 127, 0, ""}
	}
	p.patterns = []model.Pattern {
		{id = "heavy", name = "Heavy", length = 100, notes = heavy},
		{
			id = "one",
			name = "One",
			length = 100,
			notes = []model.Note{{"o0", "pulse", 0, 60, 127, 0, ""}},
		},
	}
	p.clips = []model.Clip {
		{"c_heavy", "left", "heavy", 0, false},
		{"c_one", "right", "one", 0, false},
	}
	plan, buf = sample_at(t, &p, root)
	testing.expect_value(t, plan.voices, 1)
	testing.expect_value(t, buf[0], [2]f32{0, 0.5})
}
