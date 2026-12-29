#+build darwin, linux
package preferences

import "../files"
import "core:strings"
import "core:sys/posix"

@(private)
settings_open :: proc(dir: string, write: bool) -> (files.Directory, string) {
	if !write {
		fd, exists, err := theme_open_dir(dir)
		if !exists && err == "directory missing" {return files.INVALID, ""}
		return fd, err
	}
	checked, err := theme_ensure_dir(dir)
	if err != "" {return files.INVALID, err}
	defer files.close(checked)
	fd, why := files.acquire(dir)
	if why != "" {return files.INVALID, why}
	if !files.matches(checked, dir) || !files.matches(fd, dir) {
		files.close(fd)
		return files.INVALID, "configuration directory changed"
	}
	return fd, ""
}

@(private)
settings_regular :: proc(
	dir: string,
	fd: files.Directory,
	leaf := SETTINGS_FILE,
) -> (
	bool,
	string,
) {
	if leaf == "" ||
	   leaf == "." ||
	   leaf == ".." ||
	   strings.contains_any(leaf, "/\\\x00") {return false, "invalid configuration filename"}
	st: posix.stat_t
	cleaf := strings.clone_to_cstring(leaf)
	defer delete(cleaf)
	if posix.fstatat(fd, cleaf, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		if posix.errno() == .ENOENT {return false, ""}
		return false, "cannot inspect configuration file"
	}
	if !posix.S_ISREG(st.st_mode) ||
	   st.st_uid != posix.getuid() ||
	   (st.st_mode & {.IWGRP, .IWOTH}) != {} {
		return false, "configuration must be a regular file writable only by its owner"
	}
	return true, ""
}
