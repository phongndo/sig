#+build windows
package preferences

import "../files"
import "core:fmt"
import vm "core:mem/virtual"
import "core:strings"
import win "core:sys/windows"

@(private = "file")
THEME_FILE :: "theme.json"

@(private)
theme_win_inspect :: proc(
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
			return false, "directory missing" if expect_dir else "theme file missing"
		case win.ERROR_ACCESS_DENIED:
			return true, "cannot access path"
		case:
			return true, "cannot inspect path"
		}
	}
	defer win.CloseHandle(h)

	info: win.BY_HANDLE_FILE_INFORMATION
	if !win.GetFileInformationByHandle(h, &info) {return true, "cannot inspect path"}
	if (info.dwFileAttributes & win.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return true, "directory is symlinked" if expect_dir else "theme path is not a regular file"
	}
	is_dir := (info.dwFileAttributes & win.FILE_ATTRIBUTE_DIRECTORY) != 0
	if expect_dir && !is_dir {return true, "path is not a directory"}
	if !expect_dir && is_dir {return true, "theme path is not a regular file"}
	return true, ""
}

@(private)
theme_win_dir :: proc(
	clean: string,
	create: bool,
	temp: type_of(context.allocator),
) -> (
	exists: bool,
	err: string,
) {
	i := 3
	for i < len(clean) {
		slash := strings.index_byte(clean[i:], '\\')
		next_end := len(clean) if slash < 0 else i + slash
		prefix := clean[:next_end]
		ex, perr := theme_win_inspect(prefix, true, temp)
		if perr != "" {
			if !ex && create {
				wprefix := win.utf8_to_wstring(prefix, temp)
				if !win.CreateDirectoryW(wprefix, nil) {
					if win.GetLastError() != win.ERROR_ALREADY_EXISTS {
						return false, "cannot create theme directory"
					}
				}
				ex2, perr2 := theme_win_inspect(prefix, true, temp)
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

@(private)
platform_load_theme :: proc(dir: string, initial: Theme) -> (Theme, string) {
	dir_buf: [512]byte
	clean, ok := valid_windows_abs_dir(dir, &dir_buf)
	if !ok {return theme_default(), "invalid theme directory path"}

	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)

	dir_exists, derr := theme_win_dir(clean, false, temp)
	if !dir_exists && derr == "directory missing" {return initial, ""}
	if derr != "" {return theme_default(), derr}

	target := fmt.aprintf(`%s\%s`, clean, THEME_FILE, allocator = temp)
	file_exists, ferr := theme_win_inspect(target, false, temp)
	if !file_exists && ferr == "theme file missing" {return initial, ""}
	if ferr != "" {return theme_default(), ferr}

	fd, oerr := files.open_dir(clean)
	if oerr != "" {return theme_default(), "cannot open theme directory"}
	defer files.close(fd)

	data: []byte
	read_err: string
	{
		context.allocator = temp
		data, read_err = files.read_leaf(fd, THEME_FILE, MAX_THEME_BYTES)
	}
	if read_err != "" {return theme_default(), "cannot read theme file"}
	return theme_decode(data)
}

@(private)
platform_save_theme :: proc(dir: string, data: []byte) -> string {
	dir_buf: [512]byte
	clean, ok := valid_windows_abs_dir(dir, &dir_buf)
	if !ok {return "invalid theme directory path"}

	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)

	if _, derr := theme_win_dir(clean, true, temp); derr != "" {return derr}
	target := fmt.aprintf(`%s\%s`, clean, THEME_FILE, allocator = temp)
	exists, terr := theme_win_inspect(target, false, temp)
	if exists && terr != "" {return terr}

	fd, oerr := files.open_dir(clean)
	if oerr != "" {return "cannot open theme directory"}
	defer files.close(fd)

	if pub_err := files.publish_leaf(fd, THEME_FILE, data, true); pub_err != "" {
		return "cannot save theme file"
	}
	return ""
}
