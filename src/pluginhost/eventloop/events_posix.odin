#+build darwin, linux
package eventloop

import "core:sys/posix"

poll :: proc(items: ^Watches) {
	fds: [len(Watches)]posix.pollfd
	indices: [len(Watches)]int
	n := 0
	for &w, i in items {
		w.ready = 0
		if w.owner == nil {continue}
		indices[n] = i
		fds[n].fd = posix.FD(w.fd)
		if w.flags & READ != 0 {fds[n].events += {.IN}}
		if w.flags & WRITE != 0 {fds[n].events += {.OUT}}
		n += 1
	}
	if n == 0 || posix.poll(&fds[0], posix.nfds_t(n), 0) <= 0 {return}
	for f, i in fds[:n] {
		w := &items[indices[i]]
		if .IN in f.revents {w.ready |= READ}
		if .OUT in f.revents {w.ready |= WRITE}
		if .ERR in f.revents || .HUP in f.revents || .NVAL in f.revents {w.ready |= ERROR}
		w.ready &= w.flags
	}
}
