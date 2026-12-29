#+build windows
package preferences_test

import pref "../../src/preferences"
import ws "../../src/workspace"
import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:testing"

@(private)
has_temp_files :: proc(dir: string) -> bool {
	pattern := fmt.tprintf(`%s\*`, dir)
	wpattern := win.utf8_to_wstring(pattern, context.temp_allocator)
	fd: win.WIN32_FIND_DATAW
	h := win.FindFirstFileW(wpattern, &fd)
	if h == win.INVALID_HANDLE_VALUE {return false}
	defer win.FindClose(h)
	for {
		if name, err := win.utf16_to_utf8(fd.cFileName[:], context.temp_allocator); err == nil {
			if strings.has_prefix(name, ".sig-write-") {return true}
		}
		if !win.FindNextFileW(h, &fd) {break}
	}
	return false
}

@(test)
root_env_precedence_windows :: proc(t: ^testing.T) {
	dir, ok := make_temp_dir(t, "sig-pref-env-*")
	if !ok {return}
	defer {os.remove_all(dir); delete(dir)}

	use_test_env()
	orig_sig, had_sig := os.lookup_env("SIG_CONFIG_HOME", context.allocator)
	orig_local, had_local := os.lookup_env("LOCALAPPDATA", context.allocator)
	orig_app, had_app := os.lookup_env("APPDATA", context.allocator)
	defer {
		if had_sig {os.set_env("SIG_CONFIG_HOME", orig_sig)} else {os.unset_env("SIG_CONFIG_HOME")}
		if had_local {os.set_env("LOCALAPPDATA", orig_local)} else {os.unset_env("LOCALAPPDATA")}
		if had_app {os.set_env("APPDATA", orig_app)} else {os.unset_env("APPDATA")}
		delete(orig_sig)
		delete(orig_local)
		delete(orig_app)
	}

	custom := join_path(dir, "sig-home")
	local_app := join_path(dir, "local-app")
	roaming_app := join_path(dir, "roaming-app")
	defer {delete(custom); delete(local_app); delete(roaming_app)}

	// Explicit SIG_CONFIG_HOME overrides LOCALAPPDATA and APPDATA.
	os.set_env("SIG_CONFIG_HOME", custom)
	os.set_env("LOCALAPPDATA", local_app)
	os.set_env("APPDATA", roaming_app)
	r1 := pref.root()
	defer delete(r1)
	testing.expect_value(t, r1, fmt.tprintf(`%s\workspaces`, custom))

	// Invalid relative or UNC SIG_CONFIG_HOME refuses silent fallback.
	os.set_env("SIG_CONFIG_HOME", `relative\path`)
	r_bad := pref.root()
	defer delete(r_bad)
	testing.expect_value(t, r_bad, "")

	os.set_env("SIG_CONFIG_HOME", `\\server\share`)
	r_unc := pref.root()
	defer delete(r_unc)
	testing.expect_value(t, r_unc, "")

	// Unset SIG_CONFIG_HOME uses LOCALAPPDATA\Sig\workspaces.
	os.unset_env("SIG_CONFIG_HOME")
	r2 := pref.root()
	defer delete(r2)
	testing.expect_value(t, r2, fmt.tprintf(`%s\Sig\workspaces`, local_app))

	// Invalid LOCALAPPDATA falls back to APPDATA\Sig\workspaces.
	os.set_env("LOCALAPPDATA", `C:relative`)
	r3 := pref.root()
	defer delete(r3)
	testing.expect_value(t, r3, fmt.tprintf(`%s\Sig\workspaces`, roaming_app))

	// Unset all returns empty string.
	os.unset_env("LOCALAPPDATA")
	os.unset_env("APPDATA")
	r4 := pref.root()
	defer delete(r4)
	testing.expect_value(t, r4, "")
}

@(test)
windows_paths_traversal_and_reparse :: proc(t: ^testing.T) {
	base, ok := make_temp_dir(t, "sig-pref-win-*")
	if !ok {return}
	defer {os.remove_all(base); delete(base)}
	dir := join_path(base, "workspaces")
	defer delete(dir)

	w := ws.single(.Roll)
	testing.expect_value(t, pref.save(dir, "good", &w), "")

	// Reject invalid, relative, UNC, device, drive-root, and traversal directory paths.
	bad_dirs := [?]string {
		"",
		`C:\`,
		`C:relative`,
		`relative\workspaces`,
		`\\server\share\workspaces`,
		`\\?\C:\workspaces`,
		fmt.tprintf(`%s\..\escape`, base),
		fmt.tprintf(`%s\.\workspaces`, base),
		fmt.tprintf(`%s\bad*dir`, base),
		fmt.tprintf("%s\\bad\x00dir", base),
	}
	for bd in bad_dirs {
		testing.expect(t, pref.save(bd, "good", &w) != "")
		_, lerr := pref.load(bd, "good")
		testing.expect(t, lerr != "")
		_, lierr := pref.list(bd)
		testing.expect(t, lierr != "")
		testing.expect(t, pref.remove(bd, "good") != "")
	}

	// Best-effort symlink check (CreateSymbolicLinkW requires Developer Mode or elevation).
	real_file := join_path(dir, "good.json")
	sym_file := join_path(dir, "link.json")
	defer {delete(real_file); delete(sym_file)}
	wreal := win.utf8_to_wstring(real_file, context.temp_allocator)
	wsym := win.utf8_to_wstring(sym_file, context.temp_allocator)
	SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE :: win.DWORD(0x2)
	if win.CreateSymbolicLinkW(wsym, wreal, SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE) {
		_, sym_lerr := pref.load(dir, "link")
		testing.expect(t, sym_lerr != "")
		testing.expect(t, pref.save(dir, "link", &w) != "")
		testing.expect(t, pref.remove(dir, "link") != "")
		listed, lierr := pref.list(dir)
		defer free_list(listed)
		testing.expect_value(t, lierr, "")
		for name in listed {testing.expect(t, name != "link")}
	}
}
