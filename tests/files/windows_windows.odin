#+build windows
package files_tests

import "../../src/files"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import win32 "core:sys/windows"
import "core:testing"

@(private = "file")
FSCTL_SET_REPARSE_POINT :: win32.DWORD(0x000900A4)

@(private = "file")
IO_REPARSE_TAG_MOUNT_POINT :: u32(0xA0000003)

@(private = "file")
SYMBOLIC_LINK_FLAG_DIRECTORY :: win32.DWORD(0x1)

@(private = "file")
SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE :: win32.DWORD(0x2)

@(private = "file")
MOUNT_POINT_HEADER :: struct #packed {
	reparse_tag:            u32,
	reparse_data_length:    u16,
	reserved:               u16,
	substitute_name_offset: u16,
	substitute_name_length: u16,
	print_name_offset:      u16,
	print_name_length:      u16,
}
#assert(size_of(MOUNT_POINT_HEADER) == 16)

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

@(private = "file")
create_junction :: proc(link_path, target_path: string) -> bool {
	wlink := win32.utf8_to_utf16_alloc(link_path, context.allocator)
	if len(wlink) == 0 {
		delete(wlink)
		return false
	}
	defer delete(wlink)

	wtarget := win32.utf8_to_utf16_alloc(target_path, context.allocator)
	if len(wtarget) == 0 {
		delete(wtarget)
		return false
	}
	defer delete(wtarget)

	needed := win32.GetFullPathNameW(win32.LPCWSTR(raw_data(wtarget)), 0, nil, nil)
	if needed == 0 {
		return false
	}
	full := make([]u16, needed, context.allocator)
	defer delete(full)
	written := win32.GetFullPathNameW(
		win32.LPCWSTR(raw_data(wtarget)),
		needed,
		win32.LPCWSTR(raw_data(full)),
		nil,
	)
	if written == 0 || written >= needed {
		return false
	}
	print_slice := full[:written]
	if len(print_slice) >= 4 &&
	   print_slice[0] == '\\' &&
	   print_slice[1] == '\\' &&
	   print_slice[2] == '?' &&
	   print_slice[3] == '\\' {
		print_slice = print_slice[4:]
	}

	prefix := [4]u16{'\\', '?', '?', '\\'}
	sub_len := len(prefix) + len(print_slice)
	sub_bytes := sub_len * size_of(u16)
	print_bytes := len(print_slice) * size_of(u16)
	data_len := 8 + sub_bytes + 2 + print_bytes + 2
	total_len := 8 + data_len
	if data_len > int(max(u16)) {
		return false
	}

	if !win32.CreateDirectoryW(win32.LPCWSTR(raw_data(wlink)), nil) {
		return false
	}
	h := win32.CreateFileW(
		win32.LPCWSTR(raw_data(wlink)),
		win32.GENERIC_WRITE,
		0,
		nil,
		win32.OPEN_EXISTING,
		win32.FILE_FLAG_BACKUP_SEMANTICS | win32.FILE_FLAG_OPEN_REPARSE_POINT,
		nil,
	)
	if h == win32.INVALID_HANDLE_VALUE {
		win32.RemoveDirectoryW(win32.LPCWSTR(raw_data(wlink)))
		return false
	}
	defer win32.CloseHandle(h)

	buf := make([]byte, total_len, context.allocator)
	defer delete(buf)

	hdr := (^MOUNT_POINT_HEADER)(raw_data(buf))
	hdr.reparse_tag = IO_REPARSE_TAG_MOUNT_POINT
	hdr.reparse_data_length = u16(data_len)
	hdr.reserved = 0
	hdr.substitute_name_offset = 0
	hdr.substitute_name_length = u16(sub_bytes)
	hdr.print_name_offset = u16(sub_bytes + 2)
	hdr.print_name_length = u16(print_bytes)

	path_u16 := ([^]u16)(raw_data(buf[size_of(MOUNT_POINT_HEADER):]))
	off := 0
	for ch in prefix {
		path_u16[off] = ch
		off += 1
	}
	for ch in print_slice {
		path_u16[off] = ch
		off += 1
	}
	path_u16[off] = 0
	off += 1
	for ch in print_slice {
		path_u16[off] = ch
		off += 1
	}
	path_u16[off] = 0

	returned: win32.DWORD
	ok := bool(
		win32.DeviceIoControl(
			h,
			FSCTL_SET_REPARSE_POINT,
			raw_data(buf),
			win32.DWORD(total_len),
			nil,
			0,
			&returned,
			nil,
		),
	)
	if !ok {
		win32.RemoveDirectoryW(win32.LPCWSTR(raw_data(wlink)))
		return false
	}
	return true
}

@(private = "file")
remove_junction :: proc(link_path: string) {
	wlink := win32.utf8_to_utf16_alloc(link_path, context.allocator)
	if len(wlink) == 0 {
		delete(wlink)
		return
	}
	defer delete(wlink)
	win32.RemoveDirectoryW(win32.LPCWSTR(raw_data(wlink)))
}

@(private = "file")
try_symlink :: proc(link_path, target_path: string, is_dir: bool) -> bool {
	wlink := win32.utf8_to_utf16_alloc(link_path, context.allocator)
	if len(wlink) == 0 {
		delete(wlink)
		return false
	}
	defer delete(wlink)

	wtarget := win32.utf8_to_utf16_alloc(target_path, context.allocator)
	if len(wtarget) == 0 {
		delete(wtarget)
		return false
	}
	defer delete(wtarget)

	flags := SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE
	if is_dir {
		flags |= SYMBOLIC_LINK_FLAG_DIRECTORY
	}
	return bool(
		win32.CreateSymbolicLinkW(
			win32.LPCWSTR(raw_data(wlink)),
			win32.LPCWSTR(raw_data(wtarget)),
			flags,
		),
	)
}

@(test)
windows_clean_dir_paths :: proc(t: ^testing.T) {
	// POSIX-compatible cases.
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

	// Windows drive, extended-length and UNC cases.
	testing.expect_value(t, files.clean_dir("C:\\"), "C:\\")
	testing.expect_value(t, files.clean_dir("C:\\\\"), "C:\\")
	testing.expect_value(t, files.clean_dir("C:\\."), "C:\\")
	testing.expect_value(t, files.clean_dir("C:/./."), "C:/")
	testing.expect_value(t, files.clean_dir("C:\\a\\b\\"), "C:\\a\\b")
	testing.expect_value(t, files.clean_dir("C:\\a\\b\\."), "C:\\a\\b")
	testing.expect_value(t, files.clean_dir("C:\\a\\b\\.\\.\\"), "C:\\a\\b")
	testing.expect_value(t, files.clean_dir("\\\\?\\C:\\."), "\\\\?\\C:\\")
	testing.expect_value(t, files.clean_dir("\\\\?\\C:\\a\\b\\."), "\\\\?\\C:\\a\\b")
	testing.expect_value(t, files.clean_dir("\\\\server\\share\\"), "\\\\server\\share")
	testing.expect_value(t, files.clean_dir("\\\\server\\share\\."), "\\\\server\\share")
	testing.expect_value(t, files.clean_dir("\\\\server\\share\\dir\\."), "\\\\server\\share\\dir")
	testing.expect_value(t, files.clean_dir(".\\."), ".")
	testing.expect_value(t, files.clean_dir("..\\."), "..")
}

@(test)
windows_acquire_lock_contention_and_identity :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-win-lock-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	// Safe no-ops on invalid and zero descriptors.
	files.close(files.INVALID)
	files.close(files.Directory(0))
	files.close(files.Directory(-2))

	bundle := fmt.aprintf("%s\\song.sigproj", tmp)
	testing.expect(t, os.mkdir(bundle) == nil)
	testing.expect(t, files.real_dir(bundle))
	testing.expect(t, files.real_dir(fmt.aprintf("%s\\.\\", bundle)))
	testing.expect(t, files.real_dir(fmt.aprintf("%s/./", bundle)))

	// open_dir does not lock; acquire succeeds concurrently.
	ro_fd, ro_err := files.open_dir(fmt.aprintf("%s\\.", bundle))
	testing.expect_value(t, ro_err, "")
	testing.expect(t, ro_fd >= 0 && ro_fd != files.INVALID)
	defer files.close(ro_fd)
	testing.expect(t, files.matches(ro_fd, bundle))
	testing.expect(t, files.matches(ro_fd, fmt.aprintf("%s/./", bundle)))

	fd, why := files.acquire(fmt.aprintf("%s\\\\\\", bundle))
	testing.expect_value(t, why, "")
	testing.expect(t, fd >= 0 && fd != files.INVALID)
	if fd < 0 {
		return
	}

	// Competing acquire returns INVALID with "busy".
	fd2, why2 := files.acquire(bundle)
	testing.expect_value(t, fd2, files.INVALID)
	testing.expect_value(t, why2, "busy")

	fd3, why3 := files.acquire(fmt.aprintf("%s/.", bundle))
	testing.expect_value(t, fd3, files.INVALID)
	testing.expect_value(t, why3, "busy")

	// Readers still open and match while writer holds exclusive lock.
	ro2, ro2_err := files.open_dir(bundle)
	testing.expect_value(t, ro2_err, "")
	testing.expect(t, ro2 >= 0)
	testing.expect(t, files.matches(ro2, bundle))
	files.close(ro2)

	files.close(fd)

	// Re-acquire succeeds after close.
	fd4, why4 := files.acquire(bundle)
	testing.expect_value(t, why4, "")
	testing.expect(t, fd4 >= 0)
	files.close(fd4)

	// Open failures must not report "busy".
	file_path := fmt.aprintf("%s\\regular.txt", tmp)
	testing.expect(t, os.write_entire_file(file_path, "x") == nil)
	for bad in ([]string{"", "a\x00b", fmt.aprintf("%s\\missing.sigproj", tmp), file_path}) {
		bad_fd, bad_err := files.acquire(bad)
		testing.expect_value(t, bad_fd, files.INVALID)
		testing.expect(t, bad_err != "" && bad_err != "busy")
		testing.expect(t, !files.real_dir(bad))
	}
}

@(test)
windows_unicode_streaming_publish_replace_and_no_overwrite :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-win-pub-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	// Zero-initialized Writer discard is a safe no-op.
	zero_w: files.Writer
	files.discard(&zero_w)

	uni_dir := fmt.aprintf("%s\\café_日本語", tmp)
	testing.expect(t, os.mkdir(uni_dir) == nil)

	fd, why := files.acquire(uni_dir)
	testing.expect_value(t, why, "")
	if fd < 0 {
		return
	}
	defer files.close(fd)

	// Streaming write into borrowed Directory with Unicode leaf name.
	leaf := "kick_🎵.wav"
	{
		w, b_err := files.begin(leaf, fd)
		testing.expect_value(t, b_err, "")
		defer files.discard(&w)
		testing.expect(t, files.write(&w, transmute([]byte)string("RIFF")))
		testing.expect(t, files.write(&w, transmute([]byte)string("WAVE")))
		testing.expect_value(t, files.commit(&w, false), "")
		// Double commit and post-commit write fail safely.
		testing.expect(t, files.commit(&w, false) != "")
		testing.expect(t, !files.write(&w, transmute([]byte)string("more")))
	}
	// Borrowed fd remains valid after Writer commit + discard.
	streamed, s_err := files.read_leaf(fd, leaf, 1024)
	testing.expect_value(t, s_err, "")
	testing.expect_value(t, string(streamed), "RIFFWAVE")

	// Aborted streaming write cleans up temp file and creates no target.
	{
		w, b_err := files.begin(fmt.aprintf("%s/aborted.wav", uni_dir))
		testing.expect_value(t, b_err, "")
		defer files.discard(&w)
		testing.expect(t, files.write(&w, transmute([]byte)string("partial")))
	}
	testing.expect(t, !os.exists(fmt.aprintf("%s\\aborted.wav", uni_dir)))

	// Explicit-path publish + non-overwriting publish + atomic replace.
	target := fmt.aprintf("%s/snare.wav", uni_dir)
	testing.expect_value(t, files.publish(target, transmute([]byte)string("first"), false), "")
	testing.expect(t, files.publish(target, transmute([]byte)string("second"), false) != "")
	got, r_err := files.read(target, 1024)
	testing.expect_value(t, r_err, "")
	testing.expect_value(t, string(got), "first")

	testing.expect_value(
		t,
		files.publish_leaf(fd, "snare.wav", transmute([]byte)string("replaced"), true),
		"",
	)
	got2, r_err2 := files.read_leaf(fd, "snare.wav", 1024)
	testing.expect_value(t, r_err2, "")
	testing.expect_value(t, string(got2), "replaced")

	// Both rename classes must leave the original writer lock intact.
	other, conflict := files.acquire(uni_dir)
	testing.expect_value(t, conflict, "busy")
	testing.expect_value(t, other, files.INVALID)
	files.close(other)

	// Single-char filename exercises minimum FILE_RENAME_INFORMATION buffer size.
	testing.expect_value(t, files.publish_leaf(fd, "a", transmute([]byte)string("ok"), false), "")
	got_a, a_err := files.read_leaf(fd, "a", 16)
	testing.expect_value(t, a_err, "")
	testing.expect_value(t, string(got_a), "ok")
	files.remove_leaf(fd, "a")

	// Replace refuses overwriting a directory; remove_leaf ignores directories.
	sub := fmt.aprintf("%s\\subdir", uni_dir)
	testing.expect(t, os.mkdir(sub) == nil)
	testing.expect(
		t,
		files.publish_leaf(fd, "subdir", transmute([]byte)string("nope"), true) != "",
	)
	files.remove_leaf(fd, "subdir")
	testing.expect(t, os.exists(sub))

	files.remove_leaf(fd, "snare.wav")
	testing.expect(t, !os.exists(target))
	testing.expect(t, !has_sig_temp_files(uni_dir))
}

@(test)
windows_stem_child_ops :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-win-stems-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	// Stem child directory creation, collision detection, sync_dir and empty-only removal.
	parent_fd, p_err := files.acquire(tmp)
	testing.expect_value(t, p_err, "")
	if parent_fd < 0 {
		return
	}
	defer files.close(parent_fd)

	testing.expect_value(t, files.create_child(parent_fd, "stems_out"), "")
	testing.expect_value(
		t,
		files.create_child(parent_fd, "stems_out"),
		"output directory already exists",
	)

	// Colliding with a regular file also reports "output directory already exists".
	testing.expect_value(
		t,
		files.publish_leaf(parent_fd, "taken", transmute([]byte)string("file"), false),
		"",
	)
	testing.expect_value(
		t,
		files.create_child(parent_fd, "taken"),
		"output directory already exists",
	)

	stem_fd := files.directory_child(parent_fd, "stems_out")
	testing.expect(t, stem_fd >= 0)
	if stem_fd < 0 {
		return
	}
	testing.expect_value(
		t,
		files.publish_leaf(stem_fd, "track1.wav", transmute([]byte)string("pcm"), false),
		"",
	)
	files.sync_dir(stem_fd)
	files.sync_dir(parent_fd)

	// Non-empty directory must not be removed.
	files.remove_empty_child(parent_fd, "stems_out")
	testing.expect(t, os.exists(fmt.aprintf("%s\\stems_out\\track1.wav", tmp)))

	// After removing published leaves and closing stem_fd, remove_empty_child succeeds.
	files.remove_leaf(stem_fd, "track1.wav")
	files.close(stem_fd)
	files.remove_empty_child(parent_fd, "stems_out")
	testing.expect(t, !os.exists(fmt.aprintf("%s\\stems_out", tmp)))

}

// Hold a writer on the project alone. A separate writer lock on its parent
// would prevent MoveFileExW from creating the target name on NTFS.
@(test)
windows_descriptor_relative_rename :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	tmp, err := os.mkdir_temp("", "sig-win-swap-*", context.allocator)
	testing.expect(t, err == nil)
	if err != nil {return}
	defer os.remove_all(tmp)

	live := fmt.aprintf("%s\\live.sigproj", tmp)
	moved := fmt.aprintf("%s\\moved.sigproj", tmp)
	replacement := fmt.aprintf("%s\\replacement.sigproj", tmp)
	testing.expect(t, os.mkdir(live) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s\\project.json", live), "v1") == nil)
	testing.expect(t, os.mkdir(replacement) == nil)
	testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s\\project.json", replacement), "other-project") == nil,
	)

	live_fd, l_why := files.acquire(live)
	testing.expect_value(t, l_why, "")
	if live_fd < 0 {
		return
	}
	defer files.close(live_fd)
	testing.expect(t, files.matches(live_fd, live))

	move_err := os.rename(live, moved)
	testing.expect_value(t, move_err, os.ERROR_NONE)
	if move_err != nil {return}
	swap_err := os.rename(replacement, live)
	testing.expect_value(t, swap_err, os.ERROR_NONE)
	if swap_err != nil {return}

	testing.expect(t, !files.matches(live_fd, live))
	testing.expect(t, files.matches(live_fd, moved))

	before, r_err := files.read_leaf(live_fd, "project.json", 1024)
	testing.expect_value(t, r_err, "")
	testing.expect_value(t, string(before), "v1")

	testing.expect_value(
		t,
		files.publish_leaf(live_fd, "project.json", transmute([]byte)string("v2"), true),
		"",
	)
	moved_data, m_err := files.read(fmt.aprintf("%s\\project.json", moved), 1024)
	testing.expect(t, m_err == "" && string(moved_data) == "v2")
	live_data, o_err := files.read(fmt.aprintf("%s\\project.json", live), 1024)
	testing.expect(t, o_err == "" && string(live_data) == "other-project")
	testing.expect(t, !has_sig_temp_files(moved))
}

@(test)
windows_reparse_point_junction_and_symlink_rejection :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-win-reparse-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	target := fmt.aprintf("%s\\real.sigproj", tmp)
	junc := fmt.aprintf("%s\\junc.sigproj", tmp)
	outside_dir := fmt.aprintf("%s\\outside_dir", tmp)
	outside_file := fmt.aprintf("%s\\outside.wav", tmp)

	testing.expect(t, os.mkdir(target) == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s\\renders", target)) == nil)
	testing.expect(t, os.mkdir(outside_dir) == nil)
	testing.expect(t, os.write_entire_file(outside_file, "secret") == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s\\in.wav", outside_dir), "out") == nil)

	// Unprivileged NTFS directory junctions always work on NTFS volumes.
	junc_ok := create_junction(junc, target)
	testing.expect(t, junc_ok)
	if !junc_ok {
		return
	}
	defer remove_junction(junc)

	child_junc := fmt.aprintf("%s\\assets", target)
	child_junc_ok := create_junction(child_junc, outside_dir)
	testing.expect(t, child_junc_ok)
	if !child_junc_ok {
		return
	}
	defer remove_junction(child_junc)

	fd, why := files.acquire(target)
	testing.expect_value(t, why, "")
	if fd < 0 {
		return
	}
	defer files.close(fd)

	for path in ([]string{junc, fmt.aprintf("%s\\", junc), fmt.aprintf("%s/", junc), fmt.aprintf("%s\\.", junc), fmt.aprintf("%s/./.", junc)}) {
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
			files.publish(fmt.aprintf("%s\\new.wav", path), transmute([]byte)string("x"), false) !=
			"",
		)
	}

	renders_fd := files.subdir(fmt.aprintf("%s\\.", target), "renders")
	testing.expect(t, renders_fd >= 0)
	files.close(renders_fd)

	testing.expect_value(t, files.directory_child(fd, "assets"), files.INVALID)
	testing.expect_value(t, files.subdir(target, "assets"), files.INVALID)
	// remove_empty_child must never delete a reparse point / junction.
	files.remove_empty_child(fd, "assets")
	testing.expect(t, os.exists(child_junc))

	// Symlink assertions run whenever Developer Mode or elevation permits creating symlinks.
	sym_file := fmt.aprintf("%s\\clip.wav", target)
	if try_symlink(sym_file, outside_file, false) {
		_, sym_leaf_err := files.read_leaf(fd, "clip.wav", 1024)
		testing.expect(t, sym_leaf_err != "")
		_, sym_direct_err := files.read(sym_file, 1024)
		testing.expect(t, sym_direct_err != "")
	}

	dangling_target := fmt.aprintf("%s\\never-created.wav", tmp)
	dangling_link := fmt.aprintf("%s\\dangling.wav", target)
	if try_symlink(dangling_link, dangling_target, false) {
		testing.expect(
			t,
			files.publish_leaf(fd, "dangling.wav", transmute([]byte)string("nope"), false) != "",
		)
		testing.expect(t, !os.exists(dangling_target))
	}
}

@(test)
windows_bad_names_ads_and_invalid_descriptors :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-win-bad-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	inner := fmt.aprintf("%s\\inner", tmp)
	testing.expect(t, os.mkdir(inner) == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s\\sub", inner)) == nil)
	sentinel := fmt.aprintf("%s\\sentinel.txt", tmp)
	sub_file := fmt.aprintf("%s\\sub\\file.txt", inner)
	testing.expect(t, os.write_entire_file(sentinel, "keep") == nil)
	testing.expect(t, os.write_entire_file(sub_file, "keep-sub") == nil)

	fd, why := files.acquire(inner)
	testing.expect_value(t, why, "")
	if fd < 0 {
		return
	}
	defer files.close(fd)

	bad_names := []string {
		"",
		".",
		"..",
		"../sentinel.txt",
		"..\\sentinel.txt",
		"sub/file.txt",
		"sub\\file.txt",
		"sub/",
		"sub\\",
		"C:\\Windows",
		"file.txt:ads",
		"bad?.wav",
		"trailing.",
		"trailing ",
		"bad\tname",
		"NUL",
		"con.WAV",
		"CoM9 .WAV",
		"LPT¹.wav",
		"bad\x00name",
	}
	for bad in bad_names {
		testing.expect_value(t, files.directory_child(fd, bad), files.INVALID)
		testing.expect(t, files.create_child(fd, bad) != "")
		files.remove_empty_child(fd, bad)
		_, r_err := files.read_leaf(fd, bad, 1024)
		testing.expect(t, r_err != "")
		_, b_err := files.begin(bad, fd)
		testing.expect(t, b_err != "")
		testing.expect(t, files.publish_leaf(fd, bad, transmute([]byte)string("x"), false) != "")
		testing.expect(t, files.publish_leaf(fd, bad, transmute([]byte)string("x"), true) != "")
		files.remove_leaf(fd, bad)
	}

	for bad_path in ([]string{"", "/", "\\", "C:\\", fmt.aprintf("%s\\", inner), fmt.aprintf("%s/.", inner), fmt.aprintf("%s\\..", inner), fmt.aprintf("%s\\a\x00b", inner)}) {
		_, b_err := files.begin(bad_path)
		testing.expect(t, b_err != "")
	}

	kept, k_err := files.read(sentinel, 1024)
	testing.expect(t, k_err == "" && string(kept) == "keep")
	kept_sub, ks_err := files.read(sub_file, 1024)
	testing.expect(t, ks_err == "" && string(kept_sub) == "keep-sub")

	for bad_fd in ([]files.Directory{files.INVALID, files.Directory(0), files.Directory(-2)}) {
		testing.expect_value(t, files.directory_child(bad_fd, "sub"), files.INVALID)
		testing.expect(t, files.create_child(bad_fd, "newdir") != "")
		files.remove_empty_child(bad_fd, "sub")
		files.sync_dir(bad_fd)
		testing.expect(t, !files.matches(bad_fd, inner))
		_, r_err := files.read_leaf(bad_fd, "file.txt", 1024)
		testing.expect(t, r_err != "")
		testing.expect(
			t,
			files.publish_leaf(bad_fd, "file.txt", transmute([]byte)string("x"), false) != "",
		)
		files.remove_leaf(bad_fd, "file.txt")
	}

	_, zero_err := files.begin("file.txt", files.Directory(0))
	testing.expect(t, zero_err != "")
	_, neg_err := files.begin("file.txt", files.Directory(-2))
	testing.expect(t, neg_err != "")
}
