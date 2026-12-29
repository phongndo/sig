#+build windows

package library_tests

import "../../src/audio"
import "../../src/library"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import win32 "core:sys/windows"
import "core:testing"

@(private)
join_os_path :: proc(dir, leaf: string) -> string {
	return fmt.aprintf(`%s\%s`, dir, leaf)
}

@(private)
make_sparse_file :: proc(t: ^testing.T, path: string, size: i64) {
	wpath := win32.utf8_to_wstring(path, context.allocator)
	h := win32.CreateFileW(
		wpath,
		win32.GENERIC_WRITE,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		nil,
		win32.CREATE_ALWAYS,
		win32.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	testing.expect(t, h != win32.INVALID_HANDLE_VALUE, path)
	if h == win32.INVALID_HANDLE_VALUE {return}
	defer win32.CloseHandle(h)

	pos := win32.LARGE_INTEGER(size)
	testing.expect(t, win32.SetFilePointerEx(h, pos, nil, win32.FILE_BEGIN) != false, path)
	testing.expect(t, win32.SetEndOfFile(h) != false, path)
}

@(private)
touch_empty_file :: proc(t: ^testing.T, path: string) {
	wpath := win32.utf8_to_wstring(path, context.allocator)
	h := win32.CreateFileW(
		wpath,
		win32.GENERIC_WRITE,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		nil,
		win32.CREATE_NEW,
		win32.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	testing.expect(t, h != win32.INVALID_HANDLE_VALUE, path)
	if h != win32.INVALID_HANDLE_VALUE {win32.CloseHandle(h)}
}

@(test)
root_env_override_and_profile_fallback_windows :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	prev_override, had_override := os.lookup_env("SIG_SAMPLE_LIBRARY", context.allocator)
	prev_profile, had_profile := os.lookup_env("USERPROFILE", context.allocator)
	prev_home, had_home := os.lookup_env("HOME", context.allocator)
	defer {
		if had_override {_ = os.set_env("SIG_SAMPLE_LIBRARY", prev_override)} else {_ = os.unset_env("SIG_SAMPLE_LIBRARY")}
		if had_profile {_ = os.set_env("USERPROFILE", prev_profile)} else {_ = os.unset_env("USERPROFILE")}
		if had_home {_ = os.set_env("HOME", prev_home)} else {_ = os.unset_env("HOME")}
	}

	tmp := make_temp_dir(t, "sig-lib-root-*")
	defer os.remove_all(tmp)

	absent := join_os_path(join_os_path(tmp, "NeverCreated"), "Samples")
	testing.expect(t, os.set_env("SIG_SAMPLE_LIBRARY", fmt.aprintf(`%s\\\`, absent)) == nil)
	testing.expect_value(t, library.root(), absent)
	testing.expect(t, !os.exists(absent))

	// Empty or unset SIG_SAMPLE_LIBRARY falls back to $USERPROFILE\Music\Sig\Samples.
	fake_profile := join_os_path(tmp, "Profile")
	fake_home := join_os_path(tmp, "Home")
	testing.expect(t, os.set_env("USERPROFILE", fmt.aprintf(`%s\`, fake_profile)) == nil)
	testing.expect(t, os.set_env("HOME", fake_home) == nil)
	testing.expect(t, os.set_env("SIG_SAMPLE_LIBRARY", "") == nil)
	testing.expect_value(t, library.root(), fmt.aprintf(`%s\Music\Sig\Samples`, fake_profile))

	testing.expect(t, os.unset_env("SIG_SAMPLE_LIBRARY"))
	testing.expect_value(t, library.root(), fmt.aprintf(`%s\Music\Sig\Samples`, fake_profile))

	// Fallback to $HOME when $USERPROFILE is unset.
	testing.expect(t, os.unset_env("USERPROFILE"))
	testing.expect_value(t, library.root(), fmt.aprintf(`%s\Music\Sig\Samples`, fake_home))

	// Drive root avoids double separator.
	testing.expect(t, os.set_env("USERPROFILE", `C:\`) == nil)
	testing.expect_value(t, library.root(), `C:\Music\Sig\Samples`)
}

@(test)
windows_hidden_ads_and_reparse_safety :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp := make_temp_dir(t, "sig-lib-win-*")
	defer os.remove_all(tmp)

	lib := join_os_path(tmp, "lib")
	outside := join_os_path(tmp, "outside")
	testing.expect(t, os.mkdir(lib) == nil)
	testing.expect(t, os.mkdir(outside) == nil)

	wav := audio.fixture()
	testing.expect(t, os.write_entire_file(join_os_path(lib, "visible.wav"), wav) == nil)
	testing.expect(t, os.write_entire_file(join_os_path(outside, "secret.wav"), wav) == nil)

	// Windows FILE_ATTRIBUTE_HIDDEN file must be ignored by scan.
	hidden_file := join_os_path(lib, "attr_hidden.wav")
	testing.expect(t, os.write_entire_file(hidden_file, wav) == nil)
	whidden := win32.utf8_to_wstring(hidden_file, context.allocator)
	testing.expect(t, win32.SetFileAttributesW(whidden, win32.FILE_ATTRIBUTE_HIDDEN) != false)

	// Explicit paths obey the same hidden-attribute rule as the listing.
	_, hidden_err := library.read(lib, "attr_hidden.wav")
	testing.expect(t, hidden_err != "")
	hidden_dir := join_os_path(lib, "private")
	testing.expect(t, os.mkdir(hidden_dir) == nil)
	testing.expect(t, os.write_entire_file(join_os_path(hidden_dir, "one.wav"), wav) == nil)
	testing.expect(
		t,
		bool(
			win32.SetFileAttributesW(
				win32.utf8_to_wstring(hidden_dir, context.allocator),
				win32.FILE_ATTRIBUTE_HIDDEN,
			),
		),
	)
	_, nested_err := library.read(lib, "private/one.wav")
	testing.expect(t, nested_err != "")
	testing.expect(t, library.save(lib, "private/two.wav", wav) != "")
	testing.expect(t, library.save(lib, "NUL.wav", wav) != "")

	// Reject colon / NTFS alternate data streams / drive-relative sample paths.
	for bad in ([3]string{"C:kick.wav", "visible.wav:ads", "drums/hat.wav:stream"}) {
		_, re := library.read(lib, bad)
		testing.expect(t, re != "", bad)
		testing.expect(t, library.save(lib, bad, wav) != "", bad)
	}

	// Best-effort symlink checks (requires Developer Mode or SeCreateSymbolicLinkPrivilege).
	SYMBOLIC_LINK_FLAG_DIRECTORY :: win32.DWORD(0x1)
	SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE :: win32.DWORD(0x2)
	skipped_extra := 0

	sym_file := join_os_path(lib, "link.wav")
	if win32.CreateSymbolicLinkW(
		win32.utf8_to_wstring(sym_file, context.allocator),
		win32.utf8_to_wstring(join_os_path(outside, "secret.wav"), context.allocator),
		SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE,
	) {
		skipped_extra += 1
		_, re := library.read(lib, "link.wav")
		testing.expect(t, re != "")
		testing.expect(t, library.save(lib, "link.wav", wav) != "")
	}

	sym_dir := join_os_path(lib, "linkdir")
	if win32.CreateSymbolicLinkW(
		win32.utf8_to_wstring(sym_dir, context.allocator),
		win32.utf8_to_wstring(outside, context.allocator),
		SYMBOLIC_LINK_FLAG_DIRECTORY | SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE,
	) {
		skipped_extra += 1
		_, re := library.read(lib, "linkdir/secret.wav")
		testing.expect(t, re != "")
		testing.expect(t, library.save(lib, "linkdir/planted.wav", wav) != "")
		testing.expect(t, !os.exists(join_os_path(outside, "planted.wav")))
	}

	sym_root := join_os_path(tmp, "sym-root")
	if win32.CreateSymbolicLinkW(
		win32.utf8_to_wstring(sym_root, context.allocator),
		win32.utf8_to_wstring(outside, context.allocator),
		SYMBOLIC_LINK_FLAG_DIRECTORY | SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE,
	) {
		_, se := library.scan(sym_root)
		testing.expect(t, se != "")
		_, re := library.read(sym_root, "secret.wav")
		testing.expect(t, re != "")
		testing.expect(t, library.save(sym_root, "planted.wav", wav) != "")
		testing.expect(
			t,
			library.save(join_os_path(sym_root, "Samples"), "planted.wav", wav) != "",
		)
		testing.expect(t, !os.exists(join_os_path(outside, "Samples")))
	}

	cat, serr := library.scan(lib)
	testing.expect_value(t, serr, "")
	testing.expect(t, !cat.truncated)
	testing.expect_value(t, cat.skipped, 2 + skipped_extra)
	if !testing.expect_value(t, len(cat.entries), 1) {return}
	testing.expect_value(t, cat.entries[0].path, "visible.wav")
}
