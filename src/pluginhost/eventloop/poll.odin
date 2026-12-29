// Small, main-thread-only registration tables for Linux plug-in editors.
// Poll a snapshot once without blocking. A callback may unregister another
// entry, including one already marked ready, before it would be dispatched.
package eventloop

SUPPORTED :: ODIN_OS == .Linux || (ODIN_OS == .Darwin && #config(SIG_WINDOW_FIXTURE, false))
READ :: u32(1)
WRITE :: u32(2)
ERROR :: u32(4)

Watch :: struct {
	owner:        rawptr,
	fd:           i32,
	flags, ready: u32,
}
Watches :: [64]Watch

register :: proc "contextless" (items: ^Watches, owner: rawptr, fd: i32, flags: u32) -> bool {
	if fd < 0 || owner == nil || flags & ~(READ | WRITE | ERROR) != 0 {return false}
	free: ^Watch
	for &w in items {
		if w.owner == owner && w.fd == fd {return false}
		if w.owner == nil && free == nil {free = &w}
	}
	if free == nil {return false}
	free^ = {owner, fd, flags, 0}
	return true
}

when ODIN_OS == .Windows {
	poll :: proc(items: ^Watches) {}
}
