#+build darwin, linux
package preferences_test

import pref "../../src/preferences"
import ws "../../src/workspace"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
make_symlink :: proc(target, link: string) -> bool {
	ct := strings.clone_to_cstring(target)
	defer delete(ct)
	cl := strings.clone_to_cstring(link)
	defer delete(cl)
	return posix.symlink(ct, cl) == .OK
}

@(private = "file")
stat_mode :: proc(path: string) -> (posix.mode_t, bool) {
	cp := strings.clone_to_cstring(path)
	defer delete(cp)
	st: posix.stat_t
	if posix.lstat(cp, &st) != .OK {return {}, false}
	return st.st_mode, true
}

@(private)
has_temp_files :: proc(dir: string) -> bool {
	cdir := strings.clone_to_cstring(dir)
	defer delete(cdir)
	dirp := posix.opendir(cdir)
	if dirp == nil {return false}
	defer posix.closedir(dirp)
	for {
		e := posix.readdir(dirp)
		if e == nil {break}
		name := string(cstring(raw_data(e.d_name[:])))
		if strings.has_prefix(name, ".sig-write-") {return true}
	}
	return false
}

@(test)
root_env_precedence_posix :: proc(t: ^testing.T) {
	dir, ok := make_temp_dir(t, "sig-pref-env-*")
	if !ok {return}
	defer {os.remove_all(dir); delete(dir)}

	use_test_env()
	orig_sig, had_sig := os.lookup_env("SIG_CONFIG_HOME", context.allocator)
	orig_xdg, had_xdg := os.lookup_env("XDG_CONFIG_HOME", context.allocator)
	orig_home, had_home := os.lookup_env("HOME", context.allocator)
	defer {
		if had_sig {os.set_env("SIG_CONFIG_HOME", orig_sig)} else {os.unset_env("SIG_CONFIG_HOME")}
		if had_xdg {os.set_env("XDG_CONFIG_HOME", orig_xdg)} else {os.unset_env("XDG_CONFIG_HOME")}
		if had_home {os.set_env("HOME", orig_home)} else {os.unset_env("HOME")}
		delete(orig_sig)
		delete(orig_xdg)
		delete(orig_home)
	}

	custom := fmt.aprintf("%s/sig-home", dir)
	xdg := fmt.aprintf("%s/xdg-home", dir)
	fake_home := fmt.aprintf("%s/user-home", dir)
	defer {delete(custom); delete(xdg); delete(fake_home)}

	os.set_env("SIG_CONFIG_HOME", custom)
	os.set_env("XDG_CONFIG_HOME", xdg)
	os.set_env("HOME", fake_home)
	r1 := pref.root()
	defer delete(r1)
	testing.expect_value(t, r1, fmt.tprintf("%s/workspaces", custom))

	os.set_env("SIG_CONFIG_HOME", "relative/path")
	r_bad := pref.root()
	defer delete(r_bad)
	testing.expect_value(t, r_bad, "")

	os.unset_env("SIG_CONFIG_HOME")
	r2 := pref.root()
	defer delete(r2)
	testing.expect_value(t, r2, fmt.tprintf("%s/sig/workspaces", xdg))

	os.set_env("XDG_CONFIG_HOME", "relative-xdg")
	r3 := pref.root()
	defer delete(r3)
	testing.expect_value(t, r3, fmt.tprintf("%s/.config/sig/workspaces", fake_home))

	os.unset_env("XDG_CONFIG_HOME")
	os.unset_env("HOME")
	r4 := pref.root()
	defer delete(r4)
	testing.expect_value(t, r4, "")
}

@(test)
posix_modes_traversal_symlinks_and_permissions :: proc(t: ^testing.T) {
	base, ok := make_temp_dir(t, "sig-pref-posix-*")
	if !ok {return}
	defer {os.remove_all(base); delete(base)}
	dir := fmt.aprintf("%s/sig/workspaces", base)
	defer delete(dir)

	w := ws.single(.Roll)
	testing.expect_value(t, pref.save(dir, "good", &w), "")

	// Created dirs are 0700 and preset files are 0600 (user-only).
	dir_mode, dok := stat_mode(dir)
	testing.expect(
		t,
		dok &&
		posix.S_ISDIR(dir_mode) &&
		(dir_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}) == {},
	)
	real_file := fmt.aprintf("%s/good.json", dir)
	defer delete(real_file)
	file_mode, fok := stat_mode(real_file)
	testing.expect(
		t,
		fok &&
		posix.S_ISREG(file_mode) &&
		(file_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}) == {},
	)

	// Reject invalid/relative/traversal dir paths.
	bad_dirs := [?]string {
		"",
		"/",
		"relative/workspaces",
		fmt.tprintf("%s/../escape", base),
		fmt.tprintf("%s/./workspaces", base),
		fmt.tprintf("%s/bad\x00dir", base),
	}
	for bd in bad_dirs {
		testing.expect(t, pref.save(bd, "good", &w) != "")
		_, lerr := pref.load(bd, "good")
		testing.expect(t, lerr != "")
		_, lierr := pref.list(bd)
		testing.expect(t, lierr != "")
		testing.expect(t, pref.remove(bd, "good") != "")
	}

	// Reject symlinked preset files and omit them from list().
	sym_file := fmt.aprintf("%s/link.json", dir)
	defer delete(sym_file)
	testing.expect(t, make_symlink(real_file, sym_file))
	_, sym_lerr := pref.load(dir, "link")
	testing.expect(t, sym_lerr != "")
	testing.expect(t, pref.save(dir, "link", &w) != "")
	testing.expect(t, pref.remove(dir, "link") != "")
	listed, lierr := pref.list(dir)
	defer free_list(listed)
	testing.expect_value(t, lierr, "")
	for name in listed {testing.expect(t, name != "link")}

	// Reject symlinked target directory and symlinked parent directory.
	sym_dir := fmt.aprintf("%s/sym-ws", base)
	sym_child := fmt.aprintf("%s/sym-ws/sub", base)
	defer {delete(sym_dir); delete(sym_child)}
	testing.expect(t, make_symlink(dir, sym_dir))
	testing.expect(t, pref.save(sym_dir, "ok", &w) != "")
	_, sd_lerr := pref.load(sym_dir, "good")
	testing.expect(t, sd_lerr != "")
	_, sd_lierr := pref.list(sym_dir)
	testing.expect(t, sd_lierr != "")
	testing.expect(t, pref.remove(sym_dir, "good") != "")
	testing.expect(t, pref.save(sym_child, "ok", &w) != "")

	// Reject group/world-writable directories.
	loose_dir := fmt.aprintf("%s/loose", base)
	defer delete(loose_dir)
	testing.expect(t, os.make_directory(loose_dir) == nil)
	cloose := strings.clone_to_cstring(loose_dir)
	defer delete(cloose)
	testing.expect(t, posix.chmod(cloose, {.IRUSR, .IWUSR, .IXUSR, .IWGRP}) == .OK)
	testing.expect(t, pref.save(loose_dir, "ok", &w) != "")
	_, loose_lierr := pref.list(loose_dir)
	testing.expect(t, loose_lierr != "")
}
