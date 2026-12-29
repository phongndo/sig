package core_tests

import "../../src/files"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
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
clean_dir_trims_slashes_and_dot :: proc(t: ^testing.T) {
	testing.expect_value(t, files.clean_dir(""), "")
	testing.expect_value(t, files.clean_dir("/"), "/")
	testing.expect_value(t, files.clean_dir("///"), "/")
	testing.expect_value(t, files.clean_dir("/."), "/")
	testing.expect_value(t, files.clean_dir("/.//."), "/")
	testing.expect_value(t, files.clean_dir("/a/b/"), "/a/b")
	testing.expect_value(t, files.clean_dir("/a/b///"), "/a/b")
	testing.expect_value(t, files.clean_dir("/a/b/."), "/a/b")
	testing.expect_value(t, files.clean_dir("/a/b/././"), "/a/b")
	testing.expect_value(t, files.clean_dir("demo.sigproj/"), "demo.sigproj")
	testing.expect_value(t, files.clean_dir("demo.sigproj/."), "demo.sigproj")
	testing.expect_value(t, files.clean_dir("."), ".")
	testing.expect_value(t, files.clean_dir("./"), ".")
	testing.expect_value(t, files.clean_dir("./."), ".")
	testing.expect_value(t, files.clean_dir("../."), "..")
	testing.expect_value(t, files.clean_dir("foo."), "foo.")
	testing.expect_value(t, files.clean_dir("foo.."), "foo..")
}

@(test)
acquire_contention_open_errors_and_identity :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-files-lock-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	// Safe no-op on invalid descriptors.
	files.close(files.INVALID)
	files.close(posix.AT_FDCWD)

	bundle := fmt.aprintf("%s/song.sigproj", tmp)
	testing.expect(t, os.mkdir(bundle) == nil)
	testing.expect(t, files.real_dir(bundle))
	testing.expect(t, files.real_dir(fmt.aprintf("%s/./", bundle)))

	// open_dir opens without locking; acquire can still lock concurrently.
	ro_fd, ro_err := files.open_dir(fmt.aprintf("%s/.", bundle))
	testing.expect_value(t, ro_err, "")
	testing.expect(t, ro_fd >= 0)
	defer files.close(ro_fd)
	testing.expect(t, files.matches(ro_fd, bundle))
	testing.expect(t, files.matches(ro_fd, fmt.aprintf("%s/./", bundle)))

	fd, why := files.acquire(fmt.aprintf("%s///", bundle))
	testing.expect_value(t, why, "")
	testing.expect(t, fd >= 0)
	if fd < 0 {return}

	// Competing acquire returns INVALID with "busy" strictly on contention.
	fd2, why2 := files.acquire(bundle)
	testing.expect_value(t, fd2, files.INVALID)
	testing.expect_value(t, why2, "busy")

	fd3, why3 := files.acquire(fmt.aprintf("%s/.", bundle))
	testing.expect_value(t, fd3, files.INVALID)
	testing.expect_value(t, why3, "busy")

	files.close(fd)

	// Re-acquire succeeds after close.
	fd4, why4 := files.acquire(bundle)
	testing.expect_value(t, why4, "")
	testing.expect(t, fd4 >= 0)
	files.close(fd4)

	// Open failures must not report "busy".
	file_path := fmt.aprintf("%s/regular.txt", tmp)
	testing.expect(t, os.write_entire_file(file_path, "x") == nil)
	for bad in ([]string{"", "a\x00b", fmt.aprintf("%s/missing.sigproj", tmp), file_path}) {
		bad_fd, bad_err := files.acquire(bad)
		testing.expect_value(t, bad_fd, files.INVALID)
		testing.expect(t, bad_err != "" && bad_err != "busy")
		testing.expect(t, !files.real_dir(bad))
	}

	// Unreadable directory fails as an open error, not "busy" (when non-root).
	if posix.geteuid() != 0 {
		denied := fmt.aprintf("%s/denied.sigproj", tmp)
		testing.expect(t, os.mkdir(denied) == nil)
		testing.expect(t, os.chmod(denied, {}) == nil)
		defer os.chmod(denied, os.Permissions_Default_Directory)
		denied_fd, denied_err := files.acquire(denied)
		testing.expect_value(t, denied_fd, files.INVALID)
		testing.expect(t, denied_err != "" && denied_err != "busy")
	}
}

@(test)
locked_root_rename_swap_no_clobber :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-files-swap-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	live := fmt.aprintf("%s/live.sigproj", tmp)
	moved := fmt.aprintf("%s/moved.sigproj", tmp)
	replacement := fmt.aprintf("%s/replacement.sigproj", tmp)

	testing.expect(t, os.mkdir(live) == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", live)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/project.json", live), "v1") == nil)

	testing.expect(t, os.mkdir(replacement) == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", replacement)) == nil)
	testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/project.json", replacement), "other-project") == nil,
	)
	testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/assets/keep.wav", replacement), "keep") == nil,
	)

	fd, why := files.acquire(live)
	testing.expect_value(t, why, "")
	if fd < 0 {return}
	defer files.close(fd)

	assets_fd := files.directory_child(fd, "assets")
	testing.expect(t, assets_fd >= 0)
	if assets_fd < 0 {return}
	defer files.close(assets_fd)
	testing.expect(t, files.matches(fd, live))

	// Switch the directory at `live` after acquiring the lock.
	testing.expect(t, os.rename(live, moved) == nil)
	testing.expect(t, os.rename(replacement, live) == nil)

	testing.expect(t, !files.matches(fd, live))
	testing.expect(t, files.matches(fd, moved))

	// Descriptor-relative reads and writes follow the locked inode (`moved`),
	// never clobbering the new bundle now sitting at `live`.
	before, read_err := files.read_leaf(fd, "project.json", 1024)
	testing.expect_value(t, read_err, "")
	testing.expect_value(t, string(before), "v1")

	testing.expect_value(
		t,
		files.publish_leaf(fd, "project.json", transmute([]byte)string("v2"), true),
		"",
	)
	testing.expect_value(
		t,
		files.publish_leaf(assets_fd, "kick.wav", transmute([]byte)string("wav-a"), false),
		"",
	)

	moved_manifest, m_err := files.read(fmt.aprintf("%s/project.json", moved), 1024)
	testing.expect(t, m_err == "" && string(moved_manifest) == "v2")

	moved_wav, mw_err := files.read_child(fmt.aprintf("%s/assets", moved), "kick.wav", 1024)
	testing.expect(t, mw_err == "" && string(moved_wav) == "wav-a")

	live_manifest, l_err := files.read(fmt.aprintf("%s/project.json", live), 1024)
	testing.expect(t, l_err == "" && string(live_manifest) == "other-project")
	testing.expect(t, !os.exists(fmt.aprintf("%s/assets/kick.wav", live)))

	files.remove_leaf(assets_fd, "kick.wav")
	testing.expect(t, !os.exists(fmt.aprintf("%s/assets/kick.wav", moved)))
	testing.expect(t, os.exists(fmt.aprintf("%s/assets/keep.wav", live)))

	testing.expect(t, !has_sig_temp_files(moved))
	testing.expect(t, !has_sig_temp_files(fmt.aprintf("%s/assets", moved)))
	testing.expect(t, !has_sig_temp_files(live))
}

@(test)
trailing_slash_dot_and_child_symlinks_rejected :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-files-sym-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	target := fmt.aprintf("%s/real.sigproj", tmp)
	link := fmt.aprintf("%s/link.sigproj", tmp)
	outside_dir := fmt.aprintf("%s/outside_dir", tmp)
	outside_file := fmt.aprintf("%s/outside.wav", tmp)

	testing.expect(t, os.mkdir(target) == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/renders", target)) == nil)
	testing.expect(t, os.mkdir(outside_dir) == nil)
	testing.expect(t, os.write_entire_file(outside_file, "secret") == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/in.wav", outside_dir), "out") == nil)
	testing.expect(t, os.symlink(target, link) == nil)

	fd, why := files.acquire(target)
	testing.expect_value(t, why, "")
	if fd < 0 {return}
	defer files.close(fd)

	for path in ([]string{link, fmt.aprintf("%s/", link), fmt.aprintf("%s///", link), fmt.aprintf("%s/.", link), fmt.aprintf("%s/./.", link)}) {
		testing.expect(t, !files.real_dir(path))
		testing.expect(t, !files.matches(fd, path))
		bad_fd, bad_err := files.acquire(path)
		testing.expect_value(t, bad_fd, files.INVALID)
		testing.expect(t, bad_err != "" && bad_err != "busy")
		testing.expect_value(t, files.subdir(path, "renders"), files.INVALID)
		_, rc_err := files.read_child(path, "in.wav", 1024)
		testing.expect(t, rc_err != "")
		testing.expect(
			t,
			files.publish(fmt.aprintf("%s/new.wav", path), transmute([]byte)string("x"), false) !=
			"",
		)
	}

	// subdir works on real directory + real child, rejects symlinked child.
	renders_fd := files.subdir(fmt.aprintf("%s/.", target), "renders")
	testing.expect(t, renders_fd >= 0)
	files.close(renders_fd)

	testing.expect(t, os.symlink(outside_dir, fmt.aprintf("%s/assets", target)) == nil)
	testing.expect(t, os.symlink(outside_file, fmt.aprintf("%s/clip.wav", target)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/file", target), "f") == nil)

	testing.expect_value(t, files.directory_child(fd, "assets"), files.INVALID)
	testing.expect_value(t, files.subdir(target, "assets"), files.INVALID)
	testing.expect_value(t, files.directory_child(fd, "file"), files.INVALID)

	_, sym_read_err := files.read_leaf(fd, "clip.wav", 1024)
	testing.expect(t, sym_read_err != "")
	_, sym_direct_err := files.read(fmt.aprintf("%s/clip.wav", target), 1024)
	testing.expect(t, sym_direct_err != "")
}

@(test)
writer_streaming_publish_no_overwrite_and_mode :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-files-pub-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	// Zero-initialized Writer discard is a safe no-op.
	zero_w: files.Writer
	files.discard(&zero_w)

	fd, why := files.acquire(tmp)
	testing.expect_value(t, why, "")
	if fd < 0 {return}
	defer files.close(fd)

	// Streaming write into borrowed dir, commit, and deferred discard (no double close).
	{
		w, b_err := files.begin("stream.wav", fd)
		testing.expect_value(t, b_err, "")
		defer files.discard(&w)
		testing.expect(t, files.write(&w, transmute([]byte)string("RIFF")))
		testing.expect(t, files.write(&w, transmute([]byte)string("WAVE")))
		testing.expect_value(t, files.commit(&w, false), "")
		// Double commit and post-commit write fail safely.
		testing.expect(t, files.commit(&w, false) != "")
		testing.expect(t, !files.write(&w, transmute([]byte)string("more")))
	}
	// Borrowed `fd` must still be valid and usable after Writer commit + discard.
	streamed, s_err := files.read_leaf(fd, "stream.wav", 1024)
	testing.expect_value(t, s_err, "")
	testing.expect_value(t, string(streamed), "RIFFWAVE")

	// Verify tightened owner-only 0o600 permissions on published temp file.
	cstream := strings.clone_to_cstring(fmt.aprintf("%s/stream.wav", tmp))
	defer delete(cstream)
	st: posix.stat_t
	testing.expect(t, posix.lstat(cstream, &st) == .OK)
	testing.expect_value(t, st.st_mode & {.IRUSR, .IWUSR}, posix.mode_t{.IRUSR, .IWUSR})
	testing.expect_value(
		t,
		st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH},
		posix.mode_t{},
	)

	// Aborted streaming write removes temp file and leaves no destination.
	{
		w, b_err := files.begin(fmt.aprintf("%s/aborted.wav", tmp))
		testing.expect_value(t, b_err, "")
		defer files.discard(&w)
		testing.expect(t, files.write(&w, transmute([]byte)string("partial")))
	}
	testing.expect(t, !os.exists(fmt.aprintf("%s/aborted.wav", tmp)))

	// Explicit-path publish + hardlink no-overwrite + atomic replace.
	target := fmt.aprintf("%s/kick.wav", tmp)
	testing.expect_value(t, files.publish(target, transmute([]byte)string("first"), false), "")
	testing.expect(t, files.publish(target, transmute([]byte)string("second"), false) != "")
	got, r_err := files.read(target, 1024)
	testing.expect_value(t, r_err, "")
	testing.expect_value(t, string(got), "first")

	testing.expect_value(
		t,
		files.publish_leaf(fd, "kick.wav", transmute([]byte)string("replaced"), true),
		"",
	)
	got2, r_err2 := files.read_leaf(fd, "kick.wav", 1024)
	testing.expect_value(t, r_err2, "")
	testing.expect_value(t, string(got2), "replaced")

	// No-overwrite refuses dangling symlink without creating its target.
	dangling_target := fmt.aprintf("%s/never-created.wav", tmp)
	testing.expect(t, os.symlink(dangling_target, fmt.aprintf("%s/dangling.wav", tmp)) == nil)
	testing.expect(
		t,
		files.publish_leaf(fd, "dangling.wav", transmute([]byte)string("nope"), false) != "",
	)
	testing.expect(t, !os.exists(dangling_target))

	// Replace refuses overwriting a directory, and remove_leaf ignores directories.
	sub := fmt.aprintf("%s/subdir", tmp)
	testing.expect(t, os.mkdir(sub) == nil)
	testing.expect(
		t,
		files.publish_leaf(fd, "subdir", transmute([]byte)string("nope"), true) != "",
	)
	files.remove_leaf(fd, "subdir")
	testing.expect(t, os.exists(sub))

	files.remove_leaf(fd, "kick.wav")
	testing.expect(t, !os.exists(target))
	testing.expect(t, !has_sig_temp_files(tmp))
}

@(test)
directory_bad_names_and_invalid_descriptors :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-files-bad-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	inner := fmt.aprintf("%s/inner", tmp)
	testing.expect(t, os.mkdir(inner) == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/sub", inner)) == nil)
	sentinel := fmt.aprintf("%s/sentinel.txt", tmp)
	sub_file := fmt.aprintf("%s/sub/file.txt", inner)
	testing.expect(t, os.write_entire_file(sentinel, "keep") == nil)
	testing.expect(t, os.write_entire_file(sub_file, "keep-sub") == nil)

	fd, why := files.acquire(inner)
	testing.expect_value(t, why, "")
	if fd < 0 {return}
	defer files.close(fd)

	bad_names := []string {
		"",
		".",
		"..",
		"../sentinel.txt",
		"sub/file.txt",
		"sub/",
		"/etc/passwd",
		"a\\b",
		"bad\x00name",
	}
	for bad in bad_names {
		testing.expect_value(t, files.directory_child(fd, bad), files.INVALID)
		_, r_err := files.read_leaf(fd, bad, 1024)
		testing.expect(t, r_err != "")
		_, b_err := files.begin(bad, fd)
		testing.expect(t, b_err != "")
		testing.expect(t, files.publish_leaf(fd, bad, transmute([]byte)string("x"), false) != "")
		testing.expect(t, files.publish_leaf(fd, bad, transmute([]byte)string("x"), true) != "")
		files.remove_leaf(fd, bad)
	}

	// Explicit-path begin rejects trailing slash, ".", ".." and NUL.
	for bad_path in ([]string{"", "/", fmt.aprintf("%s/", inner), fmt.aprintf("%s/.", inner), fmt.aprintf("%s/..", inner), fmt.aprintf("%s/a\x00b", inner)}) {
		_, b_err := files.begin(bad_path)
		testing.expect(t, b_err != "")
	}

	// Sentinel files outside `inner` and inside `sub/` must remain untouched.
	kept, k_err := files.read(sentinel, 1024)
	testing.expect(t, k_err == "" && string(kept) == "keep")
	kept_sub, ks_err := files.read(sub_file, 1024)
	testing.expect(t, ks_err == "" && string(kept_sub) == "keep-sub")

	// Negative / AT_FDCWD descriptors are rejected everywhere.
	for bad_fd in ([]files.Directory{files.INVALID, posix.AT_FDCWD}) {
		testing.expect_value(t, files.directory_child(bad_fd, "sub"), files.INVALID)
		testing.expect(t, !files.matches(bad_fd, inner))
		_, r_err := files.read_leaf(bad_fd, "file.txt", 1024)
		testing.expect(t, r_err != "")
		testing.expect(
			t,
			files.publish_leaf(bad_fd, "file.txt", transmute([]byte)string("x"), false) != "",
		)
		files.remove_leaf(bad_fd, "file.txt")
	}
	// Passing AT_FDCWD (negative != INVALID) to begin must fail, not treat as explicit path.
	_, at_err := files.begin("file.txt", posix.AT_FDCWD)
	testing.expect(t, at_err != "")
}
