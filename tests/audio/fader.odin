package audio_tests

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:math"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(private = "file")
make_fader_project :: proc(t: ^testing.T, t0_gain_db, t0_pan: f64) -> (model.Project, string) {
	dir, err := os.mkdir_temp("", "sig-fader-test-*", context.allocator)
	assert(err == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", dir)) == nil)
	testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/assets/pulse.wav", dir), audio.fixture()) == nil,
	)
	kick, kerr := audio.percussion("kick")
	testing.expect(t, kerr == "")
	defer delete(kick)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/kick.wav", dir), kick) == nil)

	tracks := make([]model.Track, 2)
	tracks[0] = model.Track {
		id      = "t0",
		name    = "Lead",
		gain_db = t0_gain_db,
		pan     = t0_pan,
	}
	tracks[1] = model.Track {
		id      = "t1",
		name    = "Ref",
		gain_db = -6,
		pan     = 0,
	}

	samples := make([]model.Sample, 2)
	samples[0] = model.Sample {
		id         = "pulse",
		name       = "Pulse",
		loop_start = 100,
		loop_end   = 500,
	}
	samples[1] = model.Sample {
		id   = "kick",
		name = "Kick",
	}

	// Sustained looped note on Track 0 (2 beats = 48000 frames @ 120 BPM) + delayed onset on Track 1.
	notes0 := make([]model.Note, 1)
	notes0[0] = model.Note {
		id       = "n0",
		sample   = "pulse",
		tick     = 0,
		key      = 60,
		velocity = 110,
		duration = 1920,
	}
	notes1 := make([]model.Note, 1)
	notes1[0] = model.Note {
		id       = "n1",
		sample   = "kick",
		tick     = 120,
		key      = 60,
		velocity = 100,
	}

	patterns := make([]model.Pattern, 2)
	patterns[0] = model.Pattern {
		id     = "p0",
		name   = "P0",
		length = 1920,
		notes  = notes0,
	}
	patterns[1] = model.Pattern {
		id     = "p1",
		name   = "P1",
		length = 1920,
		notes  = notes1,
	}

	clips := make([]model.Clip, 2)
	clips[0] = model.Clip {
		id      = "c0",
		track   = "t0",
		pattern = "p0",
		tick    = 0,
	}
	clips[1] = model.Clip {
		id      = "c1",
		track   = "t1",
		pattern = "p1",
		tick    = 0,
	}

	return model.Project {
			name = "Fader",
			tempo_milli = 120_000,
			tracks = tracks,
			patterns = patterns,
			clips = clips,
			samples = samples,
		},
		dir
}

@(test)
fader_balance_and_hard_pan_sustained_preview :: proc(t: ^testing.T) {
	testing.expect(t, audio.balance(0, 0) == [2]f32{1, 1})
	testing.expect(t, audio.balance(0, -1) == [2]f32{1, 0})
	testing.expect(t, audio.balance(0, 1) == [2]f32{0, 1})
	testing.expect(t, math.abs(audio.balance(-6, 0).x - f32(math.pow(10.0, -6.0 / 20))) < 1e-6)

	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	// Bake Track 0 at hard left (-1.0) so baked right channel gain is exact 0.
	p, root := make_fader_project(t, 0, -1)
	defer os.remove_all(root)
	plan_left, err := audio.compile(&p, root, 48000)
	if !testing.expect(t, err == "" && plan_left != nil, err) {return}

	// Reference plan with Track 0 baked at target: -3 dB, hard right (+1.0).
	p_right := p
	tr_right := make([]model.Track, 2)
	copy(tr_right, p.tracks)
	tr_right[0].gain_db = -3
	tr_right[0].pan = 1
	p_right.tracks = tr_right
	plan_right, rerr := audio.compile(&p_right, root, 48000)
	if !testing.expect(t, rerr == "" && plan_right != nil, rerr) {return}

	// Reference Track 1 solo (must stay untouched while Track 0 is previewed).
	p_t1 := p
	p_t1.clips = p.clips[1:2]
	plan_t1, t1err := audio.compile(&p_t1, root, 48000)
	if !testing.expect(t, t1err == "" && plan_t1 != nil, t1err) {return}

	// Warm up 512 frames into the sustained note with no preview: bit-identical to offline process.
	c_live, c_ref, c_right, c_t1: audio.Cursor
	levels := new(audio.Levels)
	buf_live, buf_ref, buf_right, buf_t1: [512][2]f32
	audio.process_metered(plan_left, &c_live, buf_live[:], true, levels)
	audio.process(plan_left, &c_ref, buf_ref[:], true)
	audio.process(plan_right, &c_right, buf_right[:], true)
	audio.process(plan_t1, &c_t1, buf_t1[:], true)
	for i in 0 ..< len(buf_live) {testing.expect(t, buf_live[i] == buf_ref[i])}
	testing.expect(t, levels.peaks[0].x > 0 && levels.peaks[0].y == 0)

	// Start live preview to (-3 dB, hard right) on sustained Track 0.
	// 5 ms at 48 kHz = 240 frames. Repeating identical target every block must not restart ramp.
	target := audio.balance(-3, 1)
	c_mono := c_live
	levels_mono := new(audio.Levels)
	audio.preview_mix(levels_mono, plan_left, 0, target)
	audio.process_metered(plan_left, &c_mono, buf_ref[:], true, levels_mono)

	for off := 0; off < len(buf_live); off += 64 {
		audio.preview_mix(levels, plan_left, 0, target)
		audio.process_metered(plan_left, &c_live, buf_live[off:off + 64], true, levels)
	}
	// Right channel became audible immediately from hard left, and chunked == monolithic bit-for-bit.
	for i in 0 ..< len(buf_live) {testing.expect(t, buf_live[i] == buf_ref[i])}
	testing.expect(t, levels_mono.peaks[0].y > 0)

	// After 240-frame ramp completes (frames 240..511), output must match plan_right bit-for-bit!
	audio.process(plan_right, &c_right, buf_right[:], true)
	for i in 240 ..< len(buf_live) {
		testing.expect(t, buf_live[i] == buf_right[i])
	}

	// Steady-state block: Track 0 peaks are right-only, Track 1 peaks match untouched reference.
	audio.preview_mix(levels, plan_left, 0, target)
	audio.process_metered(plan_left, &c_live, buf_live[:], true, levels)
	audio.process(plan_right, &c_right, buf_right[:], true)
	audio.process(plan_t1, &c_t1, buf_t1[:], true)
	for i in 0 ..< len(buf_live) {testing.expect(t, buf_live[i] == buf_right[i])}
	testing.expect(t, levels.peaks[0].x == 0 && levels.peaks[0].y > 0)
	want_t1: [2]f32
	for s in buf_t1 {
		want_t1.x = max(want_t1.x, abs(s.x))
		want_t1.y = max(want_t1.y, abs(s.y))
	}
	testing.expect(t, levels.peaks[1] == want_t1)
}

@(test)
fader_retarget_cancel_and_reset_mix :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := make_fader_project(t, 0, 0)
	defer os.remove_all(root)
	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect(t, err == "" && plan != nil, err) {return}

	// Build reference baked at -12 dB center for retarget verification.
	p_quiet := p
	tr_quiet := make([]model.Track, 2)
	copy(tr_quiet, p.tracks)
	tr_quiet[0].gain_db = -12
	p_quiet.tracks = tr_quiet
	plan_quiet, qerr := audio.compile(&p_quiet, root, 48000)
	if !testing.expect(t, qerr == "" && plan_quiet != nil, qerr) {return}

	levels := new(audio.Levels)
	cur, ref_cur, quiet_cur: audio.Cursor
	buf, ref_buf, quiet_buf: [320][2]f32

	// Start ramp to +6 dB, advance 100 frames, then retarget mid-ramp to -12 dB.
	audio.preview_mix(levels, plan, 0, audio.balance(6, 0))
	audio.process_metered(plan, &cur, buf[:100], true, levels)
	audio.process(plan, &ref_cur, ref_buf[:100], true)
	audio.process(plan_quiet, &quiet_cur, quiet_buf[:100], true)

	audio.preview_mix(levels, plan, 0, audio.balance(-12, 0))
	audio.process_metered(plan, &cur, buf[:320], true, levels)
	audio.process(plan, &ref_cur, ref_buf[:320], true)
	audio.process(plan_quiet, &quiet_cur, quiet_buf[:320], true)
	// After 240-frame retarget ramp, frames 240..319 match plan_quiet bit-for-bit.
	for i in 240 ..< 320 {testing.expect(t, buf[i] == quiet_buf[i])}

	// Cancel with track == -1 (repeated across blocks): smoothly ramps back to baked over 240 frames.
	for off := 0; off < 320; off += 64 {
		audio.preview_mix(levels, plan, -1, {})
		audio.process_metered(plan, &cur, buf[off:off + 64], true, levels)
	}
	audio.process(plan, &ref_cur, ref_buf[:320], true)
	audio.process(plan_quiet, &quiet_cur, quiet_buf[:320], true)
	// First sample still near quiet (not snapped back immediately); frames 240..319 match baked!
	for i in 240 ..< 320 {testing.expect(t, buf[i] == ref_buf[i])}

	// Post-cancel block is fully inactive and bit-identical to offline process.
	audio.preview_mix(levels, plan, -1, {})
	audio.process_metered(plan, &cur, buf[:128], true, levels)
	audio.process(plan, &ref_cur, ref_buf[:128], true)
	for i in 0 ..< 128 {testing.expect(t, buf[i] == ref_buf[i])}

	// reset_mix clears active preview immediately (e.g. on plan swap).
	audio.preview_mix(levels, plan, 0, audio.balance(-12, 1))
	audio.process_metered(plan, &cur, buf[:64], true, levels)
	audio.process(plan, &ref_cur, ref_buf[:64], true)
	audio.reset_mix(levels)
	audio.process_metered(plan, &cur, buf[:128], true, levels)
	audio.process(plan, &ref_cur, ref_buf[:128], true)
	for i in 0 ..< 128 {testing.expect(t, buf[i] == ref_buf[i])}

	// Defensive invalid calls (nil, out-of-range track, NaN target) never corrupt output.
	audio.preview_mix(nil, plan, 0, {1, 1})
	audio.reset_mix(nil)
	audio.preview_mix(levels, nil, 0, {1, 1})
	audio.preview_mix(levels, plan, 999, {1, 1})
	nan := f32(math.nan_f32())
	audio.preview_mix(levels, plan, 0, {nan, nan})
	audio.process_metered(plan, &cur, buf[:64], true, levels)
	audio.process(plan, &ref_cur, ref_buf[:64], true)
	for i in 0 ..< 64 {testing.expect(t, buf[i] == ref_buf[i])}
}

@(test)
fader_block_size_independence_loop_and_region :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// 1) Short 1-tick (8-frame @ 400 BPM, 48 kHz) loop + delayed note onset tests loop-wrap independence.
	p, root := make_fader_project(t, 0, -0.5)
	defer os.remove_all(root)
	p.tempo_milli = 400_000
	p.patterns[0] = model.Pattern {
		id     = "p0",
		name   = "P0",
		length = 1,
		notes  = p.patterns[0].notes[:1],
	}
	p.patterns[0].notes[0].duration = 0
	p.patterns[1] = model.Pattern {
		id     = "p1",
		name   = "P1",
		length = 1,
		notes  = nil,
	}
	short_plan, serr := audio.compile(&p, root, 48000)
	if !testing.expect(t, serr == "" && short_plan.length == 8, serr) {return}

	target_a := audio.balance(-6, 1)
	target_b := audio.balance(3, -1)
	total := 900
	mono := make([][2]f32, total)
	chunked := make([][2]f32, total)

	// Reference: 3 phases of 300 frames each (ramp to A, retarget to B, cancel back to baked).
	{
		c: audio.Cursor
		lv := new(audio.Levels)
		audio.preview_mix(lv, short_plan, 0, target_a)
		audio.process_metered(short_plan, &c, mono[0:300], true, lv)
		audio.preview_mix(lv, short_plan, 0, target_b)
		audio.process_metered(short_plan, &c, mono[300:600], true, lv)
		audio.preview_mix(lv, short_plan, -1, {})
		audio.process_metered(short_plan, &c, mono[600:900], true, lv)
	}
	{
		c: audio.Cursor
		lv := new(audio.Levels)
		splits := [?]int{1, 3, 7, 17, 63, 64, 65, 80} // sums to 300
		for phase in 0 ..< 3 {
			base := phase * 300
			at := 0
			for n in splits {
				switch phase {
				case 0:
					audio.preview_mix(lv, short_plan, 0, target_a)
				case 1:
					audio.preview_mix(lv, short_plan, 0, target_b)
				case 2:
					audio.preview_mix(lv, short_plan, -1, {})
				}
				audio.process_metered(short_plan, &c, chunked[base + at:base + at + n], true, lv)
				at += n
			}
			testing.expect_value(t, at, 300)
		}
		for i in 0 ..< total {testing.expect(t, mono[i] == chunked[i])}
	}

	// 2) Region looping with crossing sustained note and silent prefix before Track 1 onset.
	p2, root2 := make_fader_project(t, 0, -1)
	defer os.remove_all(root2)
	plan2, err2 := audio.compile(&p2, root2, 48000)
	if !testing.expect(t, err2 == "" && plan2 != nil, err2) {return}
	// Region [2950, 3150) crosses Track 1's kick onset at tick 120 = frame 3000 (50-frame silent prefix on T1).
	reg := audio.Region {
		start = 2950,
		end   = 3150,
	}
	{
		c: audio.Cursor
		lv := new(audio.Levels)
		audio.preview_mix(lv, plan2, 1, target_a)
		audio.process_region(plan2, &c, mono[0:300], reg, lv)
		audio.preview_mix(lv, plan2, 1, target_b)
		audio.process_region(plan2, &c, mono[300:600], reg, lv)
		audio.preview_mix(lv, plan2, -1, {})
		audio.process_region(plan2, &c, mono[600:900], reg, lv)
	}
	{
		c: audio.Cursor
		lv := new(audio.Levels)
		splits := [?]int{1, 13, 36, 50, 63, 64, 73} // sums to 300; hits exact onset & region seam!
		for phase in 0 ..< 3 {
			base := phase * 300
			at := 0
			for n in splits {
				switch phase {
				case 0:
					audio.preview_mix(lv, plan2, 1, target_a)
				case 1:
					audio.preview_mix(lv, plan2, 1, target_b)
				case 2:
					audio.preview_mix(lv, plan2, -1, {})
				}
				audio.process_region(plan2, &c, chunked[base + at:base + at + n], reg, lv)
				at += n
			}
			testing.expect_value(t, at, 300)
		}
		for i in 0 ..< total {testing.expect(t, mono[i] == chunked[i])}
	}
}
