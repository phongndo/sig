#+build darwin, linux
package files

import "core:sys/posix"

// Identity of the opened regular file, never a pathname stat. Include ctime
// so restoring mtime on an in-place write still invalidates an old decode.
Reader_Stamp :: struct {
	device:            posix.dev_t,
	inode:             posix.ino_t,
	size:              int,
	modified, changed: posix.timespec,
}

// Avoid matching on timestamps with only whole-second precision.
reusable_stamp :: proc(st: Reader_Stamp) -> bool {
	return(
		st.inode != 0 &&
		st.changed != {} &&
		(st.modified.tv_nsec != 0 || st.changed.tv_nsec != 0) \
	)
}

reader_stamp :: proc(r: ^Reader) -> (Reader_Stamp, bool) {
	st: posix.stat_t
	if r == nil ||
	   r.size <= 0 ||
	   posix.fstat(r.fd, &st) != .OK ||
	   int(st.st_size) != r.size ||
	   !posix.S_ISREG(st.st_mode) {return {}, false}
	return {st.st_dev, st.st_ino, r.size, st.st_mtim, st.st_ctim}, true
}
