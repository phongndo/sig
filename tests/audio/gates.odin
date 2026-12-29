package audio_tests

import "../../src/audio"
import "../../src/model"
import le "core:encoding/endian"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"

@(private = "file")
make_wav :: proc(rate, channels: int, samples: []i16) -> []byte {
	assert(channels == 1 || channels == 2)
	assert(len(samples) % channels == 0)
	frames := len(samples) / channels
	stride := channels * 2
	data := make([]byte, 44 + frames * stride)
	copy(data[:4], "RIFF")
	le.unchecked_put_u32le(data[4:], u32(36 + frames * stride))
	copy(data[8:16], "WAVEfmt ")
	le.unchecked_put_u32le(data[16:], 16)
	le.unchecked_put_u16le(data[20:], 1)
	le.unchecked_put_u16le(data[22:], u16(channels))
	le.unchecked_put_u32le(data[24:], u32(rate))
	le.unchecked_put_u32le(data[28:], u32(rate * stride))
	le.unchecked_put_u16le(data[32:], u16(stride))
	le.unchecked_put_u16le(data[34:], 16)
	copy(data[36:40], "data")
	le.unchecked_put_u32le(data[40:], u32(frames * stride))
	for s, i in samples {
		le.unchecked_put_u16le(data[44 + 2 * i:], u16(s))
	}
	return data
}

@(private = "file")
dc_wav :: proc(rate, frames: int, value: i16) -> []byte {
	pcm := make([]i16, frames)
	for &s in pcm {s = value}
	return make_wav(rate, 1, pcm)
}

@(private = "file")
make_bundle :: proc(t: ^testing.T, id: string, raw: []byte) -> string {
	dir, err := os.mkdir_temp("", "sig gates test-*", context.allocator)
	assert(err == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", dir)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/%s.wav", dir, id), raw) == nil)
	return dir
}

@(private = "file")
add_asset :: proc(t: ^testing.T, root, id: string, raw: []byte) {
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/%s.wav", root, id), raw) == nil)
}

@(private = "file")
basic_project :: proc(id: string, length: int, note: model.Note) -> model.Project {
	tracks := make([]model.Track, 1)
	tracks[0] = {
		id   = "t0",
		name = "T0",
	}
	samples := make([]model.Sample, 1)
	samples[0] = {
		id   = id,
		name = id,
	}
	notes := make([]model.Note, 1)
	notes[0] = note
	patterns := make([]model.Pattern, 1)
	patterns[0] = {
		id     = "p0",
		name   = "P0",
		length = length,
		notes  = notes,
	}
	clips := make([]model.Clip, 1)
	clips[0] = {
		id      = "c0",
		track   = "t0",
		pattern = "p0",
		tick    = 0,
	}
	return model.Project {
		name = "Gates",
		tempo_milli = 120_000,
		tracks = tracks,
		patterns = patterns,
		clips = clips,
		samples = samples,
	}
}

@(test)
legacy_oneshot_identity :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	raw := audio.fixture()
	root := make_bundle(t, "pulse", raw)
	defer os.remove_all(root)

	for rate in ([]int{44100, 48000, 96000}) {
		for key in ([]int{48, 60, 72}) {
			note := model.Note {
				id       = "n0",
				sample   = "pulse",
				tick     = 17,
				key      = key,
				velocity = 109,
				duration = 0,
			}
			p_plain := basic_project("pulse", 400, note)
			p_loop := basic_project("pulse", 400, note)
			p_loop.samples[0].loop_start = 64
			p_loop.samples[0].loop_end = 1024

			plan_a, err_a := audio.compile(&p_plain, root, rate)
			if !testing.expect_value(t, err_a, "") {return}
			plan_b, err_b := audio.compile(&p_loop, root, rate)
			if !testing.expect_value(t, err_b, "") {return}
			testing.expect_value(t, plan_a.frames, plan_b.frames)
			testing.expect_value(t, plan_a.length, plan_b.length)

			out_a := make([][2]f32, plan_a.frames + 16)
			out_b := make([][2]f32, plan_b.frames + 16)
			cur_a, cur_b: audio.Cursor
			audio.process(plan_a, &cur_a, out_a, false)
			audio.process(plan_b, &cur_b, out_b, false)
			testing.expect(t, slice.equal(out_a, out_b))
		}
	}

	// Unlooped gated note whose natural end is strictly sooner than gate end
	// plays bit-exact with duration=0 and frees its voice at the natural end.
	short_raw := dc_wav(48000, 400, 16384) // 400 frames = 8.33 ms
	add_asset(t, root, "short", short_raw)
	note_oneshot := model.Note {
		id       = "n0",
		sample   = "short",
		tick     = 0,
		key      = 60,
		velocity = 127,
		duration = 0,
	}
	note_gated := note_oneshot
	note_gated.duration = 960 // 24000 frames >> 400 frames
	p_one := basic_project("short", 960, note_oneshot)
	p_gate := basic_project("short", 960, note_gated)

	plan_one, err1 := audio.compile(&p_one, root, 48000)
	if !testing.expect_value(t, err1, "") {return}
	plan_gate, err2 := audio.compile(&p_gate, root, 48000)
	if !testing.expect_value(t, err2, "") {return}

	buf_one := make([][2]f32, 1000)
	buf_gate := make([][2]f32, 1000)
	c1, c2: audio.Cursor
	audio.process(plan_one, &c1, buf_one, false)
	audio.process(plan_gate, &c2, buf_gate, false)
	testing.expect(t, slice.equal(buf_one, buf_gate))
	testing.expect_value(t, buf_gate[399], [2]f32{0.5, 0.5})
	testing.expect_value(t, buf_gate[400], [2]f32{0, 0})
}

@(test)
gated_release_bounds_and_click_edge :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// 1 second of constant +0.5 DC at 48 kHz.
	raw := dc_wav(48000, 48000, 16384)
	root := make_bundle(t, "dc", raw)
	defer os.remove_all(root)

	// Non-trivial tempo and non-zero clip/note ticks verify absolute model.frame(startTick+duration).
	note := model.Note {
		id       = "n0",
		sample   = "dc",
		tick     = 13,
		key      = 60,
		velocity = 127,
		duration = 127,
	}
	p := basic_project("dc", 500, note)
	p.tempo_milli = 137_991
	p.clips[0].tick = 71

	rate := 48000
	plan, err := audio.compile(&p, root, rate)
	if !testing.expect_value(t, err, "") {return}

	start := model.frame(71 + 13, p.tempo_milli, rate)
	gate_end := model.frame(71 + 13 + 127, p.tempo_milli, rate)
	fade := rate * 5 / 1000 // 240 frames
	testing.expect(t, gate_end - start > 2 * fade)

	out := make([][2]f32, plan.frames + 16)
	cur: audio.Cursor
	audio.process(plan, &cur, out, false)

	// Exact silence before start and at/after gate_end.
	for i in 0 ..< start {
		if !testing.expect_value(t, out[i], [2]f32{0, 0}) {return}
	}
	// Untouched full amplitude before taper window.
	for i in start ..< gate_end - fade {
		if !testing.expect_value(t, out[i], [2]f32{0.5, 0.5}) {return}
	}
	// Smooth monotonic decay across the 5 ms de-click taper ending at gate_end.
	prev := f32(0.5)
	max_step: f32 = 0
	for i in gate_end - fade ..< gate_end {
		v := out[i].x
		if !testing.expect(t, v > 0 && v < prev) {return}
		max_step = max(max_step, abs(v - prev))
		prev = v
	}
	// Step from final frame to silence at gate_end is also tiny (click-free).
	max_step = max(max_step, abs(prev))
	testing.expect(t, max_step < 0.005)
	for i in gate_end ..< len(out) {
		if !testing.expect_value(t, out[i], [2]f32{0, 0}) {return}
	}

	// Very short gate (< 2 * 5ms): taper must cap at half the event length.
	short_note := model.Note {
		id       = "s0",
		sample   = "dc",
		tick     = 0,
		key      = 60,
		velocity = 127,
		duration = 2, // 50 frames at 120 BPM, 48 kHz -> fade = 25 frames
	}
	p_short := basic_project("dc", 100, short_note)
	plan_short, err_short := audio.compile(&p_short, root, 48000)
	if !testing.expect_value(t, err_short, "") {return}
	short_end := model.frame(2, 120_000, 48000)
	testing.expect_value(t, short_end, 50)
	short_out := make([][2]f32, 64)
	cur = {}
	audio.process(plan_short, &cur, short_out, false)
	for i in 0 ..< 25 {
		if !testing.expect_value(t, short_out[i], [2]f32{0.5, 0.5}) {return}
	}
	prev = 0.5
	for i in 25 ..< 50 {
		if !testing.expect(t, short_out[i].x > 0 && short_out[i].x < prev) {return}
		prev = short_out[i].x
	}
	testing.expect_value(t, short_out[50], [2]f32{0, 0})

	// Minimal 1-tick gate at fastest tempo and lowest rate (1 frame event): no div-by-zero or silence.
	tiny_note := model.Note {
		id       = "t0",
		sample   = "dc",
		tick     = 0,
		key      = 60,
		velocity = 127,
		duration = 1,
	}
	p_tiny := basic_project("dc", 10, tiny_note)
	p_tiny.tempo_milli = 400_000
	plan_tiny, err_tiny := audio.compile(&p_tiny, root, 8000)
	if !testing.expect_value(t, err_tiny, "") {return}
	tiny_out: [4][2]f32
	cur = {}
	audio.process(plan_tiny, &cur, tiny_out[:], false)
	testing.expect_value(t, tiny_out[0], [2]f32{0.5, 0.5})
	testing.expect_value(t, tiny_out[1], [2]f32{0, 0})

	// Consecutive non-overlapping gated notes of a long sample reuse 1 voice lane.
	p_seq := basic_project("dc", 400, note)
	p_seq.patterns[0].notes = []model.Note {
		{id = "a", sample = "dc", tick = 0, key = 60, velocity = 127, duration = 100},
		{id = "b", sample = "dc", tick = 100, key = 60, velocity = 127, duration = 100},
		{id = "c", sample = "dc", tick = 200, key = 60, velocity = 127, duration = 100},
		{id = "d", sample = "dc", tick = 300, key = 60, velocity = 127, duration = 100},
	}
	plan_seq, err_seq := audio.compile(&p_seq, root, 48000)
	if !testing.expect_value(t, err_seq, "") {return}
	testing.expect_value(t, plan_seq.voices, 1)
	testing.expect_value(t, plan_seq.frames, plan_seq.length)
}

@(test)
sample_loop_sustain_crossfade_and_click_edge :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// 1) Constant +0.5 DC looped at exact minimum width (32 frames, loop_start=0, loop_end=32)
	// sustains cleanly without dipping toward the trailing zero sentinel.
	min_dc := dc_wav(48000, 32, 16384)
	root := make_bundle(t, "mindc", min_dc)
	defer os.remove_all(root)

	note := model.Note {
		id       = "n0",
		sample   = "mindc",
		tick     = 0,
		key      = 60,
		velocity = 127,
		duration = 1920, // 1 second = 48000 frames (>1500 loop wraps)
	}
	p := basic_project("mindc", 1920, note)
	p.samples[0].loop_start = 0
	p.samples[0].loop_end = 32
	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(t, plan.frames, 48000)

	out := make([][2]f32, 48016)
	cur: audio.Cursor
	audio.process(plan, &cur, out, false)
	fade := 240
	for i in 0 ..< 48000 - fade {
		if !testing.expect_value(t, out[i], [2]f32{0.5, 0.5}) {return}
	}
	for i in 48000 ..< len(out) {
		if !testing.expect_value(t, out[i], [2]f32{0, 0}) {return}
	}

	// 2) Worst-case discontinuous loop seam with distinct attack and post-loop sentinels:
	// [0, 100): attack = -0.95
	// [100, 1100): ramp from -0.75 to +0.75 (1.5 discontinuity across seam)
	// [1100, 1400): post-loop poison = +0.95 (must never leak during sustain)
	pcm := make([]i16, 1400)
	for i in 0 ..< 100 {pcm[i] = -31130} 	// ~ -0.95
	for i in 100 ..< 1100 {
		frac := f64(i - 100) / 999.0
		pcm[i] = i16(-24576.0 + frac * 49152.0) // -0.75 .. +0.75
	}
	for i in 1100 ..< 1400 {pcm[i] = 31130} 	// ~ +0.95
	add_asset(t, root, "seam", make_wav(48000, 1, pcm))

	seam_note := model.Note {
		id       = "s0",
		sample   = "seam",
		tick     = 0,
		key      = 60,
		velocity = 127,
		duration = 960, // 0.5 s = 24000 frames (~30 loop wraps)
	}
	p_seam := basic_project("seam", 960, seam_note)
	p_seam.samples[0].loop_start = 100
	p_seam.samples[0].loop_end = 1100
	plan_seam, err_seam := audio.compile(&p_seam, root, 48000)
	if !testing.expect_value(t, err_seam, "") {return}

	seam_out := make([][2]f32, 24016)
	cur = {}
	audio.process(plan_seam, &cur, seam_out, false)

	// Attack plays once.
	for i in 0 ..< 100 {
		if !testing.expect(t, seam_out[i].x < -0.9) {return}
	}
	// Sustain stays strictly within [-0.75, +0.75] (never leaks attack or post-loop poison)
	// and smooth crossfade eliminates the 1.5 step click at every wrap.
	max_sustain_step: f32 = 0
	for i in 101 ..< 24000 - fade {
		if !testing.expect(t, abs(seam_out[i].x) <= 0.751) {return}
		max_sustain_step = max(max_sustain_step, abs(seam_out[i].x - seam_out[i - 1].x))
	}
	testing.expectf(t, max_sustain_step < 0.02, "loop seam step too large: %f", max_sustain_step)
	// Gate release edge is smooth and reaches exact zero.
	max_gate_step: f32 = 0
	for i in 24000 - fade ..< 24001 {
		max_gate_step = max(max_gate_step, abs(seam_out[i].x - seam_out[i - 1].x))
	}
	testing.expectf(t, max_gate_step < 0.02, "gate release step too large: %f", max_gate_step)
	for i in 24000 ..< len(seam_out) {
		if !testing.expect_value(t, seam_out[i], [2]f32{0, 0}) {return}
	}
}

@(test)
loop_block_size_seek_and_metering_equivalence :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// Asymmetric stereo saw/ramp sample (600 frames at 48 kHz).
	stereo := make([]i16, 600 * 2)
	for i in 0 ..< 600 {
		stereo[i * 2] = i16(-20000 + i * 65)
		stereo[i * 2 + 1] = i16(18000 - i * 50)
	}
	root := make_bundle(t, "pad", make_wav(48000, 2, stereo))
	defer os.remove_all(root)
	add_asset(t, root, "pulse", audio.fixture())

	p := model.Project {
		name        = "Equivalence",
		tempo_milli = 137_991,
		tracks      = []model.Track {
			{id = "t0", name = "Pad", pan = -0.5, gain_db = -3},
			{id = "t1", name = "Gate", pan = 0.75, gain_db = 0},
			{id = "t2", name = "Shot", pan = 0, gain_db = -6},
		},
		samples     = []model.Sample {
			{id = "pad", name = "Pad", loop_start = 48, loop_end = 512},
			{id = "pulse", name = "Pulse"},
		},
		patterns    = []model.Pattern {
			{
				id = "p0",
				name = "P0",
				length = 480,
				notes = []model.Note {
					{
						id = "n0",
						sample = "pad",
						tick = 0,
						key = 67,
						velocity = 110,
						duration = 420,
					},
					{id = "n1", sample = "pad", tick = 20, key = 55, velocity = 90, duration = 0},
				},
			},
			{
				id = "p1",
				name = "P1",
				length = 480,
				notes = []model.Note {
					{
						id = "n2",
						sample = "pulse",
						tick = 15,
						key = 53,
						velocity = 120,
						duration = 90,
					},
					{
						id = "n3",
						sample = "pulse",
						tick = 200,
						key = 60,
						velocity = 100,
						duration = 250,
					},
				},
			},
			{
				id = "p2",
				name = "P2",
				length = 480,
				notes = []model.Note {
					{id = "n4", sample = "pad", tick = 10, key = 60, velocity = 127, duration = 0},
				},
			},
		},
		clips       = []model.Clip {
			{id = "c0", track = "t0", pattern = "p0", tick = 0},
			{id = "c1", track = "t1", pattern = "p1", tick = 40},
			{id = "c2", track = "t2", pattern = "p2", tick = 120},
		},
	}

	for rate in ([]int{8000, 44100, 48000, 96000, 192000}) {
		plan, err := audio.compile(&p, root, rate)
		if !testing.expect_value(t, err, "") {return}

		full := make([][2]f32, plan.frames + 23)
		blocks := make([][2]f32, len(full))
		metered := make([][2]f32, len(full))
		levels := new(audio.Levels)
		cur, mcur: audio.Cursor

		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()

			audio.process(plan, &cur, full, false)

			// Irregular block sizes must be bit-exact with single-call process.
			audio.seek(plan, &cur, 0)
			for i := 0; i < len(full); {
				n := min(1 + (i * 32771) % 257, len(full) - i)
				audio.process(plan, &cur, blocks[i:i + n], false)
				i += n
			}

			// Metered playback across irregular block sizes must be bit-exact with process.
			audio.seek(plan, &mcur, 0)
			seen_peaks: [3][2]f32
			for i := 0; i < len(full); {
				n := min(1 + (i * 17389) % 193, len(full) - i)
				audio.process_metered(plan, &mcur, metered[i:i + n], false, levels)
				for tr in 0 ..< 3 {
					seen_peaks[tr].x = max(seen_peaks[tr].x, levels.peaks[tr].x)
					seen_peaks[tr].y = max(seen_peaks[tr].y, levels.peaks[tr].y)
				}
				i += n
			}
			for tr in 0 ..< 3 {
				testing.expect(t, seen_peaks[tr].x > 0 || seen_peaks[tr].y > 0)
			}
			// Track 1 is panned right (+0.75): right peak > left peak.
			testing.expect(t, seen_peaks[1].y > seen_peaks[1].x)
		}

		testing.expect(t, slice.equal(full, blocks))
		testing.expect(t, slice.equal(full, metered))
		testing.expect_value(t, cur.frame, plan.frames)
		testing.expect_value(t, mcur.frame, plan.frames)

		// Random seeks across attack, loop crossfade, deep sustain, release taper, and EOF.
		stride := max(1, len(full) / 41)
		for offset := 0; offset + 31 <= len(full); offset += stride {
			audio.seek(plan, &cur, offset)
			audio.process(plan, &cur, blocks[:31], false)
			if !testing.expect(t, slice.equal(full[offset:offset + 31], blocks[:31])) {return}
		}

		// Arrangement loop playback with metering matches reference wrapped output bit-exact.
		loop_len := min(plan.length * 2 + 19, 4096)
		loop_a := make([][2]f32, loop_len)
		loop_b := make([][2]f32, loop_len)
		start_pos := max(0, plan.length - 11)
		audio.seek(plan, &cur, start_pos)
		audio.seek(plan, &mcur, start_pos)
		audio.process(plan, &cur, loop_a, true)
		audio.process_metered(plan, &mcur, loop_b, true, levels)
		testing.expect(t, slice.equal(loop_a, loop_b))
		testing.expect_value(t, cur.frame, mcur.frame)
	}
}

@(test)
loop_phase_32_32_overflow_and_step_exceeding_period :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// 192 kHz source -> 8 kHz output (24x) at key 127 (+67 st, ~47.95x) ->
	// step ≈ 1150.7 * 2^32 ≈ 4.94e12.
	// 1) step (1150.7) >> loop period (24 frames for a 32-frame loop!).
	// 2) u64(offset) * step overflows 2^64 at offset ≈ 3,733,000 frames!
	//    At 20 BPM (tempo_milli=20000) and 8 kHz, 160,000 ticks = 4,000,000 frames > overflow!
	ramp := make([]i16, 64)
	for i in 0 ..< 64 {
		ramp[i] = i16(-16384 + i * 512)
	}
	root := make_bundle(t, "hi_ramp", make_wav(192000, 1, ramp))
	defer os.remove_all(root)
	add_asset(t, root, "hi_dc", dc_wav(192000, 64, 16384))

	// First test constant DC across the exact u64 overflow boundary: must stay exact 0.5!
	// At 20 BPM (25 frames/tick at 8 kHz), 160,000 ticks = 4,000,000 frames (> 2^64 overflow).
	dc_note := model.Note {
		id       = "n0",
		sample   = "hi_dc",
		tick     = 0,
		key      = 127,
		velocity = 127,
		duration = 160_000, // 4,000,000 frames at 20 BPM, 8 kHz
	}
	p_dc := basic_project("hi_dc", 160_000, dc_note)
	p_dc.tempo_milli = 20_000
	p_dc.samples[0].loop_start = 0
	p_dc.samples[0].loop_end = 32

	plan_dc, err_dc := audio.compile(&p_dc, root, 8000)
	if !testing.expect_value(t, err_dc, "") {return}
	testing.expect_value(t, plan_dc.frames, 4_000_000)

	// Seek right before the 2^64 overflow point (~3,733,000) and process 8,000 frames across it.
	cross_start := 3_730_000
	dc_out := make([][2]f32, 8000)
	cur: audio.Cursor
	audio.seek(plan_dc, &cur, cross_start)
	audio.process(plan_dc, &cur, dc_out, false)
	for s in dc_out {
		if !testing.expect_value(t, s, [2]f32{0.5, 0.5}) {return}
	}

	// Now test non-constant ramp across the 2^64 boundary: single block vs tiny blocks vs direct seek!
	ramp_note := dc_note
	ramp_note.sample = "hi_ramp"
	p_ramp := basic_project("hi_ramp", 160_000, ramp_note)
	p_ramp.tempo_milli = 20_000
	p_ramp.samples[0].loop_start = 0
	p_ramp.samples[0].loop_end = 32

	plan_ramp, err_ramp := audio.compile(&p_ramp, root, 8000)
	if !testing.expect_value(t, err_ramp, "") {return}

	ref := make([][2]f32, 8000)
	chunked := make([][2]f32, 8000)
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		audio.seek(plan_ramp, &cur, cross_start)
		audio.process(plan_ramp, &cur, ref, false)

		audio.seek(plan_ramp, &cur, cross_start)
		for i := 0; i < len(chunked); {
			n := min(1 + (i * 131) % 73, len(chunked) - i)
			audio.process(plan_ramp, &cur, chunked[i:i + n], false)
			i += n
		}
	}
	testing.expect(t, slice.equal(ref, chunked))

	// Direct seeks after the 2^64 overflow point must match the continuous stream bit-exact.
	for rel in ([]int{0, 1000, 3000, 3456, 5000, 7900}) {
		slice_out: [64][2]f32
		audio.seek(plan_ramp, &cur, cross_start + rel)
		audio.process(plan_ramp, &cur, slice_out[:], false)
		if !testing.expect(t, slice.equal(ref[rel:rel + 64], slice_out[:])) {return}
	}

	// Gate end at 4,000,000 (past 2^64 overflow) still fades smoothly over 40 frames (5ms at 8kHz).
	tail_start := 4_000_000 - 60
	tail: [80][2]f32
	audio.seek(plan_dc, &cur, tail_start)
	audio.process(plan_dc, &cur, tail[:], false)
	for i in 0 ..< 20 {
		if !testing.expect_value(t, tail[i], [2]f32{0.5, 0.5}) {return}
	}
	prev := f32(0.5)
	for i in 20 ..< 60 {
		if !testing.expect(t, tail[i].x > 0 && tail[i].x < prev) {return}
		prev = tail[i].x
	}
	for i in 60 ..< 80 {
		if !testing.expect_value(t, tail[i], [2]f32{0, 0}) {return}
	}
}

@(test)
validation_bounds_and_rates :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	raw := dc_wav(48000, 100, 16384)
	root := make_bundle(t, "s", raw)
	defer os.remove_all(root)

	base_note := model.Note {
		id       = "n0",
		sample   = "s",
		tick     = 20,
		key      = 60,
		velocity = 127,
		duration = 80, // exact fit: 20 + 80 == 100
	}
	p := basic_project("s", 100, base_note)
	p.samples[0].loop_start = 10
	p.samples[0].loop_end = 100 // exact actual frame count

	// Valid boundary case passes.
	_, err := audio.compile(&p, root, 48000)
	testing.expect_value(t, err, "")

	// Exact minimum loop width (32) on a 32-frame WAV passes.
	add_asset(t, root, "min32", dc_wav(48000, 32, 16384))
	p32 := basic_project(
		"min32",
		100,
		model.Note{id = "n0", sample = "min32", tick = 0, key = 60, velocity = 127, duration = 50},
	)
	p32.samples[0].loop_start = 0
	p32.samples[0].loop_end = 32
	_, err = audio.compile(&p32, root, 48000)
	testing.expect_value(t, err, "")

	// Invalid note durations rejected even on compile.
	bad_durations := []int{-1, -100, 81, 101}
	for d in bad_durations {
		q := basic_project("s", 100, base_note)
		q.patterns[0].notes[0].duration = d
		_, e := audio.compile(&q, root, 48000)
		testing.expectf(t, e != "", "expected error for duration=%d", d)
	}

	// Invalid loop dimensions / negative / out-of-range / exceeding actual frames rejected.
	bad_loops := [][2]int {
		{-1, 50},
		{-32, 0},
		{0, -1},
		{10, 0},
		{50, 50},
		{60, 40},
		{0, 31},
		{10, 41},
		{0, 101}, // exceeds actual WAV frames (100)
		{69, 101}, // exceeds actual WAV frames (100)
		{0, (16 << 20) + 1},
	}
	for lp in bad_loops {
		q := basic_project("s", 100, base_note)
		q.samples[0].loop_start = lp[0]
		q.samples[0].loop_end = lp[1]
		_, e := audio.compile(&q, root, 48000)
		testing.expectf(t, e != "", "expected compile error for loop=[%d,%d)", lp[0], lp[1])

		_, ke := audio.prepare_keyboard(root, "s", 48000, lp[0], lp[1])
		testing.expectf(
			t,
			ke != "",
			"expected prepare_keyboard error for loop=[%d,%d)",
			lp[0],
			lp[1],
		)
	}

	// Invalid sample loop metadata is rejected even when the track is muted.
	q_muted := basic_project("s", 100, base_note)
	q_muted.tracks[0].muted = true
	q_muted.samples[0].loop_start = 0
	q_muted.samples[0].loop_end = 10
	_, err = audio.compile(&q_muted, root, 48000)
	testing.expect(t, err != "")

	// Invalid loop_end > actual frames rejected even when duration == 0.
	q_zero := basic_project("s", 100, base_note)
	q_zero.patterns[0].notes[0].duration = 0
	q_zero.samples[0].loop_start = 0
	q_zero.samples[0].loop_end = 101
	_, err = audio.compile(&q_zero, root, 48000)
	testing.expect(t, err != "")

	// Invalid rates rejected by both compile and prepare_keyboard.
	for bad_rate in ([]int{-48000, 0, 7999, 192001}) {
		q := basic_project("s", 100, base_note)
		_, e := audio.compile(&q, root, bad_rate)
		testing.expect(t, e != "")
		_, ke := audio.prepare_keyboard(root, "s", bad_rate)
		testing.expect(t, ke != "")
	}

	// Cross-rate matrix: 8 kHz <-> 192 kHz and 44.1 kHz <-> 48 kHz sustain and taper scale with output rate.
	add_asset(t, root, "s8k", dc_wav(8000, 64, 16384))
	add_asset(t, root, "s192k", dc_wav(192000, 2000, 16384))
	for src_id in ([]string{"s8k", "s192k"}) {
		for out_rate in ([]int{8000, 44100, 48000, 96000, 192000}) {
			n := model.Note {
				id       = "n0",
				sample   = src_id,
				tick     = 0,
				key      = 60,
				velocity = 127,
				duration = 192, // 100 ms at 120 BPM
			}
			pr := basic_project(src_id, 192, n)
			pr.samples[0].loop_start = 0
			pr.samples[0].loop_end = 64
			pl, pe := audio.compile(&pr, root, out_rate)
			if !testing.expect_value(t, pe, "") {return}
			want_end := model.frame(192, 120_000, out_rate)
			want_fade := out_rate * 5 / 1000
			testing.expect_value(t, pl.frames, want_end)
			buf := make([][2]f32, want_end + 8)
			cur: audio.Cursor
			audio.process(pl, &cur, buf, false)
			// Just before taper: full 0.5.
			testing.expect_value(t, buf[want_end - want_fade - 1], [2]f32{0.5, 0.5})
			// Inside taper: strictly between 0 and 0.5.
			testing.expect(t, buf[want_end - want_fade].x > 0 && buf[want_end - want_fade].x < 0.5)
			testing.expect(t, buf[want_end - 1].x > 0 && buf[want_end - 1].x < 0.01)
			// At gate end: exact zero.
			testing.expect_value(t, buf[want_end], [2]f32{0, 0})
		}
	}
}

@(test)
keyboard_live_voice_and_release :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	raw := dc_wav(48000, 400, 16384) // 400 frames of +0.5 DC
	root := make_bundle(t, "lead", raw)
	defer os.remove_all(root)

	// 1) Backward-compatible 3-arg prepare_keyboard and 3-arg trigger.
	kb_plain, err := audio.prepare_keyboard(root, "lead", 48000)
	if !testing.expect_value(t, err, "") {return}
	v_plain := audio.trigger(kb_plain, 60, 0.5) // amplitude = 0.25
	out_plain: [420][2]f32
	alive := audio.play_voice(&v_plain, out_plain[:])
	testing.expect(t, !alive)
	for i in 0 ..< 400 {
		if !testing.expect_value(t, out_plain[i], [2]f32{0.25, 0.25}) {return}
	}
	for i in 400 ..< 420 {
		if !testing.expect_value(t, out_plain[i], [2]f32{0, 0}) {return}
	}

	// 2) Looped keyboard: gated=false stays bit-exact one-shot!
	kb_loop, err_loop := audio.prepare_keyboard(root, "lead", 48000, 50, 350)
	if !testing.expect_value(t, err_loop, "") {return}
	v_shot := audio.trigger(kb_loop, 60, 0.5)
	out_shot: [420][2]f32
	alive = audio.play_voice(&v_shot, out_shot[:])
	testing.expect(t, !alive)
	testing.expect(t, slice.equal(out_plain[:], out_shot[:]))

	// 3) Looped keyboard with gated=true: sustains indefinitely until release_voice!
	v_hold := audio.trigger(kb_loop, 60, 0.5, true)
	v_chunk := audio.trigger(kb_loop, 60, 0.5, true)
	hold_buf := make([][2]f32, 5000) // >12x sample length
	chunk_buf := make([][2]f32, 5000)

	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()

		// Play 4000 frames sustained (well past 400-frame sample).
		testing.expect(t, audio.play_voice(&v_hold, hold_buf[:4000]))
		audio.release_voice(&v_hold)
		// Second release_voice call must be idempotent.
		audio.release_voice(&v_hold)
		// Remaining 1000 frames cover the 240-frame (5ms) release tail and stop.
		testing.expect(t, !audio.play_voice(&v_hold, hold_buf[4000:]))
		// Subsequent calls return false without modifying output.
		extra: [16][2]f32
		testing.expect(t, !audio.play_voice(&v_hold, extra[:]))
		testing.expect_value(t, extra[0], [2]f32{0, 0})

		// Same sustain + release split into irregular blocks must be bit-exact!
		for i := 0; i < 4000; {
			n := min(1 + (i * 29) % 67, 4000 - i)
			testing.expect(t, audio.play_voice(&v_chunk, chunk_buf[i:i + n]))
			i += n
		}
		audio.release_voice(&v_chunk)
		stopped_at := -1
		for i := 4000; i < len(chunk_buf); {
			n := min(1 + (i * 31) % 53, len(chunk_buf) - i)
			if !audio.play_voice(&v_chunk, chunk_buf[i:i + n]) {
				if stopped_at < 0 {stopped_at = i + n}
			}
			i += n
		}
		testing.expect(t, stopped_at >= 4240)
	}
	testing.expect(t, slice.equal(hold_buf, chunk_buf))
	for i in 0 ..< 4000 {
		if !testing.expect_value(t, hold_buf[i], [2]f32{0.25, 0.25}) {return}
	}
	prev := f32(0.25)
	for i in 4000 ..< 4240 {
		if !testing.expect(t, hold_buf[i].x > 0 && hold_buf[i].x < prev) {return}
		prev = hold_buf[i].x
	}
	testing.expect(t, prev < 0.001)
	for i in 4240 ..< len(hold_buf) {
		if !testing.expect_value(t, hold_buf[i], [2]f32{0, 0}) {return}
	}

	// 4) Unlooped keyboard with gated=true:
	// (a) Ends naturally if not released.
	v_nat := audio.trigger(kb_plain, 60, 0.5, true)
	nat_out: [420][2]f32
	testing.expect(t, !audio.play_voice(&v_nat, nat_out[:]))
	testing.expect(t, slice.equal(out_plain[:], nat_out[:]))

	// (b) Early release_voice fades smoothly over 5ms (240 frames) and stops early.
	v_early := audio.trigger(kb_plain, 60, 0.5, true)
	early_out: [420][2]f32
	// Pre-fill with a non-zero bus signal to verify additive mixing!
	for &s in early_out {s = {0.1, -0.1}}
	testing.expect(t, audio.play_voice(&v_early, early_out[:100]))
	audio.release_voice(&v_early)
	testing.expect(t, !audio.play_voice(&v_early, early_out[100:]))
	// Frames 0..100: 0.1 + 0.25 = 0.35.
	testing.expect_value(t, early_out[99].x, f32(0.35))
	// Frames 100..340: tapering smoothly down toward 0.1.
	testing.expect(t, early_out[100].x < 0.35 && early_out[100].x > 0.34)
	testing.expect(t, early_out[339].x > 0.1 && early_out[339].x < 0.101)
	// Frames 340..420: untouched bus signal (0.1, -0.1).
	for i in 340 ..< 420 {
		if !testing.expect_value(t, early_out[i], [2]f32{0.1, -0.1}) {return}
	}

	// (c) Late release_voice (< 5ms remaining) clamps taper to remaining frames without OOB.
	v_late := audio.trigger(kb_plain, 60, 0.5, true)
	late_out: [420][2]f32
	testing.expect(t, audio.play_voice(&v_late, late_out[:350])) // 50 frames left
	audio.release_voice(&v_late)
	testing.expect(t, !audio.play_voice(&v_late, late_out[350:]))
	prev = 0.25
	for i in 350 ..< 400 {
		if !testing.expect(t, late_out[i].x > 0 && late_out[i].x < prev) {return}
		prev = late_out[i].x
	}
	for i in 400 ..< 420 {
		if !testing.expect_value(t, late_out[i], [2]f32{0, 0}) {return}
	}

	// (d) Live_Voice 32.32 overflow at extreme offset + high key/rate + release_voice!
	kb_hi, err_hi := audio.prepare_keyboard(root, "lead", 8000, 0, 32)
	if !testing.expect_value(t, err_hi, "") {return}
	v_ovf := audio.trigger(kb_hi, 127, 1.0, true)
	v_ovf.offset = 100_000_000 // u64(offset) * step >> 2^64
	ovf_out: [100][2]f32
	testing.expect(t, audio.play_voice(&v_ovf, ovf_out[:20]))
	audio.release_voice(&v_ovf) // 40 frames at 8 kHz
	testing.expect(t, !audio.play_voice(&v_ovf, ovf_out[20:]))
	for i in 0 ..< 20 {
		if !testing.expect_value(t, ovf_out[i], [2]f32{0.5, 0.5}) {return}
	}
	prev = 0.5
	for i in 20 ..< 60 {
		if !testing.expect(t, ovf_out[i].x > 0 && ovf_out[i].x < prev) {return}
		prev = ovf_out[i].x
	}
	for i in 60 ..< 100 {
		if !testing.expect_value(t, ovf_out[i], [2]f32{0, 0}) {return}
	}

	// (e) Zeroed Live_Voice is safe for release_voice and play_voice.
	zero_v: audio.Live_Voice
	audio.release_voice(&zero_v)
	zero_out: [8][2]f32
	testing.expect(t, !audio.play_voice(&zero_v, zero_out[:]))
}
