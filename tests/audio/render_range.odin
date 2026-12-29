package audio_tests

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import le "core:encoding/endian"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
range_project :: proc(t: ^testing.T, pcm: []byte) -> (p: model.Project, root: string) {
	dir, err := os.mkdir_temp("", "sig audio range-*", context.allocator)
	assert(err == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", dir)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/pulse.wav", dir), pcm) == nil)
	tracks := make([]model.Track, 1)
	tracks[0] = {
		id   = "source",
		name = "Source",
	}
	samples := make([]model.Sample, 1)
	samples[0] = {
		id   = "pulse",
		name = "Pulse",
	}
	notes := make([]model.Note, 3)
	// At 120 BPM, 48 kHz: 1 tick = 25 frames. fixture() is 2400 frames (96 ticks).
	// n0 starts at frame 1000 -> decays across [1000, 3400), crossing into [2500, 5500).
	// n1 starts at frame 4500 -> decays across [4500, 6900), tail extends past 5500.
	// n2 starts at frame 6500 -> decays across [6500, 8900), entirely after 5500 and past length 7500.
	notes[0] = {
		id       = "n0",
		sample   = "pulse",
		tick     = 40,
		key      = 60,
		velocity = 127,
	}
	notes[1] = {
		id       = "n1",
		sample   = "pulse",
		tick     = 180,
		key      = 64,
		velocity = 110,
	}
	notes[2] = {
		id       = "n2",
		sample   = "pulse",
		tick     = 260,
		key      = 67,
		velocity = 100,
	}
	patterns := make([]model.Pattern, 1)
	patterns[0] = {
		id     = "pattern",
		name   = "Pattern",
		length = 300,
		notes  = notes,
	}
	clips := make([]model.Clip, 1)
	clips[0] = {
		id      = "c0",
		track   = "source",
		pattern = "pattern",
		tick    = 0,
	}
	p = {
		name        = "RangeCheck",
		tempo_milli = 120_000,
		tracks      = tracks,
		patterns    = patterns,
		samples     = samples,
		clips       = clips,
	}
	return p, dir
}

@(private = "file")
has_nonzero_pcm :: proc(bytes: []byte) -> bool {
	for b in bytes {
		if b != 0 {return true}
	}
	return false
}

@(private = "file")
file_mode :: proc(path: string) -> (posix.mode_t, bool) {
	cpath := strings.clone_to_cstring(path)
	st: posix.stat_t
	if posix.lstat(cpath, &st) != .OK {return {}, false}
	return st.st_mode, true
}

@(test)
render_range_slice_tail_and_analysis :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p, root := range_project(t, audio.fixture())
	defer os.remove_all(root)

	plan, comp_err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, comp_err, "") {return}

	full_path := fmt.aprintf("%s/full.wav", root)
	full_zero_path := fmt.aprintf("%s/full-zero.wav", root)
	full_stats, full_err := audio.render(&p, root, full_path, 48000)
	if !testing.expect_value(t, full_err, "") {return}
	testing.expect_value(t, full_stats.frames, plan.frames)
	testing.expect(t, plan.frames > plan.length)

	// Explicit (0, 0) preserves entire current behavior identically.
	zero_stats, zero_err := audio.render(&p, root, full_zero_path, 48000, files.INVALID, 0, 0)
	if !testing.expect_value(t, zero_err, "") {return}
	testing.expect_value(t, zero_stats, full_stats)
	full_wav, full_io := os.read_entire_file(full_path, context.allocator)
	zero_wav, zero_io := os.read_entire_file(full_zero_path, context.allocator)
	if !testing.expect(t, full_io == nil && zero_io == nil) {return}
	testing.expect(t, slice.equal(full_wav, zero_wav))

	// Render [100, 220) ticks = [2500, 5500) frames = 3000 exact frames.
	reg, reg_err := audio.region(plan, 100, 220)
	if !testing.expect_value(t, reg_err, "") {return}
	testing.expect_value(t, reg.start, 2500)
	testing.expect_value(t, reg.end, 5500)

	slice_path := fmt.aprintf("%s/slice.wav", root)
	slice_stats, slice_err := audio.render(&p, root, slice_path, 48000, files.INVALID, 100, 220)
	if !testing.expect_value(t, slice_err, "") {return}
	testing.expect_value(t, slice_stats.frames, reg.end - reg.start)
	testing.expect_value(t, slice_stats.rate, 48000)

	// Analysis-only render must match file render stats identically.
	analysis_stats, analysis_err := audio.render(&p, root, "", 48000, files.INVALID, 100, 220)
	if !testing.expect_value(t, analysis_err, "") {return}
	testing.expect_value(t, analysis_stats, slice_stats)

	// Verify WAV header and bit-for-bit PCM equality with the full render slice.
	slice_wav, slice_io := os.read_entire_file(slice_path, context.allocator)
	if !testing.expect(t, slice_io == nil) {return}
	if !testing.expect_value(t, len(slice_wav), 44 + 4 * 3000) {return}
	testing.expect(t, string(slice_wav[:4]) == "RIFF" && string(slice_wav[8:16]) == "WAVEfmt ")
	testing.expect_value(t, int(le.unchecked_get_u32le(slice_wav[4:])), len(slice_wav) - 8)
	testing.expect_value(t, int(le.unchecked_get_u32le(slice_wav[40:])), 4 * 3000)
	expected_pcm := full_wav[44 + 4 * reg.start:44 + 4 * reg.end]
	testing.expect(t, slice.equal(slice_wav[44:], expected_pcm))

	// Confirm the earlier note (n0) genuinely sounds at the beginning of the slice,
	// and that n1's tail past reg.end exists in full_wav but was excluded from slice_wav.
	testing.expect(t, has_nonzero_pcm(slice_wav[44:44 + 4 * 900]))
	testing.expect(t, has_nonzero_pcm(full_wav[44 + 4 * reg.end:44 + 4 * (reg.end + 1000)]))

	// Explicit start_tick=0 with non-zero end_tick uses region and excludes tails past end_tick.
	head_path := fmt.aprintf("%s/head.wav", root)
	head_stats, head_err := audio.render(&p, root, head_path, 48000, files.INVALID, 0, 220)
	if !testing.expect_value(t, head_err, "") {return}
	testing.expect_value(t, head_stats.frames, 5500)
	head_wav, head_io := os.read_entire_file(head_path, context.allocator)
	if !testing.expect(t, head_io == nil) {return}
	testing.expect(t, slice.equal(head_wav[44:], full_wav[44:44 + 4 * 5500]))

	// Explicit dir handle preserves output file and permission semantics identically.
	dir_fd, dir_err := files.open_dir(root)
	if !testing.expect_value(t, dir_err, "") {return}
	defer files.close(dir_fd)
	dir_stats, dir_render_err := audio.render(&p, root, "dir-slice.wav", 48000, dir_fd, 100, 220)
	if !testing.expect_value(t, dir_render_err, "") {return}
	testing.expect_value(t, dir_stats, slice_stats)
	dir_path := fmt.aprintf("%s/dir-slice.wav", root)
	dir_wav, dir_io := os.read_entire_file(dir_path, context.allocator)
	if !testing.expect(t, dir_io == nil) {return}
	testing.expect(t, slice.equal(dir_wav, slice_wav))
	full_mode, ok_full := file_mode(full_path)
	dir_mode, ok_dir := file_mode(dir_path)
	testing.expect(t, ok_full && ok_dir && full_mode == dir_mode)
}

@(test)
preview_range_caps_after_region_and_matches_slice :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p, root := range_project(t, audio.fixture())
	defer os.remove_all(root)

	full_path := fmt.aprintf("%s/full.wav", root)
	_, full_err := audio.render(&p, root, full_path, 48000)
	if !testing.expect_value(t, full_err, "") {return}
	full_wav, full_io := os.read_entire_file(full_path, context.allocator)
	if !testing.expect(t, full_io == nil) {return}

	// Range [100, 220) is [2500, 5500) = 3000 frames.
	// Preview cap smaller than range -> exact cap frames starting at 2500.
	cap_path := fmt.aprintf("%s/preview-cap.wav", root)
	cap_stats, cap_err := audio.preview(&p, root, cap_path, 48000, 1200, files.INVALID, 100, 220)
	if !testing.expect_value(t, cap_err, "") {return}
	testing.expect_value(t, cap_stats.frames, 1200)
	cap_ana, cap_ana_err := audio.preview(&p, root, "", 48000, 1200, files.INVALID, 100, 220)
	if !testing.expect_value(t, cap_ana_err, "") {return}
	testing.expect_value(t, cap_ana, cap_stats)
	cap_wav, cap_io := os.read_entire_file(cap_path, context.allocator)
	if !testing.expect(t, cap_io == nil) {return}
	testing.expect(t, slice.equal(cap_wav[44:], full_wav[44 + 4 * 2500:44 + 4 * 3700]))

	// Preview cap larger than range (5000 > 3000, while song is 8900) -> restricted to range first.
	wide_path := fmt.aprintf("%s/preview-wide.wav", root)
	wide_stats, wide_err := audio.preview(
		&p,
		root,
		wide_path,
		48000,
		5000,
		files.INVALID,
		100,
		220,
	)
	if !testing.expect_value(t, wide_err, "") {return}
	testing.expect_value(t, wide_stats.frames, 3000)
	wide_wav, wide_io := os.read_entire_file(wide_path, context.allocator)
	if !testing.expect(t, wide_io == nil) {return}
	testing.expect(t, slice.equal(wide_wav[44:], full_wav[44 + 4 * 2500:44 + 4 * 5500]))

	// Default (0, 0) preview matches legacy omitted-range preview.
	def_stats, def_err := audio.preview(&p, root, "", 48000, 1200)
	zero_stats, zero_err := audio.preview(&p, root, "", 48000, 1200, files.INVALID, 0, 0)
	if !testing.expect_value(t, def_err, "") || !testing.expect_value(t, zero_err, "") {return}
	testing.expect_value(t, def_stats, zero_stats)
}

@(test)
render_range_ten_minute_budget_on_long_song :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p, root := range_project(t, audio.fixture())
	defer os.remove_all(root)

	// At 8000 Hz, 120 BPM: 10 minutes = 4,800,000 frames = 1,152,000 ticks.
	// Place a clip at 0 and a late clip at 1,500,000 ticks (12.5 minutes).
	p.patterns = []model.Pattern {
		{
			id = "pattern",
			name = "Beat",
			length = 960,
			notes = []model.Note {
				{id = "n0", sample = "pulse", tick = 0, key = 60, velocity = 127},
			},
		},
	}
	p.clips = []model.Clip {
		{id = "early", track = "source", pattern = "pattern", tick = 0},
		{id = "late", track = "source", pattern = "pattern", tick = 1_500_000},
	}

	// Full render exceeds 10-minute budget.
	full_path := fmt.aprintf("%s/too-long.wav", root)
	_, full_err := audio.render(&p, root, full_path, 8000)
	testing.expect(t, strings.contains(full_err, "10 minutes"))
	testing.expect(t, !os.exists(full_path))

	// Short slice late in the >10-minute song fits within the 10-minute actual output budget.
	late_path := fmt.aprintf("%s/late.wav", root)
	late_stats, late_err := audio.render(
		&p,
		root,
		late_path,
		8000,
		files.INVALID,
		1_500_000,
		1_500_960,
	)
	if !testing.expect_value(t, late_err, "") {return}
	testing.expect_value(t, late_stats.frames, 4000)
	testing.expect(t, late_stats.peak > 0)
	late_ana, late_ana_err := audio.render(&p, root, "", 8000, files.INVALID, 1_500_000, 1_500_960)
	if !testing.expect_value(t, late_ana_err, "") {return}
	testing.expect_value(t, late_ana, late_stats)
	late_wav, late_io := os.read_entire_file(late_path, context.allocator)
	if !testing.expect(t, late_io == nil) {return}
	testing.expect_value(t, len(late_wav), 44 + 4 * 4000)
	testing.expect(t, has_nonzero_pcm(late_wav[44:]))

	// Range longer than 10 minutes (1,152,960 ticks = 4,804,000 frames > 4,800,000) fails render.
	over_path := fmt.aprintf("%s/over-range.wav", root)
	_, over_err := audio.render(&p, root, over_path, 8000, files.INVALID, 0, 1_152_960)
	testing.expect(t, strings.contains(over_err, "10 minutes"))
	testing.expect(t, !os.exists(over_path))

	// Preview on that same >10-minute range succeeds when capped under 10 minutes.
	prev_stats, prev_err := audio.preview(&p, root, "", 8000, 2000, files.INVALID, 0, 1_152_960)
	if !testing.expect_value(t, prev_err, "") {return}
	testing.expect_value(t, prev_stats.frames, 2000)
	testing.expect(t, prev_stats.peak > 0)

	// A short preview cannot request an unbounded history of DSP work.
	p.effects = []model.Effect{{id = "limit", kind = "limiter"}}
	_, limit_err := audio.preview(
		&p,
		root,
		over_path,
		8000,
		100,
		files.INVALID,
		1_500_000,
		1_500_960,
	)
	testing.expect(t, strings.contains(limit_err, "preroll") && !os.exists(over_path))
	_, stem_err := audio.stems(&p, root, over_path, 8000, 1_500_000, 1_500_960)
	testing.expect(t, strings.contains(stem_err, "preroll") && !os.exists(over_path))
}

@(test)
render_range_validation_and_file_preservation :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p, root := range_project(t, audio.fixture())
	defer os.remove_all(root)

	keep_path := fmt.aprintf("%s/keep.wav", root)
	sentinel := transmute([]byte)string("untouched")
	if !testing.expect(t, os.write_entire_file(keep_path, sentinel) == nil) {return}
	missing_path := fmt.aprintf("%s/never-created.wav", root)

	Bad_Range :: struct {
		start, end: int,
	}
	bad_ranges := []Bad_Range {
		{-1, 100},
		{100, 100},
		{200, 100},
		{100, 0},
		{0, 301},
		{0, model.MAX_TICK + 1},
	}
	for br in bad_ranges {
		_, r_err := audio.render(&p, root, keep_path, 48000, files.INVALID, br.start, br.end)
		testing.expect(t, r_err != "")
		_, p_err := audio.preview(
			&p,
			root,
			missing_path,
			48000,
			100,
			files.INVALID,
			br.start,
			br.end,
		)
		testing.expect(t, p_err != "")
	}

	// Non-positive preview cap also rejected cleanly on valid range.
	_, cap_err := audio.preview(&p, root, missing_path, 48000, 0, files.INVALID, 100, 220)
	testing.expect(t, cap_err != "")

	kept, keep_io := os.read_entire_file(keep_path, context.allocator)
	if !testing.expect(t, keep_io == nil) {return}
	testing.expect(t, slice.equal(kept, sentinel))
	testing.expect(t, !os.exists(missing_path))
}

@(test)
render_range_inherits_effect_state :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := range_project(t, audio.fixture())
	defer os.remove_all(root)
	// The first source voice ends at frame 3400. Its delayed wet signal
	// reaches the limiter at 4000 and is the only sound at the cut.
	p.effects = []model.Effect {
		{
			id = "comp",
			track = "source",
			kind = "compressor",
			parameters = []model.Parameter{{"threshold_db", -36}},
		},
		{
			id = "verb",
			track = "source",
			kind = "convolver",
			asset = "pulse",
			parameters = []model.Parameter{{"wet", 1}, {"pre_delay_ms", 62.5}},
		},
		{
			id = "limit",
			kind = "limiter",
			parameters = []model.Parameter{{"true_peak", 1}, {"ceiling_db", -8}},
		},
	}
	full_path, cut_path := fmt.aprintf("%s/full.wav", root), fmt.aprintf("%s/cut.wav", root)
	full, why := audio.render(&p, root, full_path, 48000)
	if !testing.expect_value(t, why, "") {return}
	testing.expect(t, full.frames > 7500)
	start, end := 171, 299
	cut, cut_err := audio.render(&p, root, cut_path, 48000, files.INVALID, start, end)
	if !testing.expect_value(t, cut_err, "") {return}
	measured, stats_err := audio.render(&p, root, "", 48000, files.INVALID, start, end)
	testing.expect(t, stats_err == "" && measured == cut)
	testing.expect_value(t, cut.frames, (end - start) * 25)
	full_wav, full_io := os.read_entire_file(full_path, context.allocator)
	cut_wav, cut_io := os.read_entire_file(cut_path, context.allocator)
	if !testing.expect(t, full_io == nil && cut_io == nil) {return}
	want := full_wav[44 + start * 25 * 4:44 + end * 25 * 4]
	testing.expect(t, has_nonzero_pcm(want[:150 * 4]))
	testing.expect(t, slice.equal(cut_wav[44:], want))

	preview_path := fmt.aprintf("%s/preview.wav", root)
	preview, preview_err := audio.preview(
		&p,
		root,
		preview_path,
		48000,
		111,
		files.INVALID,
		start,
		end,
	)
	if !testing.expect(t, preview_err == "" && preview.frames == 111) {return}
	pr, pr_io := os.read_entire_file(preview_path, context.allocator)
	testing.expect(t, pr_io == nil && slice.equal(pr[44:], want[:111 * 4]))
	folder := fmt.aprintf("%s/stems", root)
	report, stem_err := audio.stems(&p, root, folder, 48000, start, end)
	if !testing.expect(t, stem_err == "" && report.frames == cut.frames) {return}
	stem, stem_io := os.read_entire_file(fmt.aprintf("%s/source.wav", folder), context.allocator)
	testing.expect(t, stem_io == nil && slice.equal(stem[44:], want))
}
