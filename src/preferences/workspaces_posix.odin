#+build darwin, linux
package preferences

import "../files"
import "../workspace"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"

@(private = "file")
USER_DIR_MODE :: posix.mode_t{.IRUSR, .IWUSR, .IXUSR}
@(private = "file")
UNSAFE_WRITE_BITS :: posix.mode_t{.IWGRP, .IWOTH}

@(private)
platform_root :: proc() -> string {
	sig_home, _ := os.lookup_env("SIG_CONFIG_HOME", context.allocator)
	defer delete(sig_home)
	xdg_home, _ := os.lookup_env("XDG_CONFIG_HOME", context.allocator)
	defer delete(xdg_home)
	home, _ := os.lookup_env("HOME", context.allocator)
	defer delete(home)
	return resolve_posix_root(sig_home, xdg_home, home)
}

@(private = "file")
verify_user_dir :: proc(fd: files.Directory) -> string {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISDIR(st.st_mode) {
		return "path is not a directory"
	}
	if st.st_uid != posix.getuid() {
		return "directory is not owned by current user"
	}
	if (st.st_mode & UNSAFE_WRITE_BITS) != {} {
		return "directory must not be group or world writable"
	}
	return ""
}

@(private = "file")
open_existing_dir :: proc(dir: string) -> (files.Directory, bool, string) {
	clean, ok := valid_posix_abs_dir(dir)
	if !ok {return files.INVALID, false, "invalid workspace directory path"}
	cpath := strings.clone_to_cstring(clean)
	defer delete(cpath)
	for {
		fd := posix.open(cpath, {.CLOEXEC, .DIRECTORY, .NOFOLLOW})
		if fd >= 0 {
			if err := verify_user_dir(fd); err != "" {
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

@(private = "file")
ensure_user_dir :: proc(dir: string) -> (files.Directory, string) {
	clean, ok := valid_posix_abs_dir(dir)
	if !ok {return files.INVALID, "invalid workspace directory path"}

	fd, exists, err := open_existing_dir(clean)
	if err == "" {return fd, ""}
	if exists {return files.INVALID, err}

	segments: [64]string
	seg_count := 0
	cur := clean
	ancestor := files.INVALID
	for {
		slash := strings.last_index_byte(cur, '/')
		if slash <= 0 {return files.INVALID, "cannot create directory under root"}
		if seg_count >= len(segments) {return files.INVALID, "workspace directory path too deep"}
		segments[seg_count] = cur[slash + 1:]
		seg_count += 1
		cur = cur[:slash]

		afd, aexists, aerr := open_existing_dir(cur)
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
		mk_ok := posix.mkdirat(cur_fd, cseg, USER_DIR_MODE) == .OK
		mk_err := posix.errno()
		delete(cseg)
		if !mk_ok && mk_err != .EEXIST {
			files.close(cur_fd)
			return files.INVALID, "cannot create workspace directory"
		}
		next_fd := files.directory_child(cur_fd, seg)
		files.close(cur_fd)
		if next_fd < 0 {return files.INVALID, "cannot open workspace directory"}
		if verr := verify_user_dir(next_fd); verr != "" {
			files.close(next_fd)
			return files.INVALID, verr
		}
		cur_fd = next_fd
	}
	posix.fsync(cur_fd)
	return cur_fd, ""
}

@(private = "file")
scan_presets :: proc(
	fd: files.Directory,
	out: ^[MAX_PRESETS]Slug_Entry,
) -> (
	kept: int,
	total: int,
	err: string,
) {
	stream_fd := posix.openat(fd, ".", {.DIRECTORY, .CLOEXEC})
	if stream_fd < 0 {return 0, 0, "cannot read workspace directory"}
	dirp := posix.fdopendir(stream_fd)
	if dirp == nil {
		posix.close(stream_fd)
		return 0, 0, "cannot read workspace directory"
	}
	defer posix.closedir(dirp)

	scanned := 0
	for scanned < MAX_DIR_SCAN {
		entry := posix.readdir(dirp)
		if entry == nil {break}
		scanned += 1
		cname := cstring(raw_data(entry.d_name[:]))
		name := string(cname)
		if !strings.has_suffix(name, ".json") {continue}
		stem := name[:len(name) - len(".json")]
		if !valid_slug(stem) {continue}

		st: posix.stat_t
		if posix.fstatat(fd, cname, &st, {.SYMLINK_NOFOLLOW}) != .OK ||
		   !posix.S_ISREG(st.st_mode) {continue}

		total += 1
		insert_sorted_slug(out, &kept, stem)
	}
	return kept, total, ""
}

@(private)
platform_save :: proc(dir, leaf: string, cleaf: cstring, data: []byte) -> string {
	fd, dir_err := ensure_user_dir(dir)
	if dir_err != "" {return dir_err}
	defer files.close(fd)

	st: posix.stat_t
	exists := false
	if posix.fstatat(fd, cleaf, &st, {.SYMLINK_NOFOLLOW}) == .OK {
		if !posix.S_ISREG(st.st_mode) {return "preset path is not a regular file"}
		exists = true
	} else if posix.errno() != .ENOENT {
		return "cannot inspect preset path"
	}

	if !exists {
		entries: [MAX_PRESETS]Slug_Entry
		_, total, scan_err := scan_presets(fd, &entries)
		if scan_err != "" {return scan_err}
		if total >= MAX_PRESETS {return "workspace preset limit reached"}
	}

	if pub_err := files.publish_leaf(fd, leaf, data, replace = true); pub_err != "" {
		return "cannot save workspace preset"
	}
	return ""
}

@(private)
platform_load :: proc(dir, leaf: string) -> (workspace.Workspace, string) {
	empty := workspace.Workspace {
		root = workspace.NONE,
	}
	fd, _, dir_err := open_existing_dir(dir)
	if dir_err != "" {return empty, dir_err}
	defer files.close(fd)

	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	data: []byte
	read_err: string
	{
		context.allocator = vm.arena_allocator(&scratch)
		data, read_err = files.read_leaf(fd, leaf, workspace.MAX_PRESET_BYTES)
	}
	if read_err != "" {return empty, "cannot read workspace preset"}
	return workspace.decode(data)
}

@(private)
platform_list :: proc(dir: string) -> ([]string, string) {
	fd, exists, dir_err := open_existing_dir(dir)
	if !exists && dir_err == "directory missing" {return nil, ""}
	if dir_err != "" {return nil, dir_err}
	defer files.close(fd)

	entries: [MAX_PRESETS]Slug_Entry
	kept, _, scan_err := scan_presets(fd, &entries)
	if scan_err != "" {return nil, scan_err}
	if kept == 0 {return nil, ""}

	names := make([]string, kept)
	for i in 0 ..< kept {
		names[i] = strings.clone(slug_str(&entries[i]))
	}
	return names, ""
}

@(private)
platform_remove :: proc(dir, _leaf: string, cleaf: cstring) -> string {
	fd, _, dir_err := open_existing_dir(dir)
	if dir_err != "" {return dir_err}
	defer files.close(fd)

	st: posix.stat_t
	if posix.fstatat(fd, cleaf, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		if posix.errno() == .ENOENT {return "workspace preset not found"}
		return "cannot inspect workspace preset"
	}
	if !posix.S_ISREG(st.st_mode) {return "preset path is not a regular file"}
	if posix.unlinkat(fd, cleaf, {}) != .OK {return "cannot remove workspace preset"}
	posix.fsync(fd)
	return ""
}
