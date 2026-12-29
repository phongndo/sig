package library_tests

import "../../src/audio"
import "../../src/library"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

@(private)
make_temp_dir :: proc(t: ^testing.T, pattern: string) -> string {
	dir, err := os.mkdir_temp("", pattern, context.allocator)
	testing.expect(t, err == nil, pattern)
	assert(err == nil)
	return dir
}

@(private)
has_sig_temp_files :: proc(dir: string) -> bool {
	entries, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		return true
	}
	for entry in entries {
		if strings.has_prefix(entry.name, ".sig-write-") {
			return true
		}
	}
	return false
}

@(test)
scan_absent_root_is_readonly_and_empty :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp := make_temp_dir(t, "sig-lib-absent-*")
	defer os.remove_all(tmp)

	missing_parent := join_os_path(tmp, "Missing")
	absent := join_os_path(missing_parent, "Samples")
	cat, err := library.scan(absent)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(cat.entries), 0)
	testing.expect(t, !cat.truncated)
	testing.expect_value(t, cat.skipped, 0)
	testing.expect(t, !os.exists(absent))
	testing.expect(t, !os.exists(missing_parent))

	// Empty dir argument is rejected and never falls back to real user folders.
	_, empty_err := library.scan("")
	testing.expect(t, empty_err != "")
	_, read_empty_err := library.read("", "kick.wav")
	testing.expect(t, read_empty_err != "")
	testing.expect(t, library.save("", "kick.wav", audio.fixture()) != "")
}

@(test)
scan_nested_unicode_filters_and_deterministic_order :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp := make_temp_dir(t, "sig-lib-scan-*")
	defer os.remove_all(tmp)

	lib := join_os_path(tmp, "library")
	testing.expect(t, os.mkdir(lib) == nil)

	wav := audio.fixture()

	// Nested directories including Unicode and spaces.
	drums := join_os_path(lib, "drums")
	kits := join_os_path(lib, "Kits Ü")
	sub_jp := join_os_path(kits, "日本語 サンプル")
	hidden_dir := join_os_path(lib, ".hidden")
	testing.expect(t, os.mkdir(drums) == nil)
	testing.expect(t, os.mkdir(kits) == nil)
	testing.expect(t, os.mkdir(sub_jp) == nil)
	testing.expect(t, os.mkdir(hidden_dir) == nil)

	// Valid WAV fixtures.
	testing.expect(t, os.write_entire_file(join_os_path(lib, "zebra.wav"), wav) == nil)
	testing.expect(t, os.write_entire_file(join_os_path(drums, "hat.WAV"), wav) == nil)
	testing.expect(t, os.write_entire_file(join_os_path(kits, "Sub Kick 01.Wav"), wav) == nil)
	testing.expect(t, os.write_entire_file(join_os_path(sub_jp, "ベル 01.wav"), wav) == nil)

	// Ignored entries:
	// 1. Hidden dot-files + hidden dir (hidden dir contents must not be traversed)
	testing.expect(t, os.write_entire_file(join_os_path(lib, ".secret.wav"), wav) == nil)
	testing.expect(t, os.write_entire_file(join_os_path(drums, ".wav"), wav) == nil)
	testing.expect(t, os.write_entire_file(join_os_path(hidden_dir, "inside.wav"), wav) == nil)
	// 2. Non-WAV files
	testing.expect(
		t,
		os.write_entire_file(join_os_path(lib, "readme.txt"), transmute([]byte)string("hi")) ==
		nil,
	)
	testing.expect(
		t,
		os.write_entire_file(join_os_path(drums, "loop.mp3"), transmute([]byte)string("mp3")) ==
		nil,
	)
	// 3. Oversized WAV (> audio.MAX_FILE_BYTES)
	make_sparse_file(t, join_os_path(lib, "huge.wav"), i64(audio.MAX_FILE_BYTES) + 1)

	// Scan with trailing slash to confirm normalization.
	cat, err := library.scan(fmt.aprintf("%s/", lib))
	testing.expect_value(t, err, "")
	testing.expect(t, !cat.truncated)
	// Skipped: .hidden, .secret.wav, .wav, readme.txt, loop.mp3, huge.wav = 6.
	testing.expect_value(t, cat.skipped, 6)
	if !testing.expect_value(t, len(cat.entries), 4) {return}

	expected := [4]string {
		"Kits Ü/Sub Kick 01.Wav",
		"Kits Ü/日本語 サンプル/ベル 01.wav",
		"drums/hat.WAV",
		"zebra.wav",
	}
	for want, i in expected {
		testing.expect_value(t, cat.entries[i].path, want)
		testing.expect_value(t, cat.entries[i].bytes, len(wav))
	}

	// Reading the oversized file via read() must fail cleanly.
	_, huge_err := library.read(lib, "huge.wav")
	testing.expect(t, huge_err != "")
}

@(test)
scan_depth_limit :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp := make_temp_dir(t, "sig-lib-depth-*")
	defer os.remove_all(tmp)

	wav := audio.fixture()
	cur := tmp
	for i in 1 ..= library.MAX_DEPTH {
		cur = join_os_path(cur, fmt.aprintf("d%d", i))
		testing.expect(t, os.mkdir(cur) == nil)
	}
	// Depth 8 file must be included.
	testing.expect(t, os.write_entire_file(join_os_path(cur, "at8.wav"), wav) == nil)
	// Depth 9 directory must trigger truncation and not be descended into.
	too_deep := join_os_path(cur, "d9")
	testing.expect(t, os.mkdir(too_deep) == nil)
	testing.expect(t, os.write_entire_file(join_os_path(too_deep, "at9.wav"), wav) == nil)

	cat, err := library.scan(tmp)
	testing.expect_value(t, err, "")
	testing.expect(t, cat.truncated)
	testing.expect_value(t, cat.skipped, 1)
	if !testing.expect_value(t, len(cat.entries), 1) {return}
	testing.expect_value(t, cat.entries[0].path, "d1/d2/d3/d4/d5/d6/d7/d8/at8.wav")

	// read() and save() also enforce MAX_DEPTH.
	got, rerr := library.read(tmp, "d1/d2/d3/d4/d5/d6/d7/d8/at8.wav")
	testing.expect_value(t, rerr, "")
	testing.expect(t, slice.equal(got, wav))

	_, deep_rerr := library.read(tmp, "d1/d2/d3/d4/d5/d6/d7/d8/d9/at9.wav")
	testing.expect(t, deep_rerr != "")
	testing.expect(t, library.save(tmp, "d1/d2/d3/d4/d5/d6/d7/d8/d9/new.wav", wav) != "")
}

@(test)
save_read_validation_nested_and_no_overwrite :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp := make_temp_dir(t, "sig-lib-save-*")
	defer os.remove_all(tmp)

	wav := audio.fixture()
	music := join_os_path(tmp, "Music")
	sig_dir := join_os_path(music, "Sig")
	lib := join_os_path(sig_dir, "Samples")

	// Invalid WAV or invalid path must NOT create an absent root.
	testing.expect(t, library.save(lib, "bad.wav", transmute([]byte)string("not a wav")) != "")
	testing.expect(t, library.save(lib, "empty.wav", nil) != "")
	testing.expect(t, library.save(lib, "notes.txt", wav) != "")
	testing.expect(t, library.save(lib, "../escape.wav", wav) != "")
	testing.expect(t, library.save(lib, "drums/kick.wav", wav) != "")
	testing.expect(t, !os.exists(lib))
	testing.expect(t, !os.exists(music))

	// Oversized payload rejected before touching disk.
	oversized := make([]byte, audio.MAX_FILE_BYTES + 1)
	testing.expect(t, library.save(lib, "big.wav", oversized) != "")
	testing.expect(t, !os.exists(lib))

	// Top-level save creates absent root automatically.
	testing.expect_value(t, library.save(lib, "kick.wav", wav), "")
	testing.expect(t, os.exists(lib))
	testing.expect(t, !has_sig_temp_files(lib))

	got, rerr := library.read(lib, "kick.wav")
	testing.expect_value(t, rerr, "")
	testing.expect(t, slice.equal(got, wav))

	// Never overwrite existing file.
	wav2 := slice.clone(wav)
	wav2[len(wav2) - 1] ~= 0x01
	testing.expect(t, audio.validate(wav2) == "")
	testing.expect(t, library.save(lib, "kick.wav", wav2) != "")
	still, rerr2 := library.read(lib, "kick.wav")
	testing.expect_value(t, rerr2, "")
	testing.expect(t, slice.equal(still, wav))

	// Save into existing nested Unicode/spaced directory succeeds; missing nested fails.
	nested := join_os_path(lib, "Drums Ü")
	testing.expect(t, os.mkdir(nested) == nil)
	testing.expect_value(t, library.save(lib, "Drums Ü/Open Hat.WAV", wav2), "")
	testing.expect(t, !has_sig_temp_files(nested))
	got2, rerr3 := library.read(lib, "Drums Ü/Open Hat.WAV")
	testing.expect_value(t, rerr3, "")
	testing.expect(t, slice.equal(got2, wav2))

	// Save into multi-level existing nested directories (descriptor-relative traversal).
	sub_a := join_os_path(lib, "a")
	sub_b := join_os_path(sub_a, "b")
	sub_c := join_os_path(sub_b, "c")
	testing.expect(t, os.mkdir(sub_a) == nil)
	testing.expect(t, os.mkdir(sub_b) == nil)
	testing.expect(t, os.mkdir(sub_c) == nil)
	testing.expect_value(t, library.save(lib, "a/b/c/deep.WAV", wav), "")
	got_deep, deep_rerr := library.read(lib, "a/b/c/deep.WAV")
	testing.expect_value(t, deep_rerr, "")
	testing.expect(t, slice.equal(got_deep, wav))

	// Regular file masquerading as a nested directory component is rejected.
	testing.expect(
		t,
		os.write_entire_file(join_os_path(lib, "notadir"), transmute([]byte)string("x")) == nil,
	)
	testing.expect(t, library.save(lib, "notadir/kick.wav", wav) != "")
	_, notadir_rerr := library.read(lib, "notadir/kick.wav")
	testing.expect(t, notadir_rerr != "")

	testing.expect(t, library.save(lib, "missing_dir/snare.wav", wav) != "")
	testing.expect(t, !os.exists(join_os_path(lib, "missing_dir")))

	// Regular file as root is rejected.
	file_root := join_os_path(tmp, "not-a-dir")
	testing.expect(t, os.write_entire_file(file_root, transmute([]byte)string("x")) == nil)
	_, fr_err := library.scan(file_root)
	testing.expect(t, fr_err != "")
	testing.expect(t, library.save(file_root, "a.wav", wav) != "")
	testing.expect(t, library.save(join_os_path(file_root, "sub"), "a.wav", wav) != "")

	// Invalid WAV stored on disk is rejected by read().
	testing.expect(
		t,
		os.write_entire_file(
			join_os_path(lib, "corrupt.wav"),
			transmute([]byte)string("RIFF0000WAVEjunk"),
		) ==
		nil,
	)
	_, corrupt_err := library.read(lib, "corrupt.wav")
	testing.expect(t, corrupt_err != "")

	// Empty 0-byte .wav on disk is rejected by read().
	testing.expect(t, os.write_entire_file(join_os_path(lib, "zero.wav"), nil) == nil)
	_, zero_err := library.read(lib, "zero.wav")
	testing.expect(t, zero_err != "")
}

@(test)
path_traversal_and_malformed_paths_rejected :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp := make_temp_dir(t, "sig-lib-paths-*")
	defer os.remove_all(tmp)

	lib := join_os_path(tmp, "lib")
	testing.expect(t, os.mkdir(lib) == nil)
	wav := audio.fixture()

	bad_paths := []string {
		"",
		"/",
		"/secret.wav",
		"../outside/secret.wav",
		"drums/../../outside/secret.wav",
		"./secret.wav",
		"drums/./hat.wav",
		"drums//hat.wav",
		"drums/",
		`drums\hat.wav`,
		"bad\x00.wav",
		".hidden.wav",
		".hidden/hat.wav",
		"drums/.hat.wav",
		".wav",
		"plain.txt",
		"\xff\xfe.wav",
	}
	for p in bad_paths {
		_, re := library.read(lib, p)
		testing.expect(t, re != "", p)
		se := library.save(lib, p, wav)
		testing.expect(t, se != "", p)
	}
}

@(test)
matches_case_insensitive_tokens :: proc(t: ^testing.T) {
	e1 := library.Entry {
		path  = "drums/808 Open Hat.WAV",
		bytes = 4844,
	}
	e2 := library.Entry {
		path  = "Kits Ü/日本語/Clap (Dry).wav",
		bytes = 4844,
	}

	testing.expect(t, library.matches(e1, ""))
	testing.expect(t, library.matches(e1, "   \t\n  "))
	testing.expect(t, library.matches(e1, "hat"))
	testing.expect(t, library.matches(e1, "DRUM WAV"))
	testing.expect(t, library.matches(e1, "hat 808 drums"))
	testing.expect(t, library.matches(e1, "OPEN   .wav"))
	testing.expect(t, !library.matches(e1, "808 kick"))
	testing.expect(t, !library.matches(e1, "snare"))

	testing.expect(t, library.matches(e2, "kits ü"))
	testing.expect(t, library.matches(e2, "ÜMLAUT") == false)
	testing.expect(t, library.matches(e2, "Ü DRY"))
	testing.expect(t, library.matches(e2, "日本語 clap"))
	testing.expect(t, !library.matches(e2, "日本語 hat"))
}

@(test)
caller_heap_allocator_has_no_leaks :: proc(t: ^testing.T) {
	// Uses Odin's default test tracking allocator (no arena) to confirm
	// internal scratch is self-contained and caller owns only return values.
	tmp_arena: vm.Arena
	defer vm.arena_destroy(&tmp_arena)
	ta := vm.arena_allocator(&tmp_arena)

	tmp, err := os.mkdir_temp("", "sig-lib-leak-*", ta)
	assert(err == nil)
	defer os.remove_all(tmp)

	wav: []byte
	lib: string
	{
		context.allocator = ta
		wav = audio.fixture()
		lib = join_os_path(tmp, "Samples")
	}

	testing.expect_value(t, library.save(lib, "kick.wav", wav), "")
	// Failed calls must not leak into caller allocator.
	testing.expect(t, library.save(lib, "kick.wav", wav) != "")
	_, bad_rerr := library.read(lib, "missing.wav")
	testing.expect(t, bad_rerr != "")

	got, rerr := library.read(lib, "kick.wav")
	defer delete(got)
	testing.expect_value(t, rerr, "")
	testing.expect(t, slice.equal(got, wav))

	cat, serr := library.scan(lib)
	defer {
		for e in cat.entries {
			delete(e.path)
		}
		delete(cat.entries)
	}
	testing.expect_value(t, serr, "")
	if !testing.expect_value(t, len(cat.entries), 1) {return}
	testing.expect_value(t, cat.entries[0].path, "kick.wav")
}

@(test)
scan_max_entries_limit_is_deterministic :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp := make_temp_dir(t, "sig-lib-max-*")
	defer os.remove_all(tmp)

	total := library.MAX_ENTRIES + 3
	for i in 0 ..< total {
		touch_empty_file(t, join_os_path(tmp, fmt.aprintf("s%05d.wav", i)))
	}

	cat, err := library.scan(tmp)
	testing.expect_value(t, err, "")
	testing.expect(t, cat.truncated)
	if !testing.expect_value(t, len(cat.entries), library.MAX_ENTRIES) {return}
	testing.expect_value(t, cat.entries[0].path, "s00000.wav")
	testing.expect_value(
		t,
		cat.entries[library.MAX_ENTRIES - 1].path,
		fmt.aprintf("s%05d.wav", library.MAX_ENTRIES - 1),
	)
}
