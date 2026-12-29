#+build darwin, linux

// Descriptor-relative POSIX file and directory primitives. Writers hold one
// stable directory inode across reads, streaming temp writes and atomic
// publication without re-resolving paths or trusting symlinked final entries.
package files

import "core:crypto"
import "core:fmt"
import "core:strings"
import "core:sys/posix"

Directory :: posix.FD
INVALID :: posix.FD(-1)

when ODIN_OS == .Darwin {
	foreign import libc "system:System"
} else {
	foreign import libc "system:c"
}
foreign libc {
	flock :: proc(fd: posix.FD, operation: i32) -> i32 ---
}

Writer :: struct {
	dir:      Directory,
	owns_dir: bool,
	fd:       posix.FD,
	has_fd:   bool,
	tmp:      [28]byte,
	has_tmp:  bool,
	leaf:     cstring,
}

close :: proc(fd: Directory) {
	if fd >= 0 {
		posix.close(fd)
	}
}

clean_dir :: proc(path: string) -> string {
	s := path
	for {
		for len(s) > 1 && s[len(s) - 1] == '/' {
			s = s[:len(s) - 1]
		}
		if len(s) >= 2 && s[len(s) - 2] == '/' && s[len(s) - 1] == '.' {
			s = s[:len(s) - 2]
			if s == "" {
				return "/"
			}
			continue
		}
		return s
	}
}

real_dir :: proc(path: string) -> bool {
	clean := clean_dir(path)
	if clean == "" || strings.contains(clean, "\x00") {
		return false
	}
	cpath := strings.clone_to_cstring(clean)
	defer delete(cpath)
	st: posix.stat_t
	return posix.lstat(cpath, &st) == .OK && posix.S_ISDIR(st.st_mode)
}

open_dir :: proc(path: string) -> (Directory, string) {
	clean := clean_dir(path)
	if clean == "" || strings.contains(clean, "\x00") {
		return INVALID, "invalid directory path"
	}
	cpath := strings.clone_to_cstring(clean)
	defer delete(cpath)
	for {
		fd := posix.open(cpath, {.CLOEXEC, .DIRECTORY, .NOFOLLOW})
		if fd >= 0 {
			return fd, ""
		}
		#partial switch posix.errno() {
		case .EINTR:
			continue
		case .ELOOP:
			return INVALID, "directory is symlinked"
		case .ENOENT:
			return INVALID, "directory missing"
		case .ENOTDIR:
			return INVALID, "path is not a directory"
		case .EACCES, .EPERM:
			return INVALID, "cannot access directory"
		case:
			return INVALID, "cannot open directory"
		}
	}
}

acquire :: proc(root: string) -> (Directory, string) {
	fd, err := open_dir(root)
	if err != "" {
		return INVALID, err
	}
	LOCK_EX_NB :: 2 | 4
	for {
		if flock(fd, LOCK_EX_NB) == 0 {
			return fd, ""
		}
		code := posix.errno()
		if code == .EINTR {
			continue
		}
		close(fd)
		if code == .EWOULDBLOCK || code == .EAGAIN {
			return INVALID, "busy"
		}
		return INVALID, "cannot lock directory"
	}
}

directory_child :: proc(parent: Directory, leaf: string) -> Directory {
	if parent < 0 || !plain_leaf(leaf) {
		return INVALID
	}
	cleaf := strings.clone_to_cstring(leaf)
	defer delete(cleaf)
	for {
		fd := posix.openat(parent, cleaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if fd >= 0 {
			return fd
		}
		if posix.errno() != .EINTR {
			return INVALID
		}
	}
}

subdir :: proc(root, child: string) -> Directory {
	parent, err := open_dir(root)
	if err != "" {
		return INVALID
	}
	defer close(parent)
	return directory_child(parent, child)
}

matches :: proc(fd: Directory, path: string) -> bool {
	if fd < 0 {
		return false
	}
	clean := clean_dir(path)
	if clean == "" || strings.contains(clean, "\x00") {
		return false
	}
	a, b: posix.stat_t
	if posix.fstat(fd, &a) != .OK || !posix.S_ISDIR(a.st_mode) {
		return false
	}
	cpath := strings.clone_to_cstring(clean)
	defer delete(cpath)
	if posix.lstat(cpath, &b) != .OK || !posix.S_ISDIR(b.st_mode) {
		return false
	}
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

// A bounded regular file, pinned across format checks and incremental reads.
// Close once, and do not share a reader between concurrent callers.
Reader :: struct {
	fd:   posix.FD,
	size: int,
}

open_reader :: proc(path: string, limit: int) -> (Reader, string) {
	return open_reader_at(posix.AT_FDCWD, path, limit)
}

open_leaf_reader :: proc(dir: Directory, leaf: string, limit: int) -> (Reader, string) {
	if dir < 0 {return {}, "invalid directory descriptor"}
	if !plain_leaf(leaf) {return {}, "invalid file name"}
	return open_reader_at(dir, leaf, limit)
}

@(private)
open_reader_at :: proc(dir: Directory, path: string, limit: int) -> (Reader, string) {
	if path == "" || strings.contains(path, "\x00") || limit < 1 {
		return {}, "invalid path"
	}
	cpath := strings.clone_to_cstring(path)
	defer delete(cpath)
	fd: posix.FD = INVALID
	for {
		fd = posix.openat(dir, cpath, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if fd >= 0 {
			break
		}
		if posix.errno() != .EINTR {
			return {}, fmt.aprintf("cannot open %s", path)
		}
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK ||
	   !posix.S_ISREG(st.st_mode) ||
	   st.st_size <= 0 ||
	   int(st.st_size) > limit {
		posix.close(fd)
		return {}, fmt.aprintf("expected a regular file of 1..%d bytes: %s", limit, path)
	}
	return Reader{fd, int(st.st_size)}, ""
}

close_reader :: proc(r: ^Reader) {
	if r.size > 0 {posix.close(r.fd)}
	r^ = {}
}

read_exact :: proc(r: ^Reader, offset: int, data: []byte) -> bool {
	if r.size <= 0 || offset < 0 || offset > r.size - len(data) {return false}
	for i := 0; i < len(data); {
		left := len(data) - i
		n := posix.pread(r.fd, raw_data(data[i:]), uint(left), posix.off_t(offset + i))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		i += int(n)
	}
	return true
}

@(private)
read_all :: proc(r: ^Reader, allocator := context.allocator) -> ([]byte, string) {
	defer close_reader(r)
	data := make([]byte, r.size, allocator)
	if !read_exact(r, 0, data) {
		delete(data, allocator)
		return nil, "short file read"
	}
	return data, ""
}

read :: proc(path: string, limit: int) -> ([]byte, string) {
	r, err := open_reader(path, limit)
	if err != "" {return nil, err}
	return read_all(&r)
}

read_child :: proc(dir, name: string, limit: int) -> ([]byte, string) {
	if !plain_leaf(name) {
		return nil, "invalid asset name"
	}
	fd, err := open_dir(dir)
	if err != "" {
		return nil, err
	}
	defer close(fd)
	return read_leaf(fd, name, limit)
}

read_leaf :: proc(
	dir: Directory,
	leaf: string,
	limit: int,
	allocator := context.allocator,
) -> (
	[]byte,
	string,
) {
	r, err := open_leaf_reader(dir, leaf, limit)
	if err != "" {return nil, err}
	return read_all(&r, allocator)
}

begin :: proc(path: string, dir: Directory = INVALID, readable := false) -> (Writer, string) {
	w := Writer {
		dir = INVALID,
		fd  = INVALID,
	}
	leaf := path
	if dir == INVALID {
		if path == "" || strings.contains(path, "\x00") {
			return w, "invalid path"
		}
		parent: string
		parent, leaf = split_parent_leaf(path)
		if !plain_leaf(leaf) {
			return w, "invalid file name"
		}
		opened, err := open_dir(parent)
		if err != "" {
			return w, err
		}
		w.dir = opened
		w.owns_dir = true
	} else {
		if dir < 0 {
			return w, "invalid directory descriptor"
		}
		if !plain_leaf(leaf) {
			return w, "invalid file name"
		}
		w.dir = dir
	}

	fd, ok := create_temp_at(w.dir, &w.tmp, readable)
	if !ok {
		discard(&w)
		return Writer{dir = INVALID, fd = INVALID}, "cannot create temporary file"
	}
	w.fd = fd
	w.has_fd = true
	w.has_tmp = true
	w.leaf = strings.clone_to_cstring(leaf)
	return w, ""
}

// Patch a streaming file's header before commit. Leaves the file length intact.
rewind_writer :: proc(w: ^Writer) -> bool {
	if w == nil || !w.has_fd || w.fd < 0 {return false}
	for {
		if posix.lseek(w.fd, 0, .SET) == 0 {return true}
		if posix.errno() != .EINTR {return false}
	}
}

write :: proc(w: ^Writer, data: []byte) -> bool {
	if w == nil || !w.has_fd || w.fd < 0 {
		return false
	}
	for written := 0; written < len(data); {
		left := len(data) - written
		n := posix.write(w.fd, raw_data(data[written:]), uint(left))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false
		}
		if n == 0 {
			return false
		}
		written += int(n)
	}
	return true
}

commit :: proc(w: ^Writer, replace := false) -> string {
	if w == nil || !w.has_fd || !w.has_tmp || w.dir < 0 || w.fd < 0 || w.leaf == nil {
		return "writer not open"
	}
	defer discard(w)

	synced := sync_fd(w.fd)
	closed := posix.close(w.fd) == .OK
	w.fd = INVALID
	w.has_fd = false
	if !synced || !closed {
		return "incomplete write"
	}

	tmp := cstring(raw_data(w.tmp[:]))
	if replace {
		if posix.renameat(w.dir, tmp, w.dir, w.leaf) != .OK {
			return "cannot replace file"
		}
		w.has_tmp = false
	} else {
		if posix.linkat(w.dir, tmp, w.dir, w.leaf, {}) != .OK {
			return "file exists or cannot publish file"
		}
		posix.unlinkat(w.dir, tmp, {})
		w.has_tmp = false
	}

	// The name is already committed. Best effort on filesystems that do
	// not support directory fsync. Never report a post-commit rollback.
	posix.fsync(w.dir)
	return ""
}

discard :: proc(w: ^Writer) {
	if w == nil {
		return
	}
	if w.has_fd {
		if w.fd >= 0 {
			posix.close(w.fd)
		}
		w.fd = INVALID
		w.has_fd = false
	}
	if w.has_tmp {
		if w.dir >= 0 {
			posix.unlinkat(w.dir, cstring(raw_data(w.tmp[:])), {})
		}
		w.has_tmp = false
	}
	if w.owns_dir {
		close(w.dir)
		w.dir = INVALID
		w.owns_dir = false
	}
	if w.leaf != nil {
		delete(w.leaf)
		w.leaf = nil
	}
}

publish :: proc(path: string, data: []byte, replace := false) -> string {
	w, err := begin(path)
	if err != "" {
		return err
	}
	defer discard(&w)
	if !write(&w, data) {
		return "incomplete write"
	}
	return commit(&w, replace)
}

publish_leaf :: proc(dir: Directory, leaf: string, data: []byte, replace := false) -> string {
	if dir < 0 {
		return "invalid directory descriptor"
	}
	w, err := begin(leaf, dir)
	if err != "" {
		return err
	}
	defer discard(&w)
	if !write(&w, data) {
		return "incomplete write"
	}
	return commit(&w, replace)
}

remove_leaf :: proc(dir: Directory, leaf: string) {
	if dir < 0 || !plain_leaf(leaf) {
		return
	}
	cleaf := strings.clone_to_cstring(leaf)
	defer delete(cleaf)
	posix.unlinkat(dir, cleaf, {})
}

@(private = "file")
plain_leaf :: proc(name: string) -> bool {
	return name != "" && name != "." && name != ".." && !strings.contains_any(name, "/\\\x00")
}

@(private = "file")
split_parent_leaf :: proc(path: string) -> (string, string) {
	i := strings.last_index_byte(path, '/')
	if i < 0 {
		return ".", path
	}
	if i == 0 {
		return "/", path[1:]
	}
	return path[:i], path[i + 1:]
}

@(private = "file")
create_temp_at :: proc(dir: Directory, buf: ^[28]byte, readable: bool) -> (posix.FD, bool) {
	PREFIX :: ".sig-write-"
	hex := "0123456789abcdef"
	MODE :: posix.mode_t{.IRUSR, .IWUSR}
	flags := posix.O_Flags{.CREAT, .EXCL, .CLOEXEC, .NOFOLLOW}
	if readable {flags += {.RDWR}} else {flags += {.WRONLY}}

	copy(buf[:len(PREFIX)], PREFIX)
	buf[len(buf) - 1] = 0
	for _ in 0 ..< 64 {
		raw: [8]byte
		crypto.rand_bytes(raw[:])
		for b, i in raw {
			buf[len(PREFIX) + 2 * i] = hex[b >> 4]
			buf[len(PREFIX) + 2 * i + 1] = hex[b & 0xf]
		}
		fd := posix.openat(dir, cstring(raw_data(buf[:])), flags, MODE)
		if fd >= 0 {
			return fd, true
		}
		code := posix.errno()
		if code != .EEXIST && code != .EINTR {
			return INVALID, false
		}
	}
	return INVALID, false
}

@(private = "file")
sync_fd :: proc(fd: posix.FD) -> bool {
	for {
		if posix.fsync(fd) == .OK {
			return true
		}
		if posix.errno() != .EINTR {
			return false
		}
	}
}
