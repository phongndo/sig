#+build darwin, linux

package library

import "../audio"
import "../files"
import "core:fmt"
import "core:mem"
import "core:os"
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
platform_default_root :: proc(caller_alloc, temp: mem.Allocator) -> string {
	if home, ok := os.lookup_env("HOME", temp); ok {
		clean_home := files.clean_dir(home)
		if valid_dir_arg(clean_home) {
			if clean_home == "/" {
				return strings.clone("/Music/Sig/Samples", caller_alloc)
			}
			return fmt.aprintf("%s/Music/Sig/Samples", clean_home, allocator = caller_alloc)
		}
	}
	return ""
}

@(private)
split_parent_dir :: proc(cur: string) -> (parent, comp: string, ok: bool) {
	if cur == "" || cur == "/" || cur == "." {
		return "", "", false
	}
	idx := strings.last_index_byte(cur, '/')
	if idx < 0 {
		return ".", cur, true
	}
	if idx == 0 {
		return "/", cur[1:], true
	}
	return files.clean_dir(cur[:idx]), cur[idx + 1:], true
}

@(private)
valid_root_component :: proc(comp: string) -> bool {
	return comp != "" && comp != "." && comp != ".." && !strings.contains_any(comp, "/\\\x00")
}

@(private)
open_existing_dir :: proc(
	clean_root: string,
) -> (
	fd: files.Directory,
	missing: bool,
	err: string,
) {
	opened, open_err := files.open_dir(clean_root)
	if open_err == "" {
		return opened, false, ""
	}
	// Double-check with lstat so symlinks (including dangling or file-targeted)
	// are always rejected as symlinked across POSIX platforms.
	cpath := strings.clone_to_cstring(clean_root)
	st: posix.stat_t
	if posix.lstat(cpath, &st) == .OK && posix.S_ISLNK(st.st_mode) {
		return files.INVALID, false, "library directory is symlinked"
	}
	switch open_err {
	case "directory is symlinked":
		return files.INVALID, false, "library directory is symlinked"
	case "directory missing":
		return files.INVALID, true, "library directory missing"
	case "path is not a directory":
		return files.INVALID, false, "library path is not a directory"
	case "cannot access directory":
		return files.INVALID, false, "cannot access library directory"
	}
	return files.INVALID, false, "cannot open library directory"
}

@(private)
dir_identity :: proc(fd: files.Directory) -> (Dir_Key, bool) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISDIR(st.st_mode) {
		return {}, false
	}
	return Dir_Key{st.st_dev, st.st_ino}, true
}

// Takes ownership of dir_fd and closes it via closedir (or files.close on error).
@(private)
walk_dir :: proc(st: ^Scan_State, dir_fd: files.Directory, rel_prefix: string, depth: int) {
	dirp := posix.fdopendir(dir_fd)
	if dirp == nil {
		files.close(dir_fd)
		st.skipped += 1
		return
	}
	defer posix.closedir(dirp)

	names := make([dynamic]string, 0, 16, st.temp)
	for {
		entry := posix.readdir(dirp)
		if entry == nil {break}
		name := string(cstring(raw_data(entry.d_name[:])))
		if name == "." || name == ".." {continue}
		if st.scanned >= MAX_SCANNED {
			st.truncated = true
			break
		}
		st.scanned += 1
		append(&names, strings.clone(name, st.temp))
	}
	slice.sort(names[:])

	for name in names {
		if st.hit_entry_limit {
			return
		}
		if strings.has_prefix(name, ".") {
			st.skipped += 1
			continue
		}
		if !utf8.valid_string(name) || strings.contains_any(name, "/\\\x00") {
			st.skipped += 1
			continue
		}

		cname := strings.clone_to_cstring(name, st.temp)
		fst: posix.stat_t
		if posix.fstatat(dir_fd, cname, &fst, {.SYMLINK_NOFOLLOW}) != .OK {
			st.skipped += 1
			continue
		}
		if posix.S_ISLNK(fst.st_mode) {
			st.skipped += 1
			continue
		}

		if posix.S_ISDIR(fst.st_mode) {
			if depth >= MAX_DEPTH {
				st.truncated = true
				st.skipped += 1
				continue
			}
			sub_key := Dir_Key{fst.st_dev, fst.st_ino}
			if sub_key in st.visited {
				st.skipped += 1
				continue
			}
			sub_fd := files.directory_child(dir_fd, name)
			if sub_fd == files.INVALID {
				st.skipped += 1
				continue
			}
			opened_key, ok := dir_identity(sub_fd)
			if !ok || opened_key in st.visited {
				files.close(sub_fd)
				st.skipped += 1
				continue
			}
			st.visited[opened_key] = true
			sub_prefix :=
				name if rel_prefix == "" else fmt.aprintf("%s/%s", rel_prefix, name, allocator = st.temp)
			walk_dir(st, sub_fd, sub_prefix, depth + 1)
			continue
		}

		if !posix.S_ISREG(fst.st_mode) {
			st.skipped += 1
			continue
		}
		if !is_wav_name(name) {
			st.skipped += 1
			continue
		}
		if fst.st_size < 0 || fst.st_size > posix.off_t(audio.MAX_FILE_BYTES) {
			st.skipped += 1
			continue
		}

		if len(st.entries) >= MAX_ENTRIES {
			st.truncated = true
			st.hit_entry_limit = true
			return
		}
		rel_path :=
			name if rel_prefix == "" else fmt.aprintf("%s/%s", rel_prefix, name, allocator = st.temp)
		append(&st.entries, Entry{path = rel_path, bytes = int(fst.st_size)})
	}
}

@(private)
check_leaf_absent :: proc(dir: files.Directory, leaf: string) -> string {
	cleaf := strings.clone_to_cstring(leaf)
	existing: posix.stat_t
	if posix.fstatat(dir, cleaf, &existing, {.SYMLINK_NOFOLLOW}) == .OK {
		if posix.S_ISLNK(existing.st_mode) {
			return "sample path is symlinked"
		}
		return "sample already exists"
	}
	if posix.errno() != .ENOENT {
		return "cannot inspect sample destination"
	}
	return ""
}

@(private)
diagnose_child_dir_error :: proc(parent: files.Directory, comp: string) -> string {
	ccomp := strings.clone_to_cstring(comp)
	st: posix.stat_t
	if posix.fstatat(parent, ccomp, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		#partial switch posix.errno() {
		case .ENOENT:
			return "subdirectory missing"
		case .EACCES, .EPERM:
			return "cannot access subdirectory"
		case:
			return "cannot open subdirectory"
		}
	}
	if posix.S_ISLNK(st.st_mode) {
		return "directory is symlinked"
	}
	if !posix.S_ISDIR(st.st_mode) {
		return "path component is not a directory"
	}
	return "cannot open subdirectory"
}

@(private)
diagnose_leaf_read_error :: proc(dir: files.Directory, leaf: string) -> string {
	cleaf := strings.clone_to_cstring(leaf)
	st: posix.stat_t
	if posix.fstatat(dir, cleaf, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		#partial switch posix.errno() {
		case .ENOENT:
			return "sample missing"
		case .EACCES, .EPERM:
			return "cannot access sample"
		case:
			return "cannot read sample"
		}
	}
	if posix.S_ISLNK(st.st_mode) {
		return "sample path is symlinked"
	}
	if !posix.S_ISREG(st.st_mode) {
		return "sample is not a regular file"
	}
	if st.st_size <= 0 {
		return "sample file is empty"
	}
	if st.st_size > posix.off_t(audio.MAX_FILE_BYTES) {
		return "WAV exceeds 16 MiB"
	}
	return "cannot read sample"
}
