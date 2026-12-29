package audio_tests

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(private = "file")
check_differential :: proc(
	t: ^testing.T,
	plan: ^audio.Plan,
	levels: ^audio.Levels,
	sizes: []int,
	loop: bool,
	start_frame := 0,
) {
	ref_cur, met_cur: audio.Cursor
	if start_frame > 0 {
		audio.seek(plan, &ref_cur, start_frame)
		audio.seek(plan, &met_cur, start_frame)
	}
	out_a, out_b: [513][2]f32
	for n in sizes {
		audio.process(plan, &ref_cur, out_a[:n], loop)
		audio.process_metered(plan, &met_cur, out_b[:n], loop, levels)
		testing.expect_value(t, ref_cur.frame, met_cur.frame)
		for i in 0 ..< n {
			testing.expect(t, out_a[i] == out_b[i])
		}
		for used in levels.touched {
			testing.expect(t, !used)
		}
	}
}

@(test)
metered_empty_zero_and_muted_plans :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := project(t, audio.fixture())
	defer os.remove_all(root)

	levels := new(audio.Levels)
	sizes := [?]int{0, 1, 7, 8, 63, 64, 128, 257}

	// Empty plan (0 clips -> limit == 0) must zero output and clear pre-existing peaks.
	empty_p := p
	empty_p.clips = nil
	empty_plan, err := audio.compile(&empty_p, root, 48000)
	if !testing.expect(t, err == "" && empty_plan != nil, err) {return}
	levels.peaks[0] = {1, 1}
	levels.peaks[127] = {0.5, 0.5}
	check_differential(t, empty_plan, levels, sizes[:], true)
	check_differential(t, empty_plan, levels, sizes[:], false)
	for pk in levels.peaks {testing.expect(t, pk == [2]f32{})}

	// All tracks muted (plan.voices == 0, plan.length > 0): exact cursor wrap and EOF.
	muted_p := p
	muted_p.tempo_milli = 400_000
	muted_p.tracks = []model.Track{{id = "source", muted = true}}
	muted_p.patterns = []model.Pattern{{id = "pattern", length = 1, notes = p.patterns[0].notes}}
	muted_plan, merr := audio.compile(&muted_p, root, 48000)
	if !testing.expect(t, merr == "" && muted_plan.voices == 0 && muted_plan.length == 8, merr) {
		return
	}
	check_differential(t, muted_plan, levels, sizes[:], true)
	check_differential(t, muted_plan, levels, sizes[:], false)

	// Cursor starting past limit in loop mode wraps identically to reference.
	ref_cur := audio.Cursor {
		frame = 100,
	}
	met_cur := audio.Cursor {
		frame = 100,
	}
	out_a, out_b: [13][2]f32
	audio.process(muted_plan, &ref_cur, out_a[:], true)
	audio.process_metered(muted_plan, &met_cur, out_b[:], true, levels)
	testing.expect_value(t, ref_cur.frame, met_cur.frame)
	testing.expect_value(t, met_cur.frame, 13 % muted_plan.length)

	// Zero-length block on active plan leaves cursor untouched and clears peaks.
	active_plan, aerr := audio.compile(&p, root, 48000)
	if !testing.expect(t, aerr == "", aerr) {return}
	levels.peaks[0] = {0.75, 0.75}
	cur := audio.Cursor {
		frame = 10,
	}
	audio.process_metered(active_plan, &cur, out_b[:0], true, levels)
	testing.expect_value(t, cur.frame, 10)
	testing.expect(t, levels.peaks[0] == [2]f32{})
}

@(test)
metered_short_loops_and_max_tracks :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := project(t, audio.fixture())
	defer os.remove_all(root)

	// 128 declared tracks (METER_TRACKS), 64 active voices spanning tracks 0..62 plus 127.
	tracks := make([]model.Track, audio.METER_TRACKS)
	for &tr, i in tracks {
		pan := -1.0 + 2.0 * f64(i) / f64(audio.METER_TRACKS - 1)
		tr = {
			id      = fmt.aprintf("t%d", i),
			name    = fmt.aprintf("T%d", i),
			gain_db = -18,
			pan     = pan,
		}
	}
	active_indices := [audio.MAX_VOICES]int{}
	for i in 0 ..< audio.MAX_VOICES - 1 {active_indices[i] = i}
	active_indices[audio.MAX_VOICES - 1] = audio.METER_TRACKS - 1

	clips := make([]model.Clip, audio.MAX_VOICES)
	for idx, i in active_indices {
		clips[i] = {fmt.aprintf("c%d", i), tracks[idx].id, "pattern", 0, false}
	}
	// 1-tick pattern at 400 BPM -> 8 frames at 48 kHz, 1 frame at 8 kHz.
	p.tempo_milli = 400_000
	p.tracks = tracks
	p.clips = clips
	p.patterns = []model.Pattern{{id = "pattern", length = 1, notes = p.patterns[0].notes}}

	levels := new(audio.Levels)
	sizes := [?]int{0, 1, 3, 7, 8, 9, 17, 63, 64, 65, 127, 128, 257, 513}
	for rate in ([2]int{48000, 8000}) {
		plan, err := audio.compile(&p, root, rate)
		if !testing.expect(t, err == "" && plan.voices == audio.MAX_VOICES, err) {return}
		if rate == 48000 {testing.expect_value(t, plan.length, 8)}
		if rate == 8000 {testing.expect_value(t, plan.length, 1)}
		check_differential(t, plan, levels, sizes[:], true)
		check_differential(t, plan, levels, sizes[:], false)
		// Last partial block through exact EOF and past EOF.
		check_differential(t, plan, levels, sizes[:], false, max(0, plan.frames - 19))

		// Verify peaks are nonzero on all active tracks (including index 127) and 0 on inactive tracks.
		cur: audio.Cursor
		out: [65][2]f32
		audio.process_metered(plan, &cur, out[:], true, levels)
		is_active: [audio.METER_TRACKS]bool
		for idx in active_indices {is_active[idx] = true}
		for i in 0 ..< audio.METER_TRACKS {
			pk := levels.peaks[i]
			if is_active[i] {
				testing.expect(t, pk.x > 0 || pk.y > 0)
			} else {
				testing.expect(t, pk == [2]f32{})
			}
		}
	}
}

@(test)
metered_peak_oracle_and_gated_loop :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := project(t, audio.fixture())
	defer os.remove_all(root)

	// Sparse active tracks (indices 5 and 120 out of 128) with gated looped notes and stacked voices.
	tracks := make([]model.Track, audio.METER_TRACKS)
	for &tr, i in tracks {
		tr = {
			id      = fmt.aprintf("t%d", i),
			name    = fmt.aprintf("T%d", i),
			gain_db = -6,
			pan     = -0.5 if i == 5 else (0.75 if i == 120 else 0),
		}
	}
	p.tracks = tracks
	p.samples = []model.Sample{{id = "pulse", name = "Pulse", loop_start = 100, loop_end = 500}}
	notes := []model.Note{{"n0", "pulse", 0, 60, 120, 48}, {"n1", "pulse", 12, 67, 90, 36}}
	p.patterns = []model.Pattern{{id = "pattern", length = 60, notes = notes}}
	p.clips = []model.Clip{{"c0", "t5", "pattern", 0, false}, {"c1", "t120", "pattern", 12, false}}
	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect(t, err == "", err) {return}

	// Build single-track oracle plans to compare exact post-pan per-track peaks across irregular tiles.
	oracle_plans: [2]^audio.Plan
	for tid, k in ([2]string{"t5", "t120"}) {
		sp := p
		sp.clips = []model.Clip{p.clips[k]}
		op, oerr := audio.compile(&sp, root, 48000)
		if !testing.expect(t, oerr == "" && op != nil, oerr) {return}
		oracle_plans[k] = op
		_ = tid
	}

	levels := new(audio.Levels)
	ref_cur, met_cur: audio.Cursor
	ora_cur: [2]audio.Cursor
	out_a, out_b, ora_buf: [137][2]f32
	for n in ([7]int{1, 13, 37, 63, 64, 65, 137}) {
		audio.process(plan, &ref_cur, out_a[:n], true)
		audio.process_metered(plan, &met_cur, out_b[:n], true, levels)
		for i in 0 ..< n {testing.expect(t, out_a[i] == out_b[i])}
		for idx, k in ([2]int{5, 120}) {
			audio.process(oracle_plans[k], &ora_cur[k], ora_buf[:n], true)
			want: [2]f32
			for sample in ora_buf[:n] {
				want.x = max(want.x, abs(sample.x))
				want.y = max(want.y, abs(sample.y))
			}
			testing.expect(t, levels.peaks[idx] == want)
		}
		for i in 0 ..< audio.METER_TRACKS {
			if i != 5 && i != 120 {testing.expect(t, levels.peaks[i] == [2]f32{})}
		}
	}
}
