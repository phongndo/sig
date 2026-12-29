#+build darwin, linux
package plugins

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

@(private)
Dir_Key :: struct {
	dev: posix.dev_t,
	ino: posix.ino_t,
}

@(private)
scan_root :: proc(st: ^Scan_State, raw_path: string, formats: Format_Set, optional: bool) {
	clean := trim_trailing_seps(raw_path)
	if clean == "" || strings.contains(clean, "\x00") || !utf8.valid_string(clean) {
		add_diag(st, .Root_Invalid, "", "invalid root path")
		return
	}
	cpath := strings.clone_to_cstring(clean, st.temp)
	fd: posix.FD = -1
	for {
		fd = posix.open(cpath, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if fd >= 0 {break}
		code := posix.errno()
		if code == .EINTR {continue}
		#partial switch code {
		case .ENOENT:
			if !optional {
				add_diag(st, .Root_Missing, clean, "directory does not exist")
			}
		case .ELOOP:
			add_diag(st, .Root_Symlink, clean, "skipped symlinked root directory")
		case .ENOTDIR:
			lst: posix.stat_t
			if posix.lstat(cpath, &lst) == .OK && posix.S_ISLNK(lst.st_mode) {
				add_diag(st, .Root_Symlink, clean, "skipped symlinked root directory")
			} else {
				add_diag(st, .Root_Invalid, clean, "root path is not a directory")
			}
		case:
			add_diag(st, .Root_Unreadable, clean, "cannot open root directory")
		}
		return
	}

	dir_st: posix.stat_t
	if posix.fstat(fd, &dir_st) != .OK || !posix.S_ISDIR(dir_st.st_mode) {
		posix.close(fd)
		add_diag(st, .Root_Unreadable, clean, "cannot stat root directory")
		return
	}
	key := Dir_Key{dir_st.st_dev, dir_st.st_ino}
	if key in st.visited {
		posix.close(fd)
		return
	}
	st.visited[key] = true
	walk_dir(st, fd, clean, clean, formats, 0)
}

// Takes ownership of dir_fd and closes it via closedir (or posix.close on error).
@(private = "file")
walk_dir :: proc(
	st: ^Scan_State,
	dir_fd: posix.FD,
	root_path, dir_path: string,
	formats: Format_Set,
	depth: int,
) {
	dirp := posix.fdopendir(dir_fd)
	if dirp == nil {
		posix.close(dir_fd)
		add_diag(st, .Root_Unreadable, dir_path, "cannot read directory")
		return
	}
	defer posix.closedir(dirp)

	names := make([dynamic]string, 0, 16, st.temp)
	for {
		entry := posix.readdir(dirp)
		if entry == nil {break}
		name := string(cstring(raw_data(entry.d_name[:])))
		if name == "." || name == ".." {continue}
		if st.scanned >= MAX_ENTRIES {
			st.truncated = true
			add_diag(st, .Entry_Limit, dir_path, "entry scan limit (8192) reached")
			break
		}
		st.scanned += 1
		append(&names, strings.clone(name, st.temp))
	}
	slice.sort(names[:])

	for name in names {
		if !utf8.valid_string(name) || strings.contains_any(name, "/\x00") {
			add_diag(
				st,
				.Invalid_Name,
				dir_path,
				"skipped entry with invalid UTF-8 or path separator",
			)
			continue
		}
		full_path := join_posix_path(dir_path, name, st.temp)
		cname := strings.clone_to_cstring(name, st.temp)
		fst: posix.stat_t
		if posix.fstatat(dir_fd, cname, &fst, {.SYMLINK_NOFOLLOW}) != .OK {
			add_diag(st, .Root_Unreadable, full_path, "cannot stat directory entry")
			continue
		}
		if posix.S_ISLNK(fst.st_mode) {
			add_diag(st, .Symlink_Skipped, full_path, "skipped symbolic link")
			continue
		}

		is_dir := posix.S_ISDIR(fst.st_mode)
		is_reg := posix.S_ISREG(fst.st_mode)
		if !is_dir && !is_reg {continue}

		if fmt_kind, stem, ext, matched := match_plugin_name(name); matched {
			if !(fmt_kind in formats) {continue}
			if stem == "" {
				add_diag(st, .Malformed_Bundle, full_path, "plugin filename has empty stem")
				continue
			}
			kind, why := validate_candidate(dir_fd, cname, fmt_kind, is_dir, is_reg, fst.st_size)
			if why != "" {
				add_diag(st, .Malformed_Bundle, full_path, why)
				continue
			}
			if !add_item(st, fmt_kind, kind, stem, ext, name, full_path, root_path) {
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
		sub_key := Dir_Key{fst.st_dev, fst.st_ino}
		if sub_key in st.visited {continue}
		sub_fd := open_child_dir(dir_fd, cname)
		if sub_fd < 0 {
			if posix.errno() == .ELOOP {
				add_diag(st, .Symlink_Skipped, full_path, "skipped symbolic link")
			} else {
				add_diag(st, .Root_Unreadable, full_path, "cannot open subdirectory")
			}
			continue
		}
		st.visited[sub_key] = true
		walk_dir(st, sub_fd, root_path, full_path, formats, depth + 1)
	}
}

@(private = "file")
open_child_dir :: proc(parent_fd: posix.FD, cname: cstring) -> posix.FD {
	for {
		fd := posix.openat(parent_fd, cname, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if fd >= 0 {return fd}
		if posix.errno() != .EINTR {return -1}
	}
}

@(private = "file")
validate_candidate :: proc(
	parent_fd: posix.FD,
	cname: cstring,
	format: Format,
	is_dir, is_reg: bool,
	size: posix.off_t,
) -> (
	Kind,
	string,
) {
	switch format {
	case .AU:
		if !is_dir {return .Bundle, "AU .component must be a bundle directory"}
		return .Bundle, check_bundle(parent_fd, cname, false)
	case .VST3:
		if !is_dir {return .Bundle, "VST3 .vst3 must be a bundle directory"}
		return .Bundle, check_bundle(parent_fd, cname, true)
	case .CLAP:
		if is_reg {
			if size <= 0 {return .File, "CLAP file is empty"}
			return .File, ""
		}
		if is_dir {
			return .Bundle, check_bundle(parent_fd, cname, false)
		}
		return .File, "unsupported CLAP entry type"
	}
	return .Bundle, "unknown format"
}

@(private = "file")
check_bundle :: proc(parent_fd: posix.FD, cname: cstring, allow_arch_subdirs: bool) -> string {
	bundle_fd := open_child_dir(parent_fd, cname)
	if bundle_fd < 0 {return "cannot open bundle directory"}
	defer posix.close(bundle_fd)

	contents_fd := open_child_dir(bundle_fd, "Contents")
	if contents_fd < 0 {
		if posix.errno() == .ELOOP {return "bundle Contents is a symbolic link"}
		return "bundle missing Contents directory"
	}

	plist_st, macos_st: posix.stat_t
	has_plist :=
		posix.fstatat(contents_fd, "Info.plist", &plist_st, {.SYMLINK_NOFOLLOW}) == .OK &&
		posix.S_ISREG(plist_st.st_mode)
	has_macos :=
		posix.fstatat(contents_fd, "MacOS", &macos_st, {.SYMLINK_NOFOLLOW}) == .OK &&
		posix.S_ISDIR(macos_st.st_mode)
	if has_plist && has_macos {
		posix.close(contents_fd)
		return ""
	}

	if allow_arch_subdirs {
		dirp := posix.fdopendir(contents_fd)
		if dirp == nil {
			posix.close(contents_fd)
			return "cannot read bundle Contents directory"
		}
		defer posix.closedir(dirp)
		checked := 0
		for checked < 64 {
			entry := posix.readdir(dirp)
			if entry == nil {break}
			sub := string(cstring(raw_data(entry.d_name[:])))
			if sub == "." || sub == ".." {continue}
			checked += 1
			if is_vst3_arch_dir(sub) {
				arch_st: posix.stat_t
				if posix.fstatat(
					   contents_fd,
					   cstring(raw_data(entry.d_name[:])),
					   &arch_st,
					   {.SYMLINK_NOFOLLOW},
				   ) ==
					   .OK &&
				   posix.S_ISDIR(arch_st.st_mode) {
					return ""
				}
			}
		}
		return "VST3 bundle missing Contents/MacOS+Info.plist or Contents/<arch>-linux/-win"
	}

	posix.close(contents_fd)
	if !has_plist {return "bundle missing regular Contents/Info.plist"}
	return "bundle missing Contents/MacOS directory"
}

@(private = "file")
join_posix_path :: proc(dir, leaf: string, allocator := context.allocator) -> string {
	if dir == "/" {
		return fmt.aprintf("/%s", leaf, allocator = allocator)
	}
	return fmt.aprintf("%s/%s", dir, leaf, allocator = allocator)
}
