package audio_tests

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(private = "file")
make_region_project :: proc(t: ^testing.T) -> (model.Project, string) {
	dir, err := os.mkdir_temp("", "sig-region-test-*", context.allocator)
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

	// 120 BPM @ 48 kHz: 1 beat (960 ticks) = 24000 frames; kick = 21600 frames (~864 ticks).
	// Region [480, 1440) ticks -> [12000, 36000) frames (24000 frames):
	// - n_cross_in  (tick 240, kick): starts before region (6000), rings to 27600 (inside region)
	// - n_span      (tick 0, looped pulse, dur 1920): spans entire region [0, 48000)
	// - n_inside    (tick 960, pulse): starts & ends inside region [24000, 26400)
	// - n_cross_out (tick 1200, kick): starts inside (30000), rings past end (51600) -> cut at 36000
	// - n_after     (tick 1500, pulse): strictly after region (37500) -> never heard
	tracks := make([]model.Track, 3)
	tracks[0] = model.Track {
		id      = "t0",
		name    = "Track 0",
		gain_db = -3,
		pan     = -0.5,
	}
	tracks[1] = model.Track {
		id      = "t1",
		name    = "Track 1",
		gain_db = -6,
		pan     = 0.75,
	}
	tracks[2] = model.Track {
		id      = "t2",
		name    = "Silent",
		gain_db = 0,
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

	notes0 := make([]model.Note, 3)
	notes0[0] = model.Note {
		id       = "n_cross_in",
		sample   = "kick",
		tick     = 240,
		key      = 60,
		velocity = 120,
	}
	notes0[1] = model.Note {
		id       = "n_cross_out",
		sample   = "kick",
		tick     = 1200,
		key      = 64,
		velocity = 110,
	}
	notes0[2] = model.Note {
		id       = "n_after",
		sample   = "pulse",
		tick     = 1500,
		key      = 60,
		velocity = 127,
	}

	notes1 := make([]model.Note, 2)
	notes1[0] = model.Note {
		id       = "n_span",
		sample   = "pulse",
		tick     = 0,
		key      = 60,
		velocity = 96,
		duration = 1920,
	}
	notes1[1] = model.Note {
		id       = "n_inside",
		sample   = "pulse",
		tick     = 960,
		key      = 67,
		velocity = 108,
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

	p := model.Project {
		name        = "Region",
		tempo_milli = 120_000,
		tracks      = tracks,
		patterns    = patterns,
		clips       = clips,
		samples     = samples,
	}
	return p, dir
}

@(test)
region_validation :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := make_region_project(t)
	defer os.remove_all(root)

	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect(t, err == "" && plan != nil, err) {return}

	// Reject nil plan and invalid tick ranges.
	_, rerr := audio.region(nil, 0, 100)
	testing.expect(t, rerr != "")
	_, rerr = audio.region(plan, -1, 100)
	testing.expect(t, rerr != "")
	_, rerr = audio.region(plan, 100, 100)
	testing.expect(t, rerr != "")
	_, rerr = audio.region(plan, 200, 100)
	testing.expect(t, rerr != "")
	_, rerr = audio.region(plan, 0, model.MAX_TICK + 1)
	testing.expect(t, rerr != "")
	_, rerr = audio.region(plan, 0, 1921) // exceeds plan.length
	testing.expect(t, rerr != "")

	// Reject empty plan or invalid plan tempo/rate.
	empty_p := p
	empty_p.clips = nil
	empty_plan, eerr := audio.compile(&empty_p, root, 48000)
	if !testing.expect(t, eerr == "" && empty_plan != nil, eerr) {return}
	_, rerr = audio.region(empty_plan, 0, 10)
	testing.expect(t, rerr != "")

	bad_plan := audio.Plan {
		rate        = 0,
		tempo_milli = 120_000,
		length      = 48000,
		frames      = 48000,
	}
	_, rerr = audio.region(&bad_plan, 0, 10)
	testing.expect(t, rerr != "")

	// Accept valid sub-region and full arrangement region.
	sub, serr := audio.region(plan, 480, 1440)
	testing.expect(t, serr == "")
	testing.expect_value(t, sub.start, model.frame(480, 120_000, 48000))
	testing.expect_value(t, sub.end, model.frame(1440, 120_000, 48000))

	full, ferr := audio.region(plan, 0, 1920)
	testing.expect(t, ferr == "")
	testing.expect_value(t, full.start, 0)
	testing.expect_value(t, full.end, plan.length)
}

@(test)
region_offline_slice_and_metered_parity :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := make_region_project(t)
	defer os.remove_all(root)

	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect(t, err == "" && plan != nil, err) {return}
	reg, rerr := audio.region(plan, 480, 1440)
	if !testing.expect(t, rerr == "", rerr) {return}
	reg_len := reg.end - reg.start

	// Render full offline reference (master + per-track oracles).
	full := make([][2]f32, plan.length)
	full_cur: audio.Cursor
	audio.process(plan, &full_cur, full, false)
	ref := full[reg.start:reg.end]

	track_refs: [2][][2]f32
	for k in 0 ..< 2 {
		sp := p
		sp.clips = p.clips[k:k + 1]
		tp, terr := audio.compile(&sp, root, 48000)
		if !testing.expect(t, terr == "" && tp != nil, terr) {return}
		buf := make([][2]f32, plan.length)
		tc: audio.Cursor
		audio.process(tp, &tc, buf, false)
		track_refs[k] = buf[reg.start:reg.end]
	}

	// Render >3 full loops across irregular chunks (including a block > 2*reg_len!).
	unmet_cur, met_cur: audio.Cursor
	levels := new(audio.Levels)
	sizes := [?]int{1, 17, 63, 64, 65, 257, 4099, 19000, reg_len * 2 + 137}
	out_u := make([][2]f32, reg_len * 2 + 137)
	out_m := make([][2]f32, reg_len * 2 + 137)

	pos := 0
	for n in sizes {
		audio.process_region(plan, &unmet_cur, out_u[:n], reg)
		audio.process_region(plan, &met_cur, out_m[:n], reg, levels)
		testing.expect_value(t, unmet_cur.frame, reg.start + ((pos + n) % reg_len))
		testing.expect_value(t, met_cur.frame, unmet_cur.frame)
		for i in 0 ..< n {
			want := ref[(pos + i) % reg_len]
			testing.expect(t, out_u[i] == want)
			testing.expect(t, out_m[i] == want)
		}
		for k in 0 ..< 2 {
			want_pk: [2]f32
			for i in 0 ..< n {
				s := track_refs[k][(pos + i) % reg_len]
				want_pk.x = max(want_pk.x, abs(s.x))
				want_pk.y = max(want_pk.y, abs(s.y))
			}
			testing.expect(t, levels.peaks[k] == want_pk)
		}
		testing.expect(t, levels.peaks[2] == [2]f32{})
		for used in levels.touched {testing.expect(t, !used)}
		pos = (pos + n) % reg_len
	}
}

@(test)
region_seek_reentry_and_full_loop_parity :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := make_region_project(t)
	defer os.remove_all(root)

	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect(t, err == "" && plan != nil, err) {return}
	reg, rerr := audio.region(plan, 480, 1440)
	if !testing.expect(t, rerr == "", rerr) {return}
	reg_len := reg.end - reg.start

	full := make([][2]f32, plan.length)
	fc: audio.Cursor
	audio.process(plan, &fc, full, false)
	ref := full[reg.start:reg.end]

	// Cursor outside [start, end) snaps to start: before, at end, past end, negative.
	out: [256][2]f32
	for bad_frame in ([4]int{-10, 0, reg.end, plan.frames}) {
		cur := audio.Cursor {
			frame = bad_frame,
		}
		audio.process_region(plan, &cur, out[:], reg)
		testing.expect_value(t, cur.frame, reg.start + len(out))
		for i in 0 ..< len(out) {testing.expect(t, out[i] == ref[i])}
	}

	// Cursor sought inside [start, end) continues from exact offset across seam wrap.
	offset := reg_len - 100
	cur: audio.Cursor
	audio.seek(plan, &cur, reg.start + offset)
	audio.process_region(plan, &cur, out[:], reg)
	testing.expect_value(t, cur.frame, reg.start + (offset + len(out)) % reg_len)
	for i in 0 ..< len(out) {
		testing.expect(t, out[i] == ref[(offset + i) % reg_len])
	}

	// Full-arrangement region {0, plan.length} matches process_metered(..., loop = true).
	full_reg, ferr := audio.region(plan, 0, 1920)
	if !testing.expect(t, ferr == "", ferr) {return}
	c_loop, c_reg: audio.Cursor
	l_loop, l_reg := new(audio.Levels), new(audio.Levels)
	buf_loop, buf_reg: [4097][2]f32
	for n in ([5]int{17, 64, 513, 2048, 4097}) {
		audio.process_metered(plan, &c_loop, buf_loop[:n], true, l_loop)
		audio.process_region(plan, &c_reg, buf_reg[:n], full_reg, l_reg)
		testing.expect_value(t, c_loop.frame, c_reg.frame)
		for i in 0 ..< n {testing.expect(t, buf_loop[i] == buf_reg[i])}
		for k in 0 ..< plan.tracks {testing.expect(t, l_loop.peaks[k] == l_reg.peaks[k])}
	}
}

@(test)
region_invalid_empty_tiny_and_muted :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := make_region_project(t)
	defer os.remove_all(root)

	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect(t, err == "" && plan != nil, err) {return}

	levels := new(audio.Levels)
	out: [257][2]f32
	cur: audio.Cursor

	// Invalid regions and nil plan emit silence, clear peaks, and never loop unboundedly.
	invalids := [?]audio.Region {
		audio.Region{start = -1, end = 100},
		audio.Region{start = 100, end = 100},
		audio.Region{start = 200, end = 100},
		audio.Region{start = 0, end = plan.length + 1},
	}
	for bad in invalids {
		for &s in out {s = {1, -1}}
		levels.peaks[0] = {0.5, 0.5}
		audio.process_region(plan, &cur, out[:], bad, levels)
		for s in out {testing.expect(t, s == [2]f32{})}
		testing.expect(t, levels.peaks[0] == [2]f32{})
	}
	for &s in out {s = {1, -1}}
	levels.peaks[0] = {0.5, 0.5}
	audio.process_region(nil, &cur, out[:], audio.Region{start = 0, end = 10}, levels)
	for s in out {testing.expect(t, s == [2]f32{})}
	testing.expect(t, levels.peaks[0] == [2]f32{})

	// Zero-length output clears peaks and leaves cursor unchanged.
	levels.peaks[0] = {0.5, 0.5}
	cur.frame = 12345
	audio.process_region(plan, &cur, out[:0], audio.Region{start = 12000, end = 36000}, levels)
	testing.expect_value(t, cur.frame, 12345)
	testing.expect(t, levels.peaks[0] == [2]f32{})

	// 1-frame region wraps 257 times cleanly and matches offline sample + peak.
	full := make([][2]f32, plan.length)
	fc: audio.Cursor
	audio.process(plan, &fc, full, false)
	tiny := audio.Region {
		start = 12345,
		end   = 12346,
	}
	cur = {}
	audio.process_region(plan, &cur, out[:], tiny, levels)
	testing.expect_value(t, cur.frame, tiny.start)
	for s in out {testing.expect(t, s == full[tiny.start])}
	testing.expect(t, levels.peaks[0].x > 0 || levels.peaks[1].x > 0)

	// All-muted plan (plan.voices == 0) advances and wraps cursor inside region cleanly.
	mp := p
	muted_tracks := make([]model.Track, len(p.tracks))
	for tr, i in p.tracks {
		muted_tracks[i] = tr
		muted_tracks[i].muted = true
	}
	mp.tracks = muted_tracks
	mplan, merr := audio.compile(&mp, root, 48000)
	if !testing.expect(t, merr == "" && mplan.voices == 0, merr) {return}
	mreg := audio.Region {
		start = 1000,
		end   = 1100,
	}
	cur = {}
	audio.process_region(mplan, &cur, out[:], mreg, levels)
	testing.expect_value(t, cur.frame, mreg.start + (len(out) % (mreg.end - mreg.start)))
	for s in out {testing.expect(t, s == [2]f32{})}
	testing.expect(t, levels.peaks[0] == [2]f32{})
}
