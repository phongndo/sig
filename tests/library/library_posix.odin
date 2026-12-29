#+build darwin, linux

package library_tests

import "../../src/audio"
import "../../src/library"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private)
join_os_path :: proc(dir, leaf: string) -> string {
	return fmt.aprintf("%s/%s", dir, leaf)
}

@(private)
make_sparse_file :: proc(t: ^testing.T, path: string, size: i64) {
	cpath := strings.clone_to_cstring(path)
	fd := posix.open(cpath, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR})
	testing.expect(t, fd >= 0, path)
	if fd < 0 {return}
	defer posix.close(fd)
	testing.expect(t, posix.ftruncate(fd, posix.off_t(size)) == .OK, path)
}

@(private)
touch_empty_file :: proc(t: ^testing.T, path: string) {
	fd := posix.open(
		strings.clone_to_cstring(path),
		{.WRONLY, .CREAT, .EXCL, .CLOEXEC},
		{.IRUSR, .IWUSR},
	)
	testing.expect(t, fd >= 0, path)
	if fd >= 0 {posix.close(fd)}
}

@(test)
root_env_override_and_home_fallback_without_disk_writes :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	prev_override, had_override := os.lookup_env("SIG_SAMPLE_LIBRARY", context.allocator)
	defer {
		if had_override {
			_ = os.set_env("SIG_SAMPLE_LIBRARY", prev_override)
		} else {
			_ = os.unset_env("SIG_SAMPLE_LIBRARY")
		}
	}

	tmp := make_temp_dir(t, "sig-lib-root-*")
	defer os.remove_all(tmp)

	absent := fmt.aprintf("%s/NeverCreated/Samples", tmp)
	testing.expect(t, os.set_env("SIG_SAMPLE_LIBRARY", fmt.aprintf("%s///", absent)) == nil)
	got := library.root()
	testing.expect_value(t, got, absent)
	testing.expect(t, !os.exists(absent))
	testing.expect(t, !os.exists(fmt.aprintf("%s/NeverCreated", tmp)))

	// Empty or unset SIG_SAMPLE_LIBRARY falls back to $HOME/Music/Sig/Samples
	// (string check only; never touches or scans the user's real directory).
	if home, ok := os.lookup_env("HOME", context.allocator); ok && home != "" {
		clean_home := strings.trim_right(home, "/")
		expected :=
			"/Music/Sig/Samples" if clean_home == "" else fmt.aprintf("%s/Music/Sig/Samples", clean_home)

		testing.expect(t, os.set_env("SIG_SAMPLE_LIBRARY", "") == nil)
		testing.expect_value(t, library.root(), expected)

		testing.expect(t, os.unset_env("SIG_SAMPLE_LIBRARY"))
		testing.expect_value(t, library.root(), expected)
	} else {
		testing.expect(t, os.unset_env("SIG_SAMPLE_LIBRARY"))
	}
}

@(test)
posix_symlink_and_fifo_rejection :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp := make_temp_dir(t, "sig-lib-posix-*")
	defer os.remove_all(tmp)

	lib := fmt.aprintf("%s/lib", tmp)
	outside := fmt.aprintf("%s/outside", tmp)
	drums := fmt.aprintf("%s/drums", lib)
	testing.expect(t, os.mkdir(lib) == nil)
	testing.expect(t, os.mkdir(outside) == nil)
	testing.expect(t, os.mkdir(drums) == nil)

	wav := audio.fixture()
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/secret.wav", outside), wav) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/hat.WAV", drums), wav) == nil)

	// 1. Symlinked root directory.
	sym_root := fmt.aprintf("%s/sym-root", tmp)
	testing.expect(
		t,
		posix.symlink(strings.clone_to_cstring(outside), strings.clone_to_cstring(sym_root)) ==
		.OK,
	)
	_, s_err := library.scan(sym_root)
	testing.expect(t, s_err != "")
	_, r_err := library.read(sym_root, "secret.wav")
	testing.expect(t, r_err != "")
	testing.expect(t, library.save(sym_root, "planted.wav", wav) != "")
	testing.expect(t, !os.exists(fmt.aprintf("%s/planted.wav", outside)))

	// 2. Absent root underneath a symlinked parent must NOT follow symlink to create dir.
	sym_child := fmt.aprintf("%s/Samples", sym_root)
	testing.expect(t, library.save(sym_child, "planted.wav", wav) != "")
	testing.expect(t, !os.exists(fmt.aprintf("%s/Samples", outside)))

	// 3. Dangling symlink root.
	dangling_root := fmt.aprintf("%s/dangling-root", tmp)
	testing.expect(
		t,
		posix.symlink(
			strings.clone_to_cstring(fmt.aprintf("%s/does-not-exist", tmp)),
			strings.clone_to_cstring(dangling_root),
		) ==
		.OK,
	)
	_, dr_scan_err := library.scan(dangling_root)
	testing.expect(t, dr_scan_err != "")
	testing.expect(t, library.save(dangling_root, "planted.wav", wav) != "")

	// 4. Symlinked subdirectory inside real root.
	testing.expect(
		t,
		posix.symlink(
			strings.clone_to_cstring(outside),
			strings.clone_to_cstring(fmt.aprintf("%s/linkdir", lib)),
		) ==
		.OK,
	)
	_, sub_rerr := library.read(lib, "linkdir/secret.wav")
	testing.expect(t, sub_rerr != "")
	testing.expect(t, library.save(lib, "linkdir/planted.wav", wav) != "")
	testing.expect(t, !os.exists(fmt.aprintf("%s/planted.wav", outside)))

	// 5. Symlinked WAV file and dangling symlink WAV file inside real root.
	testing.expect(
		t,
		posix.symlink(
			strings.clone_to_cstring(fmt.aprintf("%s/secret.wav", outside)),
			strings.clone_to_cstring(fmt.aprintf("%s/link.wav", lib)),
		) ==
		.OK,
	)
	testing.expect(
		t,
		posix.symlink(
			strings.clone_to_cstring(fmt.aprintf("%s/dangling-target.wav", outside)),
			strings.clone_to_cstring(fmt.aprintf("%s/dangling.wav", drums)),
		) ==
		.OK,
	)
	_, link_rerr := library.read(lib, "link.wav")
	testing.expect(t, link_rerr != "")
	testing.expect(t, library.save(lib, "link.wav", wav) != "")
	_, dang_rerr := library.read(lib, "drums/dangling.wav")
	testing.expect(t, dang_rerr != "")
	testing.expect(t, library.save(lib, "drums/dangling.wav", wav) != "")
	testing.expect(t, !os.exists(fmt.aprintf("%s/dangling-target.wav", outside)))

	// 6. Non-regular file (FIFO named pipe with .wav extension).
	fifo_path := fmt.aprintf("%s/pipe.wav", lib)
	testing.expect(t, posix.mkfifo(strings.clone_to_cstring(fifo_path), {.IRUSR, .IWUSR}) == .OK)

	// Scan ignores symlinks and FIFO while preserving valid WAVs.
	cat, serr := library.scan(lib)
	testing.expect_value(t, serr, "")
	testing.expect(t, !cat.truncated)
	// Skipped: linkdir, link.wav, drums/dangling.wav, pipe.wav = 4.
	testing.expect_value(t, cat.skipped, 4)
	if !testing.expect_value(t, len(cat.entries), 1) {return}
	testing.expect_value(t, cat.entries[0].path, "drums/hat.WAV")

	// Reading or saving onto the FIFO fails cleanly without blocking.
	_, fifo_rerr := library.read(lib, "pipe.wav")
	testing.expect(t, fifo_rerr != "")
	testing.expect(t, library.save(lib, "pipe.wav", wav) != "")
}
