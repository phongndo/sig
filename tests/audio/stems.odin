package audio_tests

import "../../src/audio"
import "../../src/model"
import le "core:encoding/endian"
import "core:fmt"
import "core:math"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
stem_sine_wav :: proc(rate, frames: int, freq_hz: f64, amp: f64) -> []byte {
	out := make([]byte, 44 + frames * 2)
	copy(out[0:4], "RIFF")
	le.unchecked_put_u32le(out[4:8], u32(36 + frames * 2))
	copy(out[8:16], "WAVEfmt ")
	le.unchecked_put_u32le(out[16:20], 16)
	le.unchecked_put_u16le(out[20:22], 1)
	le.unchecked_put_u16le(out[22:24], 1)
	le.unchecked_put_u32le(out[24:28], u32(rate))
	le.unchecked_put_u32le(out[28:32], u32(rate * 2))
	le.unchecked_put_u16le(out[32:34], 2)
	le.unchecked_put_u16le(out[34:36], 16)
	copy(out[36:40], "data")
	le.unchecked_put_u32le(out[40:44], u32(frames * 2))
	for i in 0 ..< frames {
		env := f64(frames - i) / f64(frames)
		v := math.sin(2 * math.PI * freq_hz * f64(i) / f64(rate)) * amp * env
		q := i16(clamp(math.round(v * 32767.0), -32768.0, 32767.0))
		le.unchecked_put_u16le(out[44 + 2 * i:], u16(q))
	}
	return out
}

@(private = "file")
stem_bundle :: proc(t: ^testing.T) -> (p: model.Project, root: string) {
	dir, err := os.mkdir_temp("", "sig audio stems-*", context.allocator)
	assert(err == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", dir)) == nil)
	testing.expect(
		t,
		os.write_entire_file(
			fmt.aprintf("%s/assets/kick.wav", dir),
			stem_sine_wav(48000, 1200, 110.0, 0.45),
		) ==
		nil,
	)
	testing.expect(
		t,
		os.write_entire_file(
			fmt.aprintf("%s/assets/bass.wav", dir),
			stem_sine_wav(48000, 3600, 220.0, 0.35),
		) ==
		nil,
	)
	testing.expect(
		t,
		os.write_entire_file(
			fmt.aprintf("%s/assets/lead.wav", dir),
			stem_sine_wav(48000, 2000, 660.0, 0.30),
		) ==
		nil,
	)

	tracks := make([]model.Track, 5)
	tracks[0] = {
		id      = "drums",
		name    = "Drums",
		gain_db = -3,
		pan     = -0.6,
	}
	tracks[1] = {
		id      = "bass",
		name    = "Bass",
		gain_db = 2,
		pan     = 0.4,
	}
	tracks[2] = {
		id      = "lead",
		name    = "Lead",
		gain_db = -1,
		pan     = 0.25,
	}
	tracks[3] = {
		id      = "pad",
		name    = "Pad",
		gain_db = 0,
		pan     = 0,
		muted   = true,
	}
	tracks[4] = {
		id      = "empty",
		name    = "Empty",
		gain_db = 0,
		pan     = 0,
	}

	samples := make([]model.Sample, 3)
	samples[0] = {
		id   = "kick",
		name = "Kick",
	}
	samples[1] = {
		id         = "bass",
		name       = "Bass",
		loop_start = 100,
		loop_end   = 900,
	}
	samples[2] = {
		id   = "lead",
		name = "Lead",
	}

	// At 120 BPM, 48 kHz: 1 tick = 25 frames. Pattern length = 200 ticks = 5000 frames.
	patterns := make([]model.Pattern, 4)
	patterns[0] = {
		id     = "p_drums",
		name   = "Drums",
		length = 200,
		notes  = slice.clone(
			[]model.Note {
				{id = "k0", sample = "kick", tick = 0, key = 60, velocity = 120},
				{id = "k1", sample = "kick", tick = 100, key = 60, velocity = 90},
			},
		),
	}
	patterns[1] = {
		id     = "p_bass",
		name   = "Bass",
		length = 200,
		notes  = slice.clone(
			[]model.Note {
				// Gated looped note plus a late one-shot whose 3600-frame tail extends past 5000.
				{id = "b0", sample = "bass", tick = 20, key = 60, velocity = 110, duration = 80},
				{id = "b1", sample = "bass", tick = 160, key = 60, velocity = 100, duration = 0},
			},
		),
	}
	patterns[2] = {
		id     = "p_lead",
		name   = "Lead",
		length = 200,
		notes  = slice.clone(
			[]model.Note {
				// Overlapping two-voice chord to test polyphony preservation.
				{id = "l0", sample = "lead", tick = 40, key = 60, velocity = 105},
				{id = "l1", sample = "lead", tick = 40, key = 67, velocity = 95},
			},
		),
	}
	patterns[3] = {
		id     = "p_pad",
		name   = "Pad",
		length = 200,
		notes  = slice.clone(
			[]model.Note{{id = "p0", sample = "lead", tick = 0, key = 60, velocity = 127}},
		),
	}

	clips := make([]model.Clip, 5)
	clips[0] = {
		id      = "c_drums_on",
		track   = "drums",
		pattern = "p_drums",
		tick    = 0,
	}
	// Muted clip on drums at tick 200 extends arrangement length to 400 ticks (10000 frames)
	// while remaining silent.
	clips[1] = {
		id      = "c_drums_off",
		track   = "drums",
		pattern = "p_drums",
		tick    = 200,
		muted   = true,
	}
	// Bass clip at tick 200: b1 at tick 360 (frame 9000) + 3600 frames -> tail reaches frame 12600 > 10000.
	clips[2] = {
		id      = "c_bass",
		track   = "bass",
		pattern = "p_bass",
		tick    = 200,
	}
	clips[3] = {
		id      = "c_lead",
		track   = "lead",
		pattern = "p_lead",
		tick    = 0,
	}
	clips[4] = {
		id      = "c_pad",
		track   = "pad",
		pattern = "p_pad",
		tick    = 0,
	}

	p = {
		name        = "StemSuite",
		tempo_milli = 120_000,
		tracks      = tracks,
		samples     = samples,
		patterns    = patterns,
		clips       = clips,
	}
	return p, dir
}

@(private = "file")
read_wav_pcm :: proc(t: ^testing.T, path: string, want_frames, want_rate: int) -> []byte {
	data, err := os.read_entire_file(path, context.allocator)
	if !testing.expect(t, err == nil, path) {return nil}
	if !testing.expect_value(t, len(data), 44 + 4 * want_frames) {return nil}
	testing.expect(t, string(data[:4]) == "RIFF" && string(data[8:16]) == "WAVEfmt ")
	testing.expect_value(t, int(le.unchecked_get_u32le(data[4:])), len(data) - 8)
	testing.expect_value(t, int(le.unchecked_get_u16le(data[20:])), 1)
	testing.expect_value(t, int(le.unchecked_get_u16le(data[22:])), 2)
	testing.expect_value(t, int(le.unchecked_get_u32le(data[24:])), want_rate)
	testing.expect_value(t, int(le.unchecked_get_u32le(data[40:])), 4 * want_frames)
	return data[44:]
}

@(private = "file")
all_zero_bytes :: proc(data: []byte) -> bool {
	for b in data {
		if b != 0 {return false}
	}
	return true
}

@(private = "file")
isolated_reference_project :: proc(base: ^model.Project, keep_track: int) -> model.Project {
	ref := base^
	tracks := slice.clone(base.tracks)
	for &tr, i in tracks {
		if i != keep_track {
			tr.muted = true
			tr.solo = false
		}
	}
	ref.tracks = tracks
	return ref
}

@(test)
stems_isolated_references_mix_mute_solo_clip_mute :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p, root := stem_bundle(t)
	defer os.remove_all(root)

	full_path := fmt.aprintf("%s/full.wav", root)
	full_stats, full_err := audio.render(&p, root, full_path, 48000)
	if !testing.expect_value(t, full_err, "") {return}
	testing.expect(t, full_stats.frames == 12600)
	full_pcm := read_wav_pcm(t, full_path, full_stats.frames, 48000)
	if full_pcm == nil {return}

	stems_dir := fmt.aprintf("%s/stems", root)
	rep, stem_err := audio.stems(&p, root, stems_dir, 48000)
	if !testing.expect_value(t, stem_err, "") {return}
	testing.expect_value(
		t,
		rep,
		audio.Stem_Report{tracks = 5, frames = full_stats.frames, rate = 48000},
	)

	// Verify exact directory entries: only the 5 expected <track.id>.wav files (no leftover temps).
	entries, dir_err := os.read_all_directory_by_path(stems_dir, context.allocator)
	if !testing.expect(t, dir_err == nil) {return}
	testing.expect_value(t, len(entries), 5)

	// Compare every stem against an independently rendered isolated reference.
	stems_pcm := make([][]byte, len(p.tracks))
	for tr, ti in p.tracks {
		stem_path := fmt.aprintf("%s/%s.wav", stems_dir, tr.id)
		pcm := read_wav_pcm(t, stem_path, rep.frames, 48000)
		if pcm == nil {return}
		stems_pcm[ti] = pcm

		ref := isolated_reference_project(&p, ti)
		ref_path := fmt.aprintf("%s/ref-%s.wav", root, tr.id)
		ref_stats, ref_err := audio.render(&ref, root, ref_path, 48000)
		if !testing.expect_value(t, ref_err, "") {return}
		ref_pcm := read_wav_pcm(t, ref_path, ref_stats.frames, 48000)
		if ref_pcm == nil {return}

		testing.expect(t, ref_stats.frames <= rep.frames)
		testing.expect(t, slice.equal(pcm[:len(ref_pcm)], ref_pcm))
		if len(ref_pcm) < len(pcm) {
			testing.expect(t, all_zero_bytes(pcm[len(ref_pcm):]))
		}
	}

	// Muted track (pad) and empty track (empty) must be pure digital silence.
	testing.expect(t, all_zero_bytes(stems_pcm[3]))
	testing.expect(t, all_zero_bytes(stems_pcm[4]))
	// Drums muted clip at tick 200 (frames 5000..12600) must be silent.
	testing.expect(t, !all_zero_bytes(stems_pcm[0][:4 * 4000]))
	testing.expect(t, all_zero_bytes(stems_pcm[0][4 * 5000:]))
	// Verify gain/pan without normalization on drums (-3 dB, pan -0.6 -> L > R and peak < 0.5).
	drums_peak_l, drums_peak_r := 0, 0
	for i := 0; i < rep.frames; i += 1 {
		l := abs(int(i16(le.unchecked_get_u16le(stems_pcm[0][4 * i:]))))
		r := abs(int(i16(le.unchecked_get_u16le(stems_pcm[0][4 * i + 2:]))))
		drums_peak_l = max(drums_peak_l, l)
		drums_peak_r = max(drums_peak_r, r)
	}
	testing.expect(t, drums_peak_l > drums_peak_r && drums_peak_r > 0 && drums_peak_l < 16384)
	// Bass tail past arrangement length (frames 10000..12600) must be present and non-zero.
	testing.expect(t, !all_zero_bytes(stems_pcm[1][4 * 10000:]))

	// Verify sample alignment and lack of normalization: sum of stems matches full mix within PCM16 rounding.
	max_diff := 0
	for i := 0; i < rep.frames * 2; i += 1 {
		sum := 0
		for ti in 0 ..< len(p.tracks) {
			sum += int(i16(le.unchecked_get_u16le(stems_pcm[ti][2 * i:])))
		}
		sum = clamp(sum, -32768, 32767)
		mix := int(i16(le.unchecked_get_u16le(full_pcm[2 * i:])))
		max_diff = max(max_diff, abs(sum - mix))
	}
	testing.expect(t, max_diff <= 2)

	// Solo routing: soloing bass silences drums and lead while keeping all 5 stem files aligned.
	p_solo := p
	solo_tracks := slice.clone(p.tracks)
	solo_tracks[1].solo = true
	p_solo.tracks = solo_tracks

	solo_mix_path := fmt.aprintf("%s/solo-mix.wav", root)
	solo_stats, solo_mix_err := audio.render(&p_solo, root, solo_mix_path, 48000)
	if !testing.expect_value(t, solo_mix_err, "") {return}
	solo_mix_pcm := read_wav_pcm(t, solo_mix_path, solo_stats.frames, 48000)

	solo_dir := fmt.aprintf("%s/stems-solo", root)
	solo_rep, solo_err := audio.stems(&p_solo, root, solo_dir, 48000)
	if !testing.expect_value(t, solo_err, "") {return}
	testing.expect_value(
		t,
		solo_rep,
		audio.Stem_Report{tracks = 5, frames = solo_stats.frames, rate = 48000},
	)
	for tr, ti in p_solo.tracks {
		pcm := read_wav_pcm(t, fmt.aprintf("%s/%s.wav", solo_dir, tr.id), solo_rep.frames, 48000)
		if pcm == nil {return}
		if ti == 1 {
			testing.expect(t, slice.equal(pcm, solo_mix_pcm))
		} else {
			testing.expect(t, all_zero_bytes(pcm))
		}
	}
}

@(test)
stems_range_alignment_and_early_note_seek :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p, root := stem_bundle(t)
	defer os.remove_all(root)

	full_dir := fmt.aprintf("%s/full-stems", root)
	full_rep, full_err := audio.stems(&p, root, full_dir, 48000)
	if !testing.expect_value(t, full_err, "") {return}

	// Range [60, 260) ticks = [1500, 6500) frames:
	// - lead note at tick 40 (frame 1000) crosses INTO frame 1500 (seek retains earlier note)
	// - bass note at tick 220 (frame 5500) decays PAST frame 6500 (no tail past end_tick)
	range_dir := fmt.aprintf("%s/range-stems", root)
	range_rep, range_err := audio.stems(&p, root, range_dir, 48000, 60, 260)
	if !testing.expect_value(t, range_err, "") {return}
	testing.expect_value(t, range_rep, audio.Stem_Report{tracks = 5, frames = 5000, rate = 48000})

	for tr in p.tracks {
		full_pcm := read_wav_pcm(
			t,
			fmt.aprintf("%s/%s.wav", full_dir, tr.id),
			full_rep.frames,
			48000,
		)
		range_pcm := read_wav_pcm(
			t,
			fmt.aprintf("%s/%s.wav", range_dir, tr.id),
			range_rep.frames,
			48000,
		)
		if full_pcm == nil || range_pcm == nil {return}
		testing.expect(t, slice.equal(range_pcm, full_pcm[4 * 1500:4 * 6500]))
	}
	// Confirm lead has non-zero energy right at the start of the slice from earlier onset.
	lead_range := read_wav_pcm(t, fmt.aprintf("%s/lead.wav", range_dir), range_rep.frames, 48000)
	testing.expect(t, !all_zero_bytes(lead_range[:4 * 500]))
}

@(test)
stems_preflight_malformed_missing_assets_and_caps :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p, root := stem_bundle(t)
	defer os.remove_all(root)

	// Unrelated sibling file outside any requested stem target must remain untouched.
	outside_path := fmt.aprintf("%s/keep.txt", root)
	sentinel := transmute([]byte)string("outside-preserved")
	if !testing.expect(t, os.write_entire_file(outside_path, sentinel) == nil) {return}

	target := fmt.aprintf("%s/should-not-exist", root)

	// Nil project & invalid output directory paths.
	_, err := audio.stems(nil, root, target, 48000)
	testing.expect(t, err != "")
	for bad_out in ([]string{"", "/", ".", "..", fmt.aprintf("%s/.", root), fmt.aprintf("%s/..", root)}) {
		_, err = audio.stems(&p, root, bad_out, 48000)
		testing.expect(t, err != "")
	}

	// Zero tracks.
	{
		bad := p
		bad.tracks = nil
		bad.clips = nil
		_, err = audio.stems(&bad, root, target, 48000)
		testing.expect(t, err != "")
	}

	// Invalid and duplicate track IDs.
	for bad_id in ([]string{"", "../escape", "BadID"}) {
		bad := p
		tr := slice.clone(p.tracks)
		tr[0].id = bad_id
		bad.tracks = tr
		_, err = audio.stems(&bad, root, target, 48000)
		testing.expect(t, err != "")
	}
	{
		bad := p
		tr := slice.clone(p.tracks)
		tr[1].id = tr[0].id
		bad.tracks = tr
		_, err = audio.stems(&bad, root, target, 48000)
		testing.expect(t, err != "")
	}

	// Empty arrangement (no clips).
	{
		bad := p
		bad.clips = nil
		_, err = audio.stems(&bad, root, target, 48000)
		testing.expect(t, err != "")
	}

	// Invalid tick ranges.
	for r in ([][2]int{{-1, 100}, {100, 100}, {200, 100}, {0, 401}}) {
		_, err = audio.stems(&p, root, target, 48000, r[0], r[1])
		testing.expect(t, err != "")
	}

	// Missing WAV asset referenced by an audible track.
	{
		bad := p
		samples := make([]model.Sample, len(p.samples) + 1)
		copy(samples, p.samples)
		samples[len(p.samples)] = {
			id   = "ghost",
			name = "Ghost",
		}
		bad.samples = samples
		pats := slice.clone(p.patterns)
		pats[0].notes = []model.Note {
			{id = "g0", sample = "ghost", tick = 0, key = 60, velocity = 100},
		}
		bad.patterns = pats
		_, err = audio.stems(&bad, root, target, 48000)
		testing.expect(t, err != "")
	}

	// Per-stem 10-minute cap and total 2 GiB cap (both rejected in preflight without disk writes).
	{
		// 10 min @ 192 kHz, 120 BPM = 115,200,000 frames = 1,152,000 ticks.
		// 5 tracks * ~460.8 MB = ~2.30 GiB > 2 GiB (while each stem <= 10 min).
		big := model.Project {
			name        = "CapTest",
			tempo_milli = 120_000,
			tracks      = p.tracks, // 5 tracks
			samples     = p.samples,
			patterns    = []model.Pattern{{id = "p0", name = "P", length = 960}},
			clips       = []model.Clip {
				{id = "c0", track = "drums", pattern = "p0", tick = 1_152_000 - 960},
			},
		}
		_, err = audio.stems(&big, root, target, 192000)
		testing.expect(t, strings.contains(err, "2 GiB"))

		// Exceeding 10 minutes on a single track at 8000 Hz fails per-stem cap,
		// while an explicit short range late in that >10-min song succeeds.
		long := model.Project {
			name        = "LongSong",
			tempo_milli = 120_000,
			tracks      = p.tracks[:2],
			samples     = p.samples,
			patterns    = []model.Pattern {
				{
					id = "p0",
					name = "Beat",
					length = 960,
					notes = []model.Note {
						{id = "n0", sample = "kick", tick = 0, key = 60, velocity = 100},
					},
				},
			},
			clips       = []model.Clip {
				{id = "c0", track = "drums", pattern = "p0", tick = 0},
				{id = "c1", track = "drums", pattern = "p0", tick = 1_500_000},
			},
		}
		_, err = audio.stems(&long, root, target, 8000)
		testing.expect(t, strings.contains(err, "10 minutes"))

		late_dir := fmt.aprintf("%s/late-stems", root)
		late_rep, late_err := audio.stems(&long, root, late_dir, 8000, 1_500_000, 1_500_960)
		if !testing.expect_value(t, late_err, "") {return}
		testing.expect_value(
			t,
			late_rep,
			audio.Stem_Report{tracks = 2, frames = 4000, rate = 8000},
		)
	}

	// Target was never created on any failure, and outside sibling file is intact.
	testing.expect(t, !os.exists(target))
	kept, keep_err := os.read_entire_file(outside_path, context.allocator)
	if !testing.expect(t, keep_err == nil) {return}
	testing.expect(t, slice.equal(kept, sentinel))
}

@(test)
stems_refuse_overwrite_and_symlinks :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p, root := stem_bundle(t)
	defer os.remove_all(root)

	// 1. Existing directory must never be overwritten or cleaned up.
	existing_dir := fmt.aprintf("%s/existing", root)
	testing.expect(t, os.mkdir(existing_dir) == nil)
	existing_inside := fmt.aprintf("%s/keep.wav", existing_dir)
	sentinel := transmute([]byte)string("do-not-touch")
	testing.expect(t, os.write_entire_file(existing_inside, sentinel) == nil)

	_, err := audio.stems(&p, root, existing_dir, 48000)
	testing.expect(t, err != "")
	_, err = audio.stems(&p, root, fmt.aprintf("%s/", existing_dir), 48000)
	testing.expect(t, err != "")
	kept, io_err := os.read_entire_file(existing_inside, context.allocator)
	if !testing.expect(t, io_err == nil) {return}
	testing.expect(t, slice.equal(kept, sentinel))

	// 2. Existing regular file at target path must never be overwritten.
	existing_file := fmt.aprintf("%s/file-target", root)
	testing.expect(t, os.write_entire_file(existing_file, sentinel) == nil)
	_, err = audio.stems(&p, root, existing_file, 48000)
	testing.expect(t, err != "")
	kept_file, io_err2 := os.read_entire_file(existing_file, context.allocator)
	if !testing.expect(t, io_err2 == nil) {return}
	testing.expect(t, slice.equal(kept_file, sentinel))

	// 3. Live symlink at target path (with or without trailing slash) must be rejected.
	real_target := fmt.aprintf("%s/real-target", root)
	testing.expect(t, os.mkdir(real_target) == nil)
	sym_target := fmt.aprintf("%s/sym-target", root)
	testing.expect(
		t,
		posix.symlink(
			strings.clone_to_cstring(real_target),
			strings.clone_to_cstring(sym_target),
		) ==
		.OK,
	)
	_, err = audio.stems(&p, root, sym_target, 48000)
	testing.expect(t, err != "")
	_, err = audio.stems(&p, root, fmt.aprintf("%s/", sym_target), 48000)
	testing.expect(t, err != "")
	real_entries, re_err := os.read_all_directory_by_path(real_target, context.allocator)
	if !testing.expect(t, re_err == nil) {return}
	testing.expect_value(t, len(real_entries), 0)

	// 4. Dangling symlink at target path must be rejected without creating target.
	dangling_dst := fmt.aprintf("%s/never-made", root)
	sym_dangling := fmt.aprintf("%s/sym-dangling", root)
	testing.expect(
		t,
		posix.symlink(
			strings.clone_to_cstring(dangling_dst),
			strings.clone_to_cstring(sym_dangling),
		) ==
		.OK,
	)
	_, err = audio.stems(&p, root, sym_dangling, 48000)
	testing.expect(t, err != "")
	testing.expect(t, !os.exists(dangling_dst))

	// 5. Symlinked parent directory must be rejected without creating child inside real target.
	sym_parent_child := fmt.aprintf("%s/new-child", sym_target)
	_, err = audio.stems(&p, root, sym_parent_child, 48000)
	testing.expect(t, err != "")
	real_entries2, re_err2 := os.read_all_directory_by_path(real_target, context.allocator)
	if !testing.expect(t, re_err2 == nil) {return}
	testing.expect_value(t, len(real_entries2), 0)
}
