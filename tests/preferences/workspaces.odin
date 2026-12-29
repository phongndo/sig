package preferences_test

import pref "../../src/preferences"
import ws "../../src/workspace"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private)
free_list :: proc(items: []string) {
	for s in items {delete(s)}
	delete(items)
}

@(private)
make_temp_dir :: proc(t: ^testing.T, prefix: string) -> (string, bool) {
	dir, err := os.mkdir_temp("", prefix, context.allocator)
	if !testing.expect(t, err == nil) {return "", false}
	return dir, true
}

@(private)
join_path :: proc(dir, leaf: string, allocator := context.allocator) -> string {
	when ODIN_OS == .Windows {
		return fmt.aprintf(`%s\%s`, dir, leaf, allocator = allocator)
	} else {
		return fmt.aprintf("%s/%s", dir, leaf, allocator = allocator)
	}
}

@(test)
slug_portability_and_windows_reserved :: proc(t: ^testing.T) {
	good := [?]string{"a", "0", "live-mix", "beat_01", "console", "null", "aux-1", "com10"}
	for name in good {
		testing.expectf(t, pref.valid_slug(name), "expected valid slug %q", name)
	}
	too_long := strings.repeat("a", pref.MAX_SLUG + 1)
	defer delete(too_long)
	bad := [?]string {
		"",
		".",
		"..",
		"../escape",
		"a/b",
		"a\\b",
		"-leading",
		"_leading",
		"Upper",
		"has space",
		"bad.json",
		"nul\x00name",
		"con",
		"prn",
		"aux",
		"nul",
		"com0",
		"com1",
		"com9",
		"lpt0",
		"lpt1",
		"lpt9",
		too_long,
	}
	for name in bad {
		testing.expectf(t, !pref.valid_slug(name), "expected invalid slug %q", name)
	}
}

@(test)
save_load_list_remove_and_atomics :: proc(t: ^testing.T) {
	base, ok := make_temp_dir(t, "sig-pref-crud-*")
	if !ok {return}
	defer {os.remove_all(base); delete(base)}
	mid := join_path(base, "sig")
	dir := join_path(mid, "workspaces")
	defer {delete(mid); delete(dir)}

	// Listing a missing directory returns empty list without creating it.
	empty_list, lerr := pref.list(dir)
	testing.expect_value(t, lerr, "")
	testing.expect_value(t, len(empty_list), 0)
	testing.expect(t, !os.exists(dir))

	// Save creates nested user directories and preset file atomically.
	def := ws.default_workspace()
	testing.expect_value(t, pref.save(dir, "live-mix", &def), "")
	testing.expect(t, !has_temp_files(dir))

	// Roundtrip load matches canonical default workspace.
	loaded, err := pref.load(dir, "live-mix")
	testing.expect_value(t, err, "")
	raw_a, _ := ws.encode(&def)
	raw_b, _ := ws.encode(&loaded)
	defer {delete(raw_a); delete(raw_b)}
	testing.expect_value(t, string(raw_b), string(raw_a))

	// Failed atomic overwrite leaves previous preset intact and no temp files.
	bad_ws := ws.Workspace {
		root = ws.NONE,
	}
	testing.expect(t, pref.save(dir, "live-mix", &bad_ws) != "")
	still_ok, err2 := pref.load(dir, "live-mix")
	testing.expect_value(t, err2, "")
	testing.expect(t, ws.valid(&still_ok))
	testing.expect(t, !has_temp_files(dir))

	// Valid overwrite atomically replaces previous content.
	roll_only := ws.single(.Roll)
	testing.expect_value(t, pref.save(dir, "live-mix", &roll_only), "")
	replaced, err3 := pref.load(dir, "live-mix")
	testing.expect_value(t, err3, "")
	testing.expect_value(t, replaced, roll_only)
	testing.expect(t, !has_temp_files(dir))

	// Sorted listing and removal.
	testing.expect_value(t, pref.save(dir, "z-last", &def), "")
	testing.expect_value(t, pref.save(dir, "a_first", &roll_only), "")
	items, err4 := pref.list(dir)
	defer free_list(items)
	testing.expect_value(t, err4, "")
	if testing.expect_value(t, len(items), 3) {
		testing.expect_value(t, items[0], "a_first")
		testing.expect_value(t, items[1], "live-mix")
		testing.expect_value(t, items[2], "z-last")
	}

	testing.expect_value(t, pref.remove(dir, "live-mix"), "")
	testing.expect(t, pref.remove(dir, "live-mix") != "")
	_, load_gone := pref.load(dir, "live-mix")
	testing.expect(t, load_gone != "")
	after, err5 := pref.list(dir)
	defer free_list(after)
	testing.expect_value(t, err5, "")
	testing.expect_value(t, len(after), 2)
}

@(test)
sorted_cap_32_presets :: proc(t: ^testing.T) {
	base, ok := make_temp_dir(t, "sig-pref-cap-*")
	if !ok {return}
	defer {os.remove_all(base); delete(base)}
	dir := join_path(base, "workspaces")
	defer delete(dir)

	w := ws.single(.Arrangement)
	for i in 0 ..< pref.MAX_PRESETS {
		name := fmt.tprintf("p-%02d", pref.MAX_PRESETS - 1 - i)
		testing.expect_value(t, pref.save(dir, name, &w), "")
	}
	// Saving a 33rd new preset is rejected, while overwriting an existing one succeeds.
	testing.expect(t, pref.save(dir, "p-99", &w) != "")
	w2 := ws.single(.Mixer)
	testing.expect_value(t, pref.save(dir, "p-00", &w2), "")

	// Even if extra .json files exist on disk, list returns sorted cap 32.
	raw, _ := ws.encode(&w)
	defer delete(raw)
	extra_a := join_path(dir, "a-extra.json")
	extra_z := join_path(dir, "z-extra.json")
	defer {delete(extra_a); delete(extra_z)}
	testing.expect(t, os.write_entire_file(extra_a, raw) == nil)
	testing.expect(t, os.write_entire_file(extra_z, raw) == nil)

	items, err := pref.list(dir)
	defer free_list(items)
	testing.expect_value(t, err, "")
	if testing.expect_value(t, len(items), pref.MAX_PRESETS) {
		testing.expect_value(t, items[0], "a-extra")
		testing.expect_value(t, items[1], "p-00")
		testing.expect_value(t, items[pref.MAX_PRESETS - 1], "p-30")
	}
}

@(test)
malformed_files_and_directory_traps :: proc(t: ^testing.T) {
	base, ok := make_temp_dir(t, "sig-pref-bad-*")
	if !ok {return}
	defer {os.remove_all(base); delete(base)}
	dir := join_path(base, "workspaces")
	defer delete(dir)

	w := ws.single(.Roll)
	testing.expect_value(t, pref.save(dir, "good", &w), "")

	// Reject malformed slugs on save/load/remove.
	for bad in ([5]string{"../escape", "con", "Upper", "a/b", "bad.json"}) {
		testing.expect(t, pref.save(dir, bad, &w) != "")
		_, lerr := pref.load(dir, bad)
		testing.expect(t, lerr != "")
		testing.expect(t, pref.remove(dir, bad) != "")
	}

	// Reject corrupt, empty, and oversized preset files on load.
	corrupt := join_path(dir, "corrupt.json")
	empty := join_path(dir, "empty.json")
	huge := join_path(dir, "huge.json")
	subdir_preset := join_path(dir, "folder.json")
	defer {delete(corrupt); delete(empty); delete(huge); delete(subdir_preset)}

	testing.expect(
		t,
		os.write_entire_file(corrupt, transmute([]byte)string(`{"version":99}`)) == nil,
	)
	_, cerr := pref.load(dir, "corrupt")
	testing.expect(t, cerr != "")

	testing.expect(t, os.write_entire_file(empty, []byte{}) == nil)
	_, eerr := pref.load(dir, "empty")
	testing.expect(t, eerr != "")

	big := make([]byte, ws.MAX_PRESET_BYTES + 16)
	defer delete(big)
	for &b in big {b = ' '}
	testing.expect(t, os.write_entire_file(huge, big) == nil)
	_, herr := pref.load(dir, "huge")
	testing.expect(t, herr != "")

	// Reject subdirectory masquerading as a preset file and omit it from list().
	testing.expect(t, os.make_directory(subdir_preset) == nil)
	_, sub_lerr := pref.load(dir, "folder")
	testing.expect(t, sub_lerr != "")
	testing.expect(t, pref.save(dir, "folder", &w) != "")
	testing.expect(t, pref.remove(dir, "folder") != "")

	listed, lierr := pref.list(dir)
	defer free_list(listed)
	testing.expect_value(t, lierr, "")
	for name in listed {
		testing.expect(t, name != "folder")
	}
}
