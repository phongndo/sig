package audio_tests

import "../../src/audio"
import "../../src/files"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"

@(test)
split_stem_dir_posix_and_windows :: proc(t: ^testing.T) {
	Case :: struct {
		path:   string,
		parent: string,
		leaf:   string,
		ok:     bool,
	}

	posix_cases := []Case {
		{"stems", ".", "stems", true},
		{"stems/", ".", "stems", true},
		{"stems///", ".", "stems", true},
		{"./stems", ".", "stems", true},
		{"../stems", "..", "stems", true},
		{"out/stems", "out", "stems", true},
		{"out//stems/", "out", "stems", true},
		{"/stems", "/", "stems", true},
		{"/stems/", "/", "stems", true},
		{"//stems", "/", "stems", true},
		{"/tmp/project/stems", "/tmp/project", "stems", true},
		{"/tmp/project/stems///", "/tmp/project", "stems", true},
		{"", "", "", false},
		{"/", "", "", false},
		{"///", "", "", false},
		{".", "", "", false},
		{"./", "", "", false},
		{"..", "", "", false},
		{"/.", "", "", false},
		{"/..", "", "", false},
		{"/tmp/.", "", "", false},
		{"/tmp/..", "", "", false},
		{"a\\b", "", "", false},
		{"/tmp/a\\b", "", "", false},
		{"/tmp/stems\x00x", "", "", false},
	}
	for c in posix_cases {
		parent, leaf, ok := audio.split_stem_dir(c.path, false)
		testing.expect_value(t, ok, c.ok)
		if c.ok {
			testing.expect_value(t, parent, c.parent)
			testing.expect_value(t, leaf, c.leaf)
		}
	}

	win_cases := []Case {
		{"stems", ".", "stems", true},
		{"stems\\", ".", "stems", true},
		{"stems/", ".", "stems", true},
		{"stems/\\", ".", "stems", true},
		{".\\stems", ".", "stems", true},
		{"./stems", ".", "stems", true},
		{"..\\stems", "..", "stems", true},
		{"../stems", "..", "stems", true},
		{"out\\stems", "out", "stems", true},
		{"out/stems", "out", "stems", true},
		{"a\\b/c\\stems\\", "a\\b/c", "stems", true},
		{"a\\b\\\\stems", "a\\b", "stems", true},
		{"C:\\stems", "C:\\", "stems", true},
		{"C:\\stems\\", "C:\\", "stems", true},
		{"C:/stems", "C:/", "stems", true},
		{"C:/stems/", "C:/", "stems", true},
		{"C:\\\\stems", "C:\\", "stems", true},
		{"C://stems", "C:/", "stems", true},
		{"c:\\Users\\dp\\stems", "c:\\Users\\dp", "stems", true},
		{"C:/Users/artist/stems/", "C:/Users/artist", "stems", true},
		{"C:\\Users\\dp/stems\\", "C:\\Users\\dp", "stems", true},
		{"\\stems", "\\", "stems", true},
		{"/stems", "/", "stems", true},
		{"\\dir\\stems", "\\dir", "stems", true},
		{"/dir/stems", "/dir", "stems", true},
		{"\\\\server\\share\\stems", "\\\\server\\share\\", "stems", true},
		{"\\\\server\\share\\sub\\stems\\", "\\\\server\\share\\sub", "stems", true},
		{"//server/share/stems/", "//server/share/", "stems", true},
		{"//server/share/sub/stems", "//server/share/sub", "stems", true},
		{"\\\\?\\C:\\stems", "\\\\?\\C:\\", "stems", true},
		{"\\\\?\\C:\\dir\\stems\\", "\\\\?\\C:\\dir", "stems", true},
		{"\\\\?\\UNC\\server\\share\\stems", "\\\\?\\UNC\\server\\share\\", "stems", true},
		{"\\\\?\\UNC\\server\\share\\sub\\stems", "\\\\?\\UNC\\server\\share\\sub", "stems", true},
		{"", "", "", false},
		{"/", "", "", false},
		{"\\", "", "", false},
		{"//", "", "", false},
		{"\\\\", "", "", false},
		{"/\\", "", "", false},
		{"///", "", "", false},
		{"\\\\\\", "", "", false},
		{".", "", "", false},
		{"..", "", "", false},
		{".\\", "", "", false},
		{"..\\", "", "", false},
		{"C:", "", "", false},
		{"C:\\", "", "", false},
		{"C:/", "", "", false},
		{"C:\\\\", "", "", false},
		{"C://", "", "", false},
		{"C:stems", "", "", false},
		{"C:dir\\stems", "", "", false},
		{"C:\\.", "", "", false},
		{"C:\\..", "", "", false},
		{"C:/dir/.", "", "", false},
		{"C:\\dir\\..", "", "", false},
		{"C:\\dir\\stems:ads", "", "", false},
		{"C:\\dir:ads\\stems", "", "", false},
		{"stems:ads", "", "", false},
		{"\\\\server", "", "", false},
		{"\\\\server\\", "", "", false},
		{"\\\\server\\share", "", "", false},
		{"\\\\server\\share\\", "", "", false},
		{"//server/share", "", "", false},
		{"//server/share/", "", "", false},
		{"\\\\server\\share\\.", "", "", false},
		{"\\\\server\\share\\..", "", "", false},
		{"//?/C:/stems", "", "", false},
		{"\\\\.\\C:\\stems", "", "", false},
		{"\\\\?\\C:", "", "", false},
		{"\\\\?\\C:\\", "", "", false},
		{"\\\\?\\C:/stems", "", "", false},
		{"\\\\?\\C:\\dir/stems", "", "", false},
		{"\\\\?\\UNC\\server\\share", "", "", false},
		{"\\\\?\\UNC\\server\\share\\", "", "", false},
		{"C:\\dir\\stems\x00x", "", "", false},
	}
	for c in win_cases {
		parent, leaf, ok := audio.split_stem_dir(c.path, true)
		testing.expect_value(t, ok, c.ok)
		if c.ok {
			testing.expect_value(t, parent, c.parent)
			testing.expect_value(t, leaf, c.leaf)
		}
	}
}

@(test)
directory_child_create_remove_and_sync :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-stemdir-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)

	parent, open_err := files.open_dir(tmp)
	if !testing.expect_value(t, open_err, "") {return}
	defer files.close(parent)

	// Invalid descriptor and bad leaf names are rejected safely.
	testing.expect(t, files.create_child(files.INVALID, "ok") != "")
	for bad in ([]string{"", ".", "..", "a/b", "a\\b", "a\x00b"}) {
		testing.expect(t, files.create_child(parent, bad) != "")
		files.remove_empty_child(parent, bad)
	}
	files.remove_empty_child(files.INVALID, "ok")
	files.sync_dir(files.INVALID)

	// Create new directory, verify exact duplicate message with no clobber.
	testing.expect_value(t, files.create_child(parent, "stems"), "")
	files.sync_dir(parent)
	inside := fmt.aprintf("%s/stems/keep.txt", tmp)
	sentinel := transmute([]byte)string("preserve-me")
	testing.expect(t, os.write_entire_file(inside, sentinel) == nil)
	testing.expect_value(t, files.create_child(parent, "stems"), "output directory already exists")

	// remove_empty_child must not delete a non-empty directory.
	files.remove_empty_child(parent, "stems")
	kept, read_err := os.read_entire_file(inside, context.allocator)
	if !testing.expect(t, read_err == nil) {return}
	testing.expect(t, slice.equal(kept, sentinel))

	// Existing regular file must not be clobbered.
	reg := fmt.aprintf("%s/regular", tmp)
	testing.expect(t, os.write_entire_file(reg, sentinel) == nil)
	testing.expect_value(
		t,
		files.create_child(parent, "regular"),
		"output directory already exists",
	)
	files.remove_empty_child(parent, "regular")
	kept_reg, reg_err := os.read_entire_file(reg, context.allocator)
	if !testing.expect(t, reg_err == nil) {return}
	testing.expect(t, slice.equal(kept_reg, sentinel))

	// Empty child directory can be removed cleanly.
	testing.expect_value(t, files.create_child(parent, "empty"), "")
	testing.expect(t, os.exists(fmt.aprintf("%s/empty", tmp)))
	files.remove_empty_child(parent, "empty")
	testing.expect(t, !os.exists(fmt.aprintf("%s/empty", tmp)))

	when ODIN_OS != .Windows {
		// Symlinks (live and dangling) must never be followed or clobbered.
		real_dir := fmt.aprintf("%s/real", tmp)
		testing.expect(t, os.mkdir(real_dir) == nil)
		testing.expect(t, os.symlink(real_dir, fmt.aprintf("%s/live-link", tmp)) == nil)
		testing.expect_value(
			t,
			files.create_child(parent, "live-link"),
			"output directory already exists",
		)
		files.remove_empty_child(parent, "live-link")
		testing.expect(t, os.exists(real_dir))

		dangling_dst := fmt.aprintf("%s/never", tmp)
		testing.expect(t, os.symlink(dangling_dst, fmt.aprintf("%s/dangling", tmp)) == nil)
		testing.expect_value(
			t,
			files.create_child(parent, "dangling"),
			"output directory already exists",
		)
		testing.expect(t, !os.exists(dangling_dst))
	}
}
