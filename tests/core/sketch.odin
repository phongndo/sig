package core_tests

import "../../src/api"
import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "../../src/session"
import "../../src/store"
import le "core:encoding/endian"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
make_pcm16_wav :: proc(total_bytes: int, allocator := context.allocator) -> []byte {
	data_bytes := total_bytes - 44
	out := make([]byte, total_bytes, allocator)
	copy(out[0:4], "RIFF")
	le.unchecked_put_u32le(out[4:], u32(total_bytes - 8))
	copy(out[8:16], "WAVEfmt ")
	le.unchecked_put_u32le(out[16:], 16)
	le.unchecked_put_u16le(out[20:], 1)
	le.unchecked_put_u16le(out[22:], 1)
	le.unchecked_put_u32le(out[24:], 48000)
	le.unchecked_put_u32le(out[28:], 48000 * 2)
	le.unchecked_put_u16le(out[32:], 2)
	le.unchecked_put_u16le(out[34:], 16)
	copy(out[36:40], "data")
	le.unchecked_put_u32le(out[40:], u32(data_bytes))
	return out
}

@(private = "file")
build_source_project :: proc(t: ^testing.T, root: string) -> int {
	testing.expect_value(t, store.create(root, "Original Song"), "")
	s, err := store.load(root)
	testing.expect_value(t, err, "")
	if s == nil {return -1}

	kick, kick_err := audio.percussion("kick")
	snare, snare_err := audio.percussion("snare")
	testing.expect_value(t, kick_err, "")
	testing.expect_value(t, snare_err, "")
	testing.expect_value(t, files.publish(fmt.aprintf("%s/assets/kick.wav", root), kick), "")
	testing.expect_value(t, files.publish(fmt.aprintf("%s/assets/snare.wav", root), snare), "")
	// Unreferenced asset (e.g. from an undone import) must not be copied into the sketch.
	testing.expect_value(t, files.publish(fmt.aprintf("%s/assets/orphan.wav", root), kick), "")

	long_id := strings.repeat("t", 64)
	testing.expect_value(
		t,
		session.apply(
			s,
			{
				origin = "cli",
				commands = []session.Command {
					session.Tempo{132500},
					session.Import{"kick", "Velvet Kick"},
					session.Import{"snare", "Paper Snare"},
					session.Track_Create{"drums", "Drums"},
					session.Track_MIDI_Channel{"drums", 10},
					session.Mixer_Set{"drums", -7.5, -0.45},
					session.Mixer_Mute{"drums", true},
					session.Track_Create{long_id, "Lead Synth"},
					session.Mixer_Set{long_id, 3.0, 0.8},
					session.Mixer_Solo{long_id, true},
					session.Pattern_Create{"verse", "Verse", 4},
					session.Note_Insert{"verse", "n1", "kick", 0, 60, 110, nil},
					session.Note_Insert{"verse", "n2", "snare", 960, 60, 100, nil},
					session.Clip_Insert{"c1", "drums", "verse", model.BAR, nil},
				},
			},
		),
		"",
	)
	// Create both undo and redo history entries on source.
	testing.expect_value(
		t,
		session.apply(
			s,
			{
				origin = "cli",
				commands = []session.Command {
					session.Note_Insert{"verse", "n3", "kick", 1920, 60, 90, nil},
				},
			},
		),
		"",
	)
	testing.expect_value(t, session.travel(s, false, nil, "cli"), "")
	testing.expect(t, len(s.undo) > 0 && len(s.redo) > 0)
	testing.expect_value(t, store.save(root, s), "")
	return s.revision
}

@(test)
sketch_preserves_kit_and_resets_music :: proc(t: ^testing.T) {
	fn: proc(_: string, _: string, _: string, _: string, _: int) -> string = api.sketch
	testing.expect(t, fn != nil)

	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, e := os.mkdir_temp("", "sig-sketch-*", context.allocator)
	testing.expect(t, e == nil)
	defer os.remove_all(tmp)

	src := fmt.aprintf("%s/source.sigproj", tmp)
	rev := build_source_project(t, src)
	if rev < 0 {return}

	dst := fmt.aprintf("%s/fresh.sigproj", tmp)
	testing.expect_value(t, api.sketch(src, dst, "Fresh Kit", "cli", rev), "")

	// Also allow unchecked expected_revision < 0.
	dst2 := fmt.aprintf("%s/unchecked.sigproj", tmp)
	testing.expect_value(t, api.sketch(src, dst2, "Unchecked", "desktop", -1), "")

	h, head_err := api.head(dst)
	testing.expect_value(t, head_err, "")
	if h.project == nil {return}
	testing.expect_value(t, h.revision, 1)
	testing.expect_value(t, h.origin, "cli")
	testing.expect_value(t, h.undo_depth, 0)
	testing.expect_value(t, h.redo_depth, 0)

	p := h.project
	testing.expect_value(t, p.name, "Fresh Kit")
	testing.expect_value(t, p.tempo_milli, 132500)

	long_id := strings.repeat("t", 64)
	if !testing.expect_value(t, len(p.tracks), 2) {return}
	testing.expect_value(
		t,
		p.tracks[0],
		model.Track{"drums", "Drums", -7.5, -0.45, false, false, 0, 10},
	)
	testing.expect_value(
		t,
		p.tracks[1],
		model.Track{long_id, "Lead Synth", 3.0, 0.8, false, false, 0, 0},
	)

	if !testing.expect_value(t, len(p.patterns), 2) {return}
	if !testing.expect_value(t, len(p.clips), 2) {return}
	for track, i in p.tracks {
		pat := p.patterns[i]
		clip := p.clips[i]
		testing.expect_value(t, pat.length, 2 * model.BAR)
		testing.expect_value(t, len(pat.notes), 0)
		testing.expect_value(t, clip.track, track.id)
		testing.expect_value(t, clip.pattern, pat.id)
		testing.expect_value(t, clip.tick, 0)
	}

	if !testing.expect_value(t, len(p.samples), 2) {return}
	testing.expect_value(t, p.samples[0], model.Sample{id = "kick", name = "Velvet Kick"})
	testing.expect_value(t, p.samples[1], model.Sample{id = "snare", name = "Paper Snare"})
	testing.expect(t, !os.exists(fmt.aprintf("%s/assets/orphan.wav", dst)))

	// Verify WAV bytes match and are independent files (different inodes).
	for id in ([]string{"kick", "snare"}) {
		src_wav := fmt.aprintf("%s/assets/%s.wav", src, id)
		dst_wav := fmt.aprintf("%s/assets/%s.wav", dst, id)
		src_bytes, r1 := os.read_entire_file(src_wav, context.allocator)
		dst_bytes, r2 := os.read_entire_file(dst_wav, context.allocator)
		testing.expect(t, r1 == nil && r2 == nil)
		testing.expect_value(t, string(dst_bytes), string(src_bytes))
		si, se1 := os.lstat(src_wav, context.allocator)
		di, se2 := os.lstat(dst_wav, context.allocator)
		testing.expect(t, se1 == nil && se2 == nil && si.inode != di.inode)
	}

	// Removing source leaves destination fully usable and renderable.
	testing.expect(t, os.remove_all(src) == nil)
	loaded, load_err := store.load(dst)
	testing.expect_value(t, load_err, "")
	if loaded == nil {return}
	testing.expect(t, session.travel(loaded, false, nil, "cli") != "")
	testing.expect_value(
		t,
		session.apply(
			loaded,
			{
				origin = "cli",
				commands = []session.Command {
					session.Note_Insert{p.patterns[0].id, "hit1", "kick", 0, 60, 120, nil},
				},
			},
		),
		"",
	)
	testing.expect_value(t, store.save(dst, loaded), "")
	plan, comp_err := audio.compile(&loaded.project, dst, 48000)
	testing.expect_value(t, comp_err, "")
	testing.expect(t, plan != nil && plan.frames > 0)
}

@(test)
sketch_default_track_when_source_has_none :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, e := os.mkdir_temp("", "sig-sketch-empty-*", context.allocator)
	testing.expect(t, e == nil)
	defer os.remove_all(tmp)

	src := fmt.aprintf("%s/empty.sigproj", tmp)
	testing.expect_value(t, store.create(src, "Empty"), "")
	s, load_err := store.load(src)
	testing.expect_value(t, load_err, "")
	if s == nil {return}
	testing.expect_value(
		t,
		session.apply(s, {origin = "test", commands = []session.Command{session.Tempo{94000}}}),
		"",
	)
	testing.expect_value(t, store.save(src, s), "")

	dst := fmt.aprintf("%s/starter.sigproj", tmp)
	testing.expect_value(t, api.sketch(src, dst, "Starter", "test", s.revision), "")

	h, head_err := api.head(dst)
	testing.expect_value(t, head_err, "")
	if h.project == nil {return}
	testing.expect_value(t, h.revision, 1)
	testing.expect_value(t, h.undo_depth, 0)
	testing.expect_value(t, h.redo_depth, 0)
	testing.expect_value(t, h.project.name, "Starter")
	testing.expect_value(t, h.project.tempo_milli, 94000)
	if !testing.expect_value(t, len(h.project.tracks), 1) {return}
	if !testing.expect_value(t, len(h.project.patterns), 1) {return}
	if !testing.expect_value(t, len(h.project.clips), 1) {return}
	testing.expect_value(t, h.project.tracks[0].gain_db, 0.0)
	testing.expect_value(t, h.project.tracks[0].pan, 0.0)
	testing.expect_value(t, h.project.tracks[0].muted, false)
	testing.expect_value(t, h.project.tracks[0].solo, false)
	testing.expect_value(t, h.project.patterns[0].length, 2 * model.BAR)
	testing.expect_value(t, len(h.project.patterns[0].notes), 0)
	testing.expect_value(t, h.project.clips[0].track, h.project.tracks[0].id)
	testing.expect_value(t, h.project.clips[0].pattern, h.project.patterns[0].id)
	testing.expect_value(t, h.project.clips[0].tick, 0)
}

@(test)
sketch_errors_no_overwrite_and_cleanup :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, e := os.mkdir_temp("", "sig-sketch-err-*", context.allocator)
	testing.expect(t, e == nil)
	defer os.remove_all(tmp)

	src := fmt.aprintf("%s/source.sigproj", tmp)
	rev := build_source_project(t, src)
	if rev < 0 {return}

	// Reject MCP origin, bad origin, bad name, bad destination suffix, revision mismatch, missing source.
	dst := fmt.aprintf("%s/out.sigproj", tmp)
	testing.expect(t, api.sketch(src, dst, "Ok", "mcp", -1) != "")
	testing.expect(t, api.sketch(src, dst, "Ok", "bad\x01origin", -1) != "")
	testing.expect(t, api.sketch(src, dst, "", "cli", -1) != "")
	testing.expect(t, api.sketch(src, dst, "bad\nname", "cli", -1) != "")
	testing.expect(t, api.sketch(src, fmt.aprintf("%s/noext", tmp), "Ok", "cli", -1) != "")
	testing.expect(t, api.sketch(src, fmt.aprintf("%s/.sigproj", tmp), "Ok", "cli", -1) != "")
	// The returned diagnostic must remain readable after both scratch arenas
	// have been destroyed, including dynamically formatted revision numbers.
	testing.expect_value(
		t,
		api.sketch(src, dst, "Ok", "cli", rev + 1),
		fmt.aprintf("expected revision %d, found %d", rev + 1, rev),
	)
	testing.expect(
		t,
		api.sketch(fmt.aprintf("%s/missing.sigproj", tmp), dst, "Ok", "cli", -1) != "",
	)
	testing.expect(t, !os.exists(dst))

	// Never overwrite or remove an existing destination directory, file, or the source itself.
	existing_dir := fmt.aprintf("%s/existing.sigproj", tmp)
	testing.expect(t, os.mkdir(existing_dir) == nil)
	sentinel := fmt.aprintf("%s/keep.txt", existing_dir)
	testing.expect(t, os.write_entire_file(sentinel, "keep") == nil)
	testing.expect(t, api.sketch(src, existing_dir, "Ok", "cli", -1) != "")
	kept, keep_err := os.read_entire_file(sentinel, context.allocator)
	testing.expect(t, keep_err == nil && string(kept) == "keep")

	existing_file := fmt.aprintf("%s/file.sigproj", tmp)
	testing.expect(t, os.write_entire_file(existing_file, "file") == nil)
	testing.expect(t, api.sketch(src, existing_file, "Ok", "cli", -1) != "")
	kept_file, kf_err := os.read_entire_file(existing_file, context.allocator)
	testing.expect(t, kf_err == nil && string(kept_file) == "file")

	testing.expect(t, api.sketch(src, src, "Ok", "cli", -1) != "")
	testing.expect(t, os.exists(fmt.aprintf("%s/project.json", src)))

	// Corrupt second WAV after valid first WAV -> failure cleans up own created files and dir.
	snare_path := fmt.aprintf("%s/assets/snare.wav", src)
	snare_orig, orig_err := os.read_entire_file(snare_path, context.allocator)
	testing.expect(t, orig_err == nil)
	testing.expect(t, os.write_entire_file(snare_path, "not a wav") == nil)
	corrupt_dst := fmt.aprintf("%s/corrupt.sigproj", tmp)
	testing.expect(t, api.sketch(src, corrupt_dst, "Corrupt", "cli", -1) != "")
	testing.expect(t, !os.exists(corrupt_dst))

	// Missing second WAV -> failure cleans up own created files and dir.
	testing.expect(t, os.remove(snare_path) == nil)
	missing_dst := fmt.aprintf("%s/missing_wav.sigproj", tmp)
	testing.expect(t, api.sketch(src, missing_dst, "Missing", "cli", -1) != "")
	testing.expect(t, !os.exists(missing_dst))

	// Symlinked WAV -> failure cleans up own created files and dir.
	outside := fmt.aprintf("%s/outside.wav", tmp)
	testing.expect(t, os.write_entire_file(outside, snare_orig) == nil)
	testing.expect(t, os.symlink(outside, snare_path) == nil)
	link_dst := fmt.aprintf("%s/symlink_wav.sigproj", tmp)
	testing.expect(t, api.sketch(src, link_dst, "Link", "cli", -1) != "")
	testing.expect(t, !os.exists(link_dst))

	// Symlinked source assets directory -> rejected before creating destination.
	real_assets := fmt.aprintf("%s/real_assets", tmp)
	testing.expect(t, os.rename(fmt.aprintf("%s/assets", src), real_assets) == nil)
	testing.expect(t, os.symlink(real_assets, fmt.aprintf("%s/assets", src)) == nil)
	link_dir_dst := fmt.aprintf("%s/symlink_dir.sigproj", tmp)
	testing.expect(t, api.sketch(src, link_dir_dst, "LinkDir", "cli", -1) != "")
	testing.expect(t, !os.exists(link_dir_dst))
}

@(test)
sketch_audio_budget_and_arena_isolation :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, e := os.mkdir_temp("", "sig-sketch-budget-*", context.allocator)
	testing.expect(t, e == nil)
	defer os.remove_all(tmp)

	src := fmt.aprintf("%s/big.sigproj", tmp)
	testing.expect_value(t, store.create(src, "Big Kit"), "")
	s, load_err := store.load(src)
	testing.expect_value(t, load_err, "")
	if s == nil {return}

	// Build 8 valid 16 MiB WAVs (exact 128 MiB limit) using a separate scratch arena.
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	big_wav := make_pcm16_wav(audio.MAX_FILE_BYTES, vm.arena_allocator(&scratch))
	testing.expect_value(t, audio.validate(big_wav), "")

	cmds := make([dynamic]session.Command, 0, 8)
	for i in 0 ..< 8 {
		id := fmt.aprintf("s%d", i)
		testing.expect_value(
			t,
			files.publish(fmt.aprintf("%s/assets/%s.wav", src, id), big_wav),
			"",
		)
		append(&cmds, session.Import{id, fmt.aprintf("Sample %d", i)})
	}
	testing.expect_value(t, session.apply(s, {origin = "test", commands = cmds[:]}), "")
	testing.expect_value(t, store.save(src, s), "")

	// Exact 128 MiB succeeds without accumulating WAV bytes in caller's session arena.
	dst_ok := fmt.aprintf("%s/exact128.sigproj", tmp)
	before_used := a.total_used
	ok_err := api.sketch(src, dst_ok, "Exact 128", "test", -1)
	after_used := a.total_used
	testing.expect_value(t, ok_err, "")
	testing.expect_value(t, after_used, before_used)

	// Adding one small valid WAV pushes total past 128 MiB -> fails and cleans up.
	kick, kick_err := audio.percussion("kick")
	testing.expect_value(t, kick_err, "")
	testing.expect_value(t, files.publish(fmt.aprintf("%s/assets/extra.wav", src), kick), "")
	testing.expect_value(
		t,
		session.apply(
			s,
			{origin = "test", commands = []session.Command{session.Import{"extra", "Extra"}}},
		),
		"",
	)
	testing.expect_value(t, store.save(src, s), "")

	dst_over := fmt.aprintf("%s/over128.sigproj", tmp)
	before_err_used := a.total_used
	over_err := api.sketch(src, dst_over, "Over 128", "test", -1)
	after_err_used := a.total_used
	testing.expect(t, over_err != "")
	testing.expect(t, !os.exists(dst_over))
	testing.expect(t, after_err_used - before_err_used < 4096)
}
