#+build windows
package preferences

import "../files"
import "core:fmt"
import "core:strings"

@(private)
settings_open :: proc(dir: string, write: bool) -> (files.Directory, string) {
	buf: [512]byte
	clean, ok := valid_windows_abs_dir(dir, &buf)
	if !ok {return files.INVALID, "invalid configuration directory"}
	exists, err := theme_win_dir(clean, write, context.allocator)
	if !write && !exists && err == "directory missing" {return files.INVALID, ""}
	if err != "" {return files.INVALID, err}
	if write {return files.acquire(clean)}
	return files.open_dir(clean)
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
	path := fmt.aprintf("%s\\%s", dir, leaf)
	exists, err := theme_win_inspect(path, false, context.allocator)
	if !exists && err == "theme file missing" {return false, ""}
	if err != "" {return false, "cannot access configuration as a regular file"}
	return true, ""
}
