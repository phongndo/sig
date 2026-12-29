#+build darwin, linux
package preferences

import "../files"
import vm "core:mem/virtual"
import "core:strings"
import "core:sys/posix"

@(private = "file")
THEME_FILE :: "theme.json"
@(private = "file")
THEME_FILE_C :: cstring("theme.json")
@(private = "file")
THEME_DIR_MODE :: posix.mode_t{.IRUSR, .IWUSR, .IXUSR}
@(private = "file")
THEME_UNSAFE_WRITE :: posix.mode_t{.IWGRP, .IWOTH}

@(private = "file")
theme_verify_dir :: proc(fd: files.Directory) -> string {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISDIR(st.st_mode) {
		return "path is not a directory"
	}
	if st.st_uid != posix.getuid() {
		return "directory is not owned by current user"
	}
	if (st.st_mode & THEME_UNSAFE_WRITE) != {} {
		return "directory must not be group or world writable"
	}
	return ""
}

@(private)
theme_open_dir :: proc(dir: string) -> (files.Directory, bool, string) {
	clean, ok := valid_posix_abs_dir(dir)
	if !ok {return files.INVALID, false, "invalid theme directory path"}
	cpath := strings.clone_to_cstring(clean)
	defer delete(cpath)
	for {
		fd := posix.open(cpath, {.CLOEXEC, .DIRECTORY, .NOFOLLOW})
		if fd >= 0 {
			if err := theme_verify_dir(fd); err != "" {
				files.close(fd)
				return files.INVALID, true, err
			}
			return fd, true, ""
		}
		#partial switch posix.errno() {
		case .EINTR:
			continue
		case .ENOENT:
			return files.INVALID, false, "directory missing"
		case .ELOOP:
			return files.INVALID, true, "directory is symlinked"
		case .ENOTDIR:
			return files.INVALID, true, "path is not a directory"
		case .EACCES, .EPERM:
			return files.INVALID, true, "cannot access directory"
		case:
			return files.INVALID, true, "cannot open directory"
		}
	}
}

@(private)
theme_ensure_dir :: proc(dir: string) -> (files.Directory, string) {
	clean, ok := valid_posix_abs_dir(dir)
	if !ok {return files.INVALID, "invalid theme directory path"}

	fd, exists, err := theme_open_dir(clean)
	if err == "" {return fd, ""}
	if exists {return files.INVALID, err}

	segments: [64]string
	seg_count := 0
	cur := clean
	ancestor := files.INVALID
	for {
		slash := strings.last_index_byte(cur, '/')
		if slash <= 0 {return files.INVALID, "cannot create directory under root"}
		if seg_count >= len(segments) {return files.INVALID, "theme directory path too deep"}
		segments[seg_count] = cur[slash + 1:]
		seg_count += 1
		cur = cur[:slash]

		afd, aexists, aerr := theme_open_dir(cur)
		if aerr == "" {
			ancestor = afd
			break
		}
		if aexists {return files.INVALID, aerr}
	}

	cur_fd := ancestor
	for i := seg_count - 1; i >= 0; i -= 1 {
		seg := segments[i]
		cseg := strings.clone_to_cstring(seg)
		mk_ok := posix.mkdirat(cur_fd, cseg, THEME_DIR_MODE) == .OK
		mk_err := posix.errno()
		delete(cseg)
		if !mk_ok && mk_err != .EEXIST {
			files.close(cur_fd)
			return files.INVALID, "cannot create theme directory"
		}
		next_fd := files.directory_child(cur_fd, seg)
		files.close(cur_fd)
		if next_fd < 0 {return files.INVALID, "cannot open theme directory"}
		if verr := theme_verify_dir(next_fd); verr != "" {
			files.close(next_fd)
			return files.INVALID, verr
		}
		cur_fd = next_fd
	}
	posix.fsync(cur_fd)
	return cur_fd, ""
}

@(private)
platform_load_theme :: proc(dir: string, initial: Theme) -> (Theme, string) {
	fd, exists, dir_err := theme_open_dir(dir)
	if !exists && dir_err == "directory missing" {return initial, ""}
	if dir_err != "" {return theme_default(), dir_err}
	defer files.close(fd)

	st: posix.stat_t
	if posix.fstatat(fd, THEME_FILE_C, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		if posix.errno() == .ENOENT {return initial, ""}
		return theme_default(), "cannot inspect theme file"
	}
	if !posix.S_ISREG(st.st_mode) {return theme_default(), "theme path is not a regular file"}

	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	data: []byte
	read_err: string
	{
		context.allocator = vm.arena_allocator(&scratch)
		data, read_err = files.read_leaf(fd, THEME_FILE, MAX_THEME_BYTES)
	}
	if read_err != "" {return theme_default(), "cannot read theme file"}
	return theme_decode(data)
}

@(private)
platform_save_theme :: proc(dir: string, data: []byte) -> string {
	fd, dir_err := theme_ensure_dir(dir)
	if dir_err != "" {return dir_err}
	defer files.close(fd)

	st: posix.stat_t
	if posix.fstatat(fd, THEME_FILE_C, &st, {.SYMLINK_NOFOLLOW}) == .OK {
		if !posix.S_ISREG(st.st_mode) {return "theme path is not a regular file"}
	} else if posix.errno() != .ENOENT {
		return "cannot inspect theme file"
	}

	if pub_err := files.publish_leaf(fd, THEME_FILE, data, true); pub_err != "" {
		return "cannot save theme file"
	}
	return ""
}
