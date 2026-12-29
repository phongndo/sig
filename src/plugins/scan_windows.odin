#+build windows
package plugins

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import "core:unicode/utf8"

@(private)
Dir_Key :: struct {
	vol:    u32,
	idx_hi: u32,
	idx_lo: u32,
}

@(private = "file")
Win_Entry :: struct {
	name:  string,
	attrs: win.DWORD,
	size:  u64,
}

@(private)
scan_root :: proc(st: ^Scan_State, raw_path: string, formats: Format_Set, optional: bool) {
	clean := trim_trailing_seps(raw_path)
	if clean == "" || strings.contains(clean, "\x00") || !utf8.valid_string(clean) {
		add_diag(st, .Root_Invalid, "", "invalid root path")
		return
	}

	key, err_kind, err_msg := open_dir_identity(clean, st.temp)
	if err_msg != "" {
		if err_kind == .Root_Missing && optional {return}
		add_diag(st, err_kind, clean, err_msg)
		return
	}
	if key in st.visited {return}
	st.visited[key] = true
	walk_dir_win(st, clean, clean, formats, 0)
}

@(private = "file")
open_dir_identity :: proc(
	path: string,
	temp: mem.Allocator,
) -> (
	key: Dir_Key,
	err_kind: Diagnostic_Kind,
	err_msg: string,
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
			return {}, .Root_Missing, "directory does not exist"
		case win.ERROR_INVALID_NAME:
			return {}, .Root_Invalid, "invalid root path"
		case:
			return {}, .Root_Unreadable, "cannot open directory"
		}
	}
	defer win.CloseHandle(h)

	info: win.BY_HANDLE_FILE_INFORMATION
	if !win.GetFileInformationByHandle(h, &info) {
		return {}, .Root_Unreadable, "cannot inspect directory"
	}
	if (info.dwFileAttributes & win.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return {}, .Root_Symlink, "skipped reparse point directory"
	}
	if (info.dwFileAttributes & win.FILE_ATTRIBUTE_DIRECTORY) == 0 {
		return {}, .Root_Invalid, "root path is not a directory"
	}
	return Dir_Key{info.dwVolumeSerialNumber, info.nFileIndexHigh, info.nFileIndexLow}, {}, ""
}

@(private = "file")
walk_dir_win :: proc(
	st: ^Scan_State,
	root_path, dir_path: string,
	formats: Format_Set,
	depth: int,
) {
	pattern := join_win_path(dir_path, "*", st.temp)
	wpattern := win.utf8_to_wstring(pattern, st.temp)
	find_data: win.WIN32_FIND_DATAW
	h := win.FindFirstFileW(wpattern, &find_data)
	if h == win.INVALID_HANDLE_VALUE {
		code := win.GetLastError()
		if code == win.ERROR_FILE_NOT_FOUND {return}
		add_diag(st, .Root_Unreadable, dir_path, "cannot enumerate directory")
		return
	}

	entries := make([dynamic]Win_Entry, 0, 16, st.temp)
	for {
		name, ok := decode_win_name(find_data.cFileName[:], st.temp)
		if !ok {
			add_diag(st, .Invalid_Name, dir_path, "skipped entry with invalid UTF-16 name")
		} else if name != "." && name != ".." {
			if st.scanned >= MAX_ENTRIES {
				st.truncated = true
				add_diag(st, .Entry_Limit, dir_path, "entry scan limit (8192) reached")
				break
			}
			st.scanned += 1
			size := (u64(find_data.nFileSizeHigh) << 32) | u64(find_data.nFileSizeLow)
			append(
				&entries,
				Win_Entry{name = name, attrs = find_data.dwFileAttributes, size = size},
			)
		}
		if !win.FindNextFileW(h, &find_data) {break}
	}
	win.FindClose(h)

	slice.sort_by(entries[:], proc(a, b: Win_Entry) -> bool {return a.name < b.name})

	for entry in entries {
		if !utf8.valid_string(entry.name) || strings.contains_any(entry.name, "/\\\x00") {
			add_diag(
				st,
				.Invalid_Name,
				dir_path,
				"skipped entry with invalid UTF-8 or path separator",
			)
			continue
		}
		full_path := join_win_path(dir_path, entry.name, st.temp)

		// Skip reparse points (symlinks, junctions, mount points) before any descent.
		if (entry.attrs & win.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
			add_diag(st, .Symlink_Skipped, full_path, "skipped reparse point")
			continue
		}
		// Skip hidden files and directories cleanly.
		if (entry.attrs & win.FILE_ATTRIBUTE_HIDDEN) != 0 {
			continue
		}

		is_dir := (entry.attrs & win.FILE_ATTRIBUTE_DIRECTORY) != 0
		is_reg := !is_dir

		if fmt_kind, stem, ext, matched := match_plugin_name(entry.name); matched {
			if !(fmt_kind in formats) {continue}
			if stem == "" {
				add_diag(st, .Malformed_Bundle, full_path, "plugin filename has empty stem")
				continue
			}
			kind, why := validate_candidate_win(
				full_path,
				fmt_kind,
				is_dir,
				is_reg,
				entry.size,
				st.temp,
			)
			if why != "" {
				add_diag(st, .Malformed_Bundle, full_path, why)
				continue
			}
			if !add_item(st, fmt_kind, kind, stem, ext, entry.name, full_path, root_path) {
				return
			}
			continue
		}

		if !is_dir {continue}
		if depth >= MAX_DEPTH {
			st.truncated = true
			add_diag(st, .Depth_Limit, full_path, "maximum scan depth (8) reached")
			continue
		}
		sub_key, sub_err_kind, sub_err_msg := open_dir_identity(full_path, st.temp)
		if sub_err_msg != "" {
			diag_kind :=
				Diagnostic_Kind.Symlink_Skipped if sub_err_kind == .Root_Symlink else .Root_Unreadable
			add_diag(st, diag_kind, full_path, sub_err_msg)
			continue
		}
		if sub_key in st.visited {continue}
		st.visited[sub_key] = true
		walk_dir_win(st, root_path, full_path, formats, depth + 1)
	}
}

@(private = "file")
validate_candidate_win :: proc(
	full_path: string,
	format: Format,
	is_dir, is_reg: bool,
	size: u64,
	temp: mem.Allocator,
) -> (
	Kind,
	string,
) {
	switch format {
	case .AU:
		if !is_dir {return .Bundle, "AU .component must be a bundle directory"}
		return .Bundle, check_bundle_win(full_path, false, temp)
	case .VST3:
		// Windows supports both modern .vst3 bundles (Contents/<arch>-win) and legacy flat .vst3 files.
		if is_reg {
			if size == 0 {return .File, "VST3 file is empty"}
			return .File, ""
		}
		return .Bundle, check_bundle_win(full_path, true, temp)
	case .CLAP:
		if is_reg {
			if size == 0 {return .File, "CLAP file is empty"}
			return .File, ""
		}
		return .Bundle, check_bundle_win(full_path, false, temp)
	}
	return .Bundle, "unknown format"
}

@(private = "file")
check_bundle_win :: proc(
	bundle_path: string,
	allow_arch_subdirs: bool,
	temp: mem.Allocator,
) -> string {
	contents_path := join_win_path(bundle_path, "Contents", temp)
	_, ckind, cmsg := open_dir_identity(contents_path, temp)
	if cmsg != "" {
		if ckind == .Root_Symlink {return "bundle Contents is a reparse point"}
		return "bundle missing Contents directory"
	}

	// Check macOS-style Contents/Info.plist + Contents/MacOS when present.
	plist_attrs, plist_ok := non_reparse_attrs(
		join_win_path(contents_path, "Info.plist", temp),
		temp,
	)
	macos_attrs, macos_ok := non_reparse_attrs(join_win_path(contents_path, "MacOS", temp), temp)
	has_plist := plist_ok && (plist_attrs & win.FILE_ATTRIBUTE_DIRECTORY) == 0
	has_macos := macos_ok && (macos_attrs & win.FILE_ATTRIBUTE_DIRECTORY) != 0
	if has_plist && has_macos {return ""}

	if allow_arch_subdirs {
		pattern := join_win_path(contents_path, "*", temp)
		wpattern := win.utf8_to_wstring(pattern, temp)
		fd: win.WIN32_FIND_DATAW
		h := win.FindFirstFileW(wpattern, &fd)
		if h == win.INVALID_HANDLE_VALUE {
			return "cannot enumerate bundle Contents directory"
		}
		defer win.FindClose(h)
		checked := 0
		for checked < 64 {
			sub, ok := decode_win_name(fd.cFileName[:], temp)
			if ok && sub != "." && sub != ".." {
				checked += 1
				if (fd.dwFileAttributes & win.FILE_ATTRIBUTE_REPARSE_POINT) == 0 &&
				   (fd.dwFileAttributes & win.FILE_ATTRIBUTE_DIRECTORY) != 0 &&
				   is_vst3_arch_dir(sub) {
					return ""
				}
			}
			if !win.FindNextFileW(h, &fd) {break}
		}
		return "VST3 bundle missing Contents/<arch>-win or Contents/MacOS+Info.plist"
	}

	if !has_plist {return "bundle missing regular Contents/Info.plist"}
	return "bundle missing Contents/MacOS directory"
}

@(private = "file")
decode_win_name :: proc(buf: []u16, allocator: mem.Allocator) -> (string, bool) {
	n := 0
	for n < len(buf) && buf[n] != 0 {
		n += 1
	}
	s, err := win.utf16_to_utf8(buf[:n], allocator)
	return s, err == nil
}

@(private = "file")
non_reparse_attrs :: proc(path: string, temp: mem.Allocator) -> (win.DWORD, bool) {
	wpath := win.utf8_to_wstring(path, temp)
	attrs := win.GetFileAttributesW(wpath)
	if attrs == win.INVALID_FILE_ATTRIBUTES {return 0, false}
	if (attrs & win.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {return 0, false}
	return attrs, true
}

@(private = "file")
join_win_path :: proc(dir, leaf: string, allocator := context.allocator) -> string {
	if len(dir) > 0 && (dir[len(dir) - 1] == '\\' || dir[len(dir) - 1] == '/') {
		return fmt.aprintf("%s%s", dir, leaf, allocator = allocator)
	}
	return fmt.aprintf(`%s\%s`, dir, leaf, allocator = allocator)
}
