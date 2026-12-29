package fixture_entry

import "core:sys/posix"

// The dummy-video worker also exercises Linux run-loop callbacks on
// Apple silicon. One byte in a private pipe is the only descriptor event.
Pipe :: struct {
	fd:     i32,
	active: bool,
}
open_pipe :: proc "contextless" () -> Pipe {
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		fds: [2]posix.FD
		if posix.pipe(&fds) != .OK {return {}}
		defer posix.close(fds[1])
		marker: byte = 31
		if posix.write(fds[1], &marker, 1) != 1 {posix.close(fds[0]); return {}}
		return {i32(fds[0]), true}
	} else {return {fd = i32(posix.FD(-1))}}
}
consume_pipe :: proc "contextless" (pipe: ^Pipe, fd: i32) -> bool {
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		if !pipe.active || pipe.fd != fd {return false}
		pipe.active = false
		defer posix.close(posix.FD(fd))
		marker: byte
		return posix.read(posix.FD(fd), &marker, 1) == 1 && marker == 31
	} else {return false}
}
