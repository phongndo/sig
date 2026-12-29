#+build windows
package preferences

import "../files"
import "../workspace"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import win "core:sys/windows"

@(private)
platform_root :: proc() -> string {
	sig_home, _ := os.lookup_env("SIG_CONFIG_HOME", context.allocator)
	defer delete(sig_home)
	local_app, _ := os.lookup_env("LOCALAPPDATA", context.allocator)
	defer delete(local_app)
	appdata, _ := os.lookup_env("APPDATA", context.allocator)
	defer delete(appdata)
	return resolve_windows_root(sig_home, local_app, appdata)
}

@(private = "file")
join_win :: proc(dir, leaf: string, allocator := context.allocator) -> string {
	return fmt.aprintf(`%s\%s`, dir, leaf, allocator = allocator)
}

@(private = "file")
inspect_win_path :: proc(
	path: string,
	expect_dir: bool,
	temp: type_of(context.allocator),
) -> (
	exists: bool,
	err: string,
) {
	wpath := win.utf8_to_wstring(path, temp)
	h := win.CreateFileW(
		wpath,
		win.FILE_READ_ATTRIBUTES,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE,
		nil,
		win.OPEN_EXISTING,
		win.FILE_FLAG_BACKUP_SEMANTICS | win.FILE_FLAG_OPEN_REPARSE_POINT,
		nil,
	)
	if h == win.INVALID_HANDLE_VALUE {
		code := win.GetLastError()
		switch code {
		case win.ERROR_FILE_NOT_FOUND, win.ERROR_PATH_NOT_FOUND:
			return false, "directory missing" if expect_dir else "workspace preset not found"
		case win.ERROR_ACCESS_DENIED:
			return true, "cannot access path"
		case:
			return true, "cannot inspect path"
		}
	}
	defer win.CloseHandle(h)

	info: win.BY_HANDLE_FILE_INFORMATION
	if !win.GetFileInformationByHandle(h, &info) {
		return true, "cannot inspect path"
	}
	if (info.dwFileAttributes & win.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return true,
			"directory is symlinked" if expect_dir else "preset path is not a regular file"
	}
	is_dir := (info.dwFileAttributes & win.FILE_ATTRIBUTE_DIRECTORY) != 0
	if expect_dir && !is_dir {
		return true, "path is not a directory"
	}
	if !expect_dir && is_dir {
		return true, "preset path is not a regular file"
	}
	return true, ""
}

// Verify every existing component under the drive root is a real directory
// (no reparse points/symlinks/junctions). When create is true, create missing
// subdirectories sequentially and re-verify each one.
@(private = "file")
verify_or_create_win_dir :: proc(
	clean: string,
	create: bool,
	temp: type_of(context.allocator),
) -> (
	exists: bool,
	err: string,
) {
	// Reject reparse points on any existing component along the path.
	i := 3
	for i < len(clean) {
		slash := strings.index_byte(clean[i:], '\\')
		next_end := len(clean) if slash < 0 else i + slash
		prefix := clean[:next_end]
		ex, perr := inspect_win_path(prefix, true, temp)
		if perr != "" {
			if !ex && create {
				wprefix := win.utf8_to_wstring(prefix, temp)
				if !win.CreateDirectoryW(wprefix, nil) {
					code := win.GetLastError()
					if code != win.ERROR_ALREADY_EXISTS {
						return false, "cannot create workspace directory"
					}
				}
				ex2, perr2 := inspect_win_path(prefix, true, temp)
				if perr2 != "" {return ex2, perr2}
			} else {
				return ex, perr
			}
		}
		if slash < 0 {break}
		i = next_end + 1
	}
	return true, ""
}

@(private = "file")
scan_win_presets :: proc(
	clean: string,
	out: ^[MAX_PRESETS]Slug_Entry,
	temp: type_of(context.allocator),
) -> (
	kept: int,
	total: int,
	err: string,
) {
	pattern := join_win(clean, "*.json", temp)
	wpattern := win.utf8_to_wstring(pattern, temp)
	fd: win.WIN32_FIND_DATAW
	h := win.FindFirstFileW(wpattern, &fd)
	if h == win.INVALID_HANDLE_VALUE {
		code := win.GetLastError()
		if code == win.ERROR_FILE_NOT_FOUND {return 0, 0, ""}
		return 0, 0, "cannot read workspace directory"
	}
	defer win.FindClose(h)

	scanned := 0
	for scanned < MAX_DIR_SCAN {
		scanned += 1
		if (fd.dwFileAttributes &
			   (win.FILE_ATTRIBUTE_REPARSE_POINT | win.FILE_ATTRIBUTE_DIRECTORY)) ==
		   0 {
			name, conv_err := win.utf16_to_utf8(fd.cFileName[:], temp)
			if conv_err == nil && strings.has_suffix(name, ".json") {
				stem := name[:len(name) - len(".json")]
				if valid_slug(stem) {
					total += 1
					insert_sorted_slug(out, &kept, stem)
				}
			}
		}
		if !win.FindNextFileW(h, &fd) {break}
	}
	return kept, total, ""
}

@(private)
platform_save :: proc(dir, leaf: string, _cleaf: cstring, data: []byte) -> string {
	dir_buf: [512]byte
	clean, ok := valid_windows_abs_dir(dir, &dir_buf)
	if !ok {return "invalid workspace directory path"}

	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)

	if _, derr := verify_or_create_win_dir(clean, true, temp); derr != "" {return derr}

	target := join_win(clean, leaf, temp)
	exists, terr := inspect_win_path(target, false, temp)
	if exists && terr != "" {return terr}
	if !exists {
		entries: [MAX_PRESETS]Slug_Entry
		_, total, serr := scan_win_presets(clean, &entries, temp)
		if serr != "" {return serr}
		if total >= MAX_PRESETS {return "workspace preset limit reached"}
	}

	fd, ferr := files.open_dir(clean)
	if ferr != "" {return "cannot open workspace directory"}
	defer files.close(fd)

	if pub_err := files.publish_leaf(fd, leaf, data, true); pub_err != "" {
		return "cannot save workspace preset"
	}
	return ""
}

@(private)
platform_load :: proc(dir, leaf: string) -> (workspace.Workspace, string) {
	empty := workspace.Workspace {
		root = workspace.NONE,
	}
	dir_buf: [512]byte
	clean, ok := valid_windows_abs_dir(dir, &dir_buf)
	if !ok {return empty, "invalid workspace directory path"}

	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)

	if _, derr := verify_or_create_win_dir(clean, false, temp); derr != "" {return empty, derr}
	target := join_win(clean, leaf, temp)
	if _, terr := inspect_win_path(target, false, temp); terr != "" {return empty, terr}

	fd, ferr := files.open_dir(clean)
	if ferr != "" {return empty, "cannot open workspace directory"}
	defer files.close(fd)

	data: []byte
	read_err: string
	{
		context.allocator = temp
		data, read_err = files.read_leaf(fd, leaf, workspace.MAX_PRESET_BYTES)
	}
	if read_err != "" {return empty, "cannot read workspace preset"}
	return workspace.decode(data)
}

@(private)
platform_list :: proc(dir: string) -> ([]string, string) {
	dir_buf: [512]byte
	clean, ok := valid_windows_abs_dir(dir, &dir_buf)
	if !ok {return nil, "invalid workspace directory path"}

	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)

	exists, derr := verify_or_create_win_dir(clean, false, temp)
	if !exists && derr == "directory missing" {return nil, ""}
	if derr != "" {return nil, derr}

	entries: [MAX_PRESETS]Slug_Entry
	kept, _, serr := scan_win_presets(clean, &entries, temp)
	if serr != "" {return nil, serr}
	if kept == 0 {return nil, ""}

	names := make([]string, kept)
	for i in 0 ..< kept {
		names[i] = strings.clone(slug_str(&entries[i]))
	}
	return names, ""
}

@(private)
platform_remove :: proc(dir, leaf: string, _cleaf: cstring) -> string {
	dir_buf: [512]byte
	clean, ok := valid_windows_abs_dir(dir, &dir_buf)
	if !ok {return "invalid workspace directory path"}

	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)

	if _, derr := verify_or_create_win_dir(clean, false, temp); derr != "" {return derr}
	target := join_win(clean, leaf, temp)
	if _, terr := inspect_win_path(target, false, temp); terr != "" {return terr}

	wtarget := win.utf8_to_wstring(target, temp)
	if !win.DeleteFileW(wtarget) {return "cannot remove workspace preset"}
	return ""
}
