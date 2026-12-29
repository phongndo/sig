#+build darwin, linux

package monitor

import "core:sys/posix"

// shm_open creates a name that persists until shm_unlink.
@(private)
Name_Lease :: struct {}

@(private)
object_name :: proc(m: ^Mapping) -> [32]byte {
	buf: [32]byte
	buf[0] = '/'
	copy(buf[1:], name(m))
	return buf
}

@(private)
map_page :: proc(m: ^Mapping) -> ^Page {
	buf := object_name(m)
	key := cstring(&buf[0])
	mode :: posix.mode_t{.IRUSR, .IWUSR}
	flags := posix.O_Flags{.RDWR}
	if m.owner {flags += {.CREAT, .EXCL}}
	when ODIN_OS == .Darwin {
		fd := posix.shm_open(key, flags, i32(transmute(u16)mode))
	} else {
		fd := posix.shm_open(key, flags, mode)
	}
	if fd < 0 {return nil}
	defer posix.close(fd)
	if m.owner && posix.ftruncate(fd, size_of(Page)) != .OK {
		posix.shm_unlink(key)
		return nil
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || st.st_size < size_of(Page) || st.st_uid != posix.geteuid() {
		if m.owner {posix.shm_unlink(key)}
		return nil
	}
	addr := posix.mmap(nil, size_of(Page), {.READ, .WRITE}, {.SHARED}, fd, 0)
	if addr == posix.MAP_FAILED {
		if m.owner {posix.shm_unlink(key)}
		return nil
	}
	return (^Page)(addr)
}

@(private)
unlink_name :: proc(m: ^Mapping) -> bool {
	buf := object_name(m)
	return posix.shm_unlink(cstring(&buf[0])) == .OK
}

@(private)
unmap_page :: proc(m: ^Mapping) {
	unlink(m)
	posix.munmap(m.page, size_of(Page))
}
