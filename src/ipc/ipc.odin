#+build darwin, linux

// Local Unix-domain stream session transport keyed by project root (dev, ino).
// Single opaque framed request-response per connection, max 8 KiB per message,
// peer UID verified on Darwin and Linux, strictly nonblocking on UI poll/reply.
package ipc

import "../files"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:time"

MAX_MESSAGE :: 8192
MAX_CLIENTS :: 16
DEFAULT_TIMEOUT :: 2 * time.Second
MAX_TIMEOUT :: 30 * time.Second

@(private = "file")
HEADER_SIZE :: 2
@(private = "file")
SOCKET_BUF_SIZE :: 16384
@(private = "file")
SLOW_PEER_TIMEOUT :: 500 * time.Millisecond
@(private = "file")
MAX_RECVS_PER_POLL :: 8
@(private = "file")
OWNER_DIR_MODE :: posix.mode_t{.IRUSR, .IWUSR, .IXUSR}
@(private = "file")
ALL_PERM_BITS :: posix.mode_t {
	.IRUSR,
	.IWUSR,
	.IXUSR,
	.IRGRP,
	.IWGRP,
	.IXGRP,
	.IROTH,
	.IWOTH,
	.IXOTH,
}
@(private = "file")
OTHER_PERM_BITS :: posix.mode_t{.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}

when ODIN_OS == .Darwin {
	foreign import libc "system:System"
	foreign libc {
		getpeereid :: proc(fd: posix.FD, euid: ^posix.uid_t, egid: ^posix.gid_t) -> c.int ---
	}
	@(private = "file")
	SO_NOSIGPIPE :: 0x1022
	@(private = "file")
	SEND_FLAGS :: posix.Msg_Flags{}
} else {
	#assert(ODIN_ARCH == .amd64 || ODIN_ARCH == .arm64)
	@(private = "file")
	SO_PEERCRED :: 17
	@(private = "file")
	Ucred :: struct {
		pid: posix.pid_t,
		uid: posix.uid_t,
		gid: posix.gid_t,
	}
	@(private = "file")
	SEND_FLAGS :: posix.Msg_Flags{.NOSIGNAL}
}

@(private = "file")
Slot :: struct {
	fd:       posix.FD,
	active:   bool,
	started:  time.Tick,
	got:      int,
	expected: int,
	buf:      [HEADER_SIZE + MAX_MESSAGE]byte,
}

Server :: struct {
	listen_fd:    posix.FD,
	lock_fd:      posix.FD,
	run_fd:       files.Directory,
	open:         bool,
	sock_leaf:    [64]byte,
	lock_leaf:    [64]byte,
	expected_uid: posix.uid_t,
	slots:        ^[MAX_CLIENTS]Slot,
	allocator:    mem.Allocator,
	next_slot:    int,
}

Request :: struct {
	fd:   posix.FD,
	open: bool,
}

@(private = "file")
Endpoint :: struct {
	run_fd:   files.Directory,
	addr:     posix.sockaddr_un,
	addr_len: posix.socklen_t,
	sock:     [64]byte,
	lock:     [64]byte,
}

listen :: proc(root: string) -> (Server, string) {
	s := Server {
		listen_fd = files.INVALID,
		lock_fd   = files.INVALID,
		run_fd    = files.INVALID,
	}
	ep, ep_err := open_endpoint(root, true)
	if ep_err != "" {return s, ep_err}
	defer if !s.open {files.close(ep.run_fd)}

	lock_cstr := cstring(raw_data(ep.lock[:]))
	sock_cstr := cstring(raw_data(ep.sock[:]))
	lock_fd, lock_err := lock_session(ep.run_fd, lock_cstr)
	if lock_err != "" {return s, lock_err}
	defer if !s.open {
		unlink_if_same_inode(lock_fd, ep.run_fd, lock_cstr)
		posix.close(lock_fd)
	}

	if err := prepare_socket_path(ep.run_fd, sock_cstr, &ep.addr, ep.addr_len); err != "" {
		return s, err
	}

	lfd, sock_err := open_socket()
	if sock_err != "" {return s, sock_err}
	bound := false
	defer if !s.open {
		posix.close(lfd)
		if bound {posix.unlinkat(ep.run_fd, sock_cstr, {})}
	}

	if posix.bind(lfd, (^posix.sockaddr)(&ep.addr), ep.addr_len) != .OK {
		return s, "cannot bind session socket"
	}
	bound = true
	if posix.fchmodat(ep.run_fd, sock_cstr, {.IRUSR, .IWUSR}, {}) != .OK {
		return s, "cannot restrict socket permissions"
	}
	if posix.listen(lfd, MAX_CLIENTS) != .OK {return s, "cannot listen on session socket"}

	slots, alloc_err := new([MAX_CLIENTS]Slot)
	if alloc_err != nil {return s, "cannot allocate client table"}
	for &slot in slots {slot.fd = files.INVALID}

	s.listen_fd = lfd
	s.lock_fd = lock_fd
	s.run_fd = ep.run_fd
	s.sock_leaf = ep.sock
	s.lock_leaf = ep.lock
	s.expected_uid = posix.geteuid()
	s.slots = slots
	s.allocator = context.allocator
	s.open = true
	return s, ""
}

close :: proc(s: ^Server) {
	if s == nil || !s.open {return}
	s.open = false
	if s.slots != nil {
		for &slot in s.slots {close_slot(&slot)}
		free(s.slots, s.allocator)
		s.slots = nil
	}
	if s.listen_fd >= 0 {
		posix.close(s.listen_fd)
		s.listen_fd = files.INVALID
	}
	// Unlink socket and own lockfile while still holding flock(lock_fd).
	if s.run_fd >= 0 {
		if s.sock_leaf[0] != 0 {
			posix.unlinkat(s.run_fd, cstring(raw_data(s.sock_leaf[:])), {})
			s.sock_leaf = {}
		}
		if s.lock_fd >= 0 && s.lock_leaf[0] != 0 {
			unlink_if_same_inode(s.lock_fd, s.run_fd, cstring(raw_data(s.lock_leaf[:])))
			s.lock_leaf = {}
		}
	}
	if s.lock_fd >= 0 {
		posix.close(s.lock_fd)
		s.lock_fd = files.INVALID
	}
	files.close(s.run_fd)
	s.run_fd = files.INVALID
}

discard_request :: proc(req: ^Request) {
	if req == nil || !req.open {return}
	if req.fd >= 0 {posix.close(req.fd)}
	req.fd = files.INVALID
	req.open = false
}

accept_request :: proc(s: ^Server, buf: []byte) -> (Request, int, string) {
	empty := Request {
		fd = files.INVALID,
	}
	if s == nil ||
	   !s.open ||
	   s.listen_fd < 0 ||
	   s.slots == nil {return empty, 0, "server not open"}

	now := time.tick_now()
	for &slot in s.slots {
		if slot.active && time.tick_diff(slot.started, now) > SLOW_PEER_TIMEOUT {close_slot(&slot)}
	}

	for _ in 0 ..< MAX_CLIENTS {
		cfd := accept_one(s.listen_fd)
		if cfd < 0 {break}
		slot: ^Slot
		for &cand in s.slots {
			if !cand.active {slot = &cand; break}
		}
		if slot == nil || !configure_socket(cfd) {
			posix.close(cfd)
			continue
		}
		uid, uid_ok := peer_uid(cfd)
		if !uid_ok || uid != s.expected_uid {
			posix.close(cfd)
			continue
		}
		slot^ = {
			fd      = cfd,
			active  = true,
			started = now,
		}
	}

	for k in 0 ..< MAX_CLIENTS {
		idx := (s.next_slot + k) % MAX_CLIENTS
		slot := &s.slots[idx]
		if !slot.active {continue}
		ready, err := drain_slot(slot)
		if err != "" {
			close_slot(slot)
			continue
		}
		if !ready {continue}
		n := slot.expected
		if len(buf) < n {
			close_slot(slot)
			return empty, 0, "buffer too small"
		}
		copy(buf[:n], slot.buf[HEADER_SIZE:HEADER_SIZE + n])
		req := Request {
			fd   = slot.fd,
			open = true,
		}
		slot.fd = files.INVALID
		slot.active = false
		slot.got = 0
		slot.expected = 0
		s.next_slot = (idx + 1) % MAX_CLIENTS
		return req, n, ""
	}
	return empty, 0, ""
}

// Strictly nonblocking: never polls or sleeps on the UI thread.
respond :: proc(s: ^Server, req: ^Request, data: []byte) -> string {
	if req == nil || !req.open || req.fd < 0 {return "invalid request"}
	defer discard_request(req)
	if s == nil || !s.open {return "server not open"}
	if len(data) > MAX_MESSAGE {return "message exceeds 8192 bytes"}

	frame: [HEADER_SIZE + MAX_MESSAGE]byte
	frame[0] = byte(len(data) >> 8)
	frame[1] = byte(len(data) & 0xff)
	copy(frame[HEADER_SIZE:], data)
	total := HEADER_SIZE + len(data)
	for sent := 0; sent < total; {
		left := total - sent
		n := posix.send(req.fd, raw_data(frame[sent:]), uint(left), SEND_FLAGS)
		if n > 0 {sent += int(n); continue}
		if n == 0 {return "connection closed"}
		code := posix.errno()
		if code == .EINTR {continue}
		if code == .EAGAIN || code == .EWOULDBLOCK {return "peer not ready"}
		if code == .EPIPE || code == .ECONNRESET {return "connection closed"}
		return "send failed"
	}
	return ""
}

call :: proc(root: string, data: []byte) -> ([]byte, string) {
	return call_timeout(root, data, DEFAULT_TIMEOUT)
}

call_timeout :: proc(root: string, data: []byte, timeout: time.Duration) -> ([]byte, string) {
	if len(data) < 1 || len(data) > MAX_MESSAGE {return nil, "message must be 1..8192 bytes"}
	if timeout <= 0 || timeout > MAX_TIMEOUT {return nil, "invalid timeout"}

	ep, ep_err := open_endpoint(root, false)
	if ep_err != "" {return nil, ep_err}
	defer files.close(ep.run_fd)

	st: posix.stat_t
	if posix.fstatat(ep.run_fd, cstring(raw_data(ep.sock[:])), &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return nil,
			"no active session" if posix.errno() == .ENOENT else "cannot inspect session socket"
	}
	if !posix.S_ISSOCK(st.st_mode) {return nil, "invalid session socket"}
	euid := posix.geteuid()
	if st.st_uid != euid {return nil, "session owned by another user"}

	fd, sock_err := open_socket()
	if sock_err != "" {return nil, sock_err}
	defer posix.close(fd)

	deadline := time.tick_add(time.tick_now(), timeout)
	if err := connect_deadline(fd, &ep.addr, ep.addr_len, deadline); err != "" {return nil, err}
	uid, uid_ok := peer_uid(fd)
	if !uid_ok || uid != euid {return nil, "peer uid mismatch"}

	frame: [HEADER_SIZE + MAX_MESSAGE]byte
	frame[0] = byte(len(data) >> 8)
	frame[1] = byte(len(data) & 0xff)
	copy(frame[HEADER_SIZE:], data)
	if err := send_all(fd, frame[:HEADER_SIZE + len(data)], deadline); err != "" {return nil, err}

	hdr: [HEADER_SIZE]byte
	if err := recv_exact(fd, hdr[:], deadline); err != "" {return nil, err}
	resp_len := int(hdr[0]) << 8 | int(hdr[1])
	if resp_len > MAX_MESSAGE {return nil, "invalid response size"}
	out := make([]byte, resp_len)
	if resp_len > 0 {
		if err := recv_exact(fd, out, deadline); err != "" {
			delete(out)
			return nil, err
		}
	}
	return out, ""
}

@(private = "file")
open_endpoint :: proc(root: string, create: bool) -> (Endpoint, string) {
	ep := Endpoint {
		run_fd = files.INVALID,
	}
	dir, dir_err := files.open_dir(root)
	if dir_err != "" {return ep, dir_err}
	defer files.close(dir)
	st: posix.stat_t
	if posix.fstat(dir, &st) != .OK || !posix.S_ISDIR(st.st_mode) {
		return ep, "cannot stat project directory"
	}
	when ODIN_OS == .Darwin {
		dev := u64(u32(st.st_dev))
	} else {
		dev := u64(st.st_dev)
	}
	ino := u64(st.st_ino)

	run_buf: [96]byte
	run_fd, run_dir, run_err := open_run_dir(&run_buf, create)
	if run_err != "" {return ep, run_err}

	sock_s := fmt.bprintf(ep.sock[:len(ep.sock) - 1], "%x-%x.s", dev, ino)
	ep.sock[len(sock_s)] = 0
	lock_s := fmt.bprintf(ep.lock[:len(ep.lock) - 1], "%x-%x.l", dev, ino)
	ep.lock[len(lock_s)] = 0

	need := len(run_dir) + 1 + len(sock_s)
	if need >= len(ep.addr.sun_path) {
		files.close(run_fd)
		return Endpoint{run_fd = files.INVALID}, "socket path exceeds unix limit"
	}
	ep.addr.sun_family = .UNIX
	dst := ([^]byte)(raw_data(ep.addr.sun_path[:]))
	copy(dst[:len(run_dir)], run_dir)
	dst[len(run_dir)] = '/'
	copy(dst[len(run_dir) + 1:need], sock_s)
	dst[need] = 0
	ep.addr_len = posix.socklen_t(int(offset_of(posix.sockaddr_un, sun_path)) + need + 1)
	when ODIN_OS == .Darwin {
		ep.addr.sun_len = u8(ep.addr_len)
	}
	ep.run_fd = run_fd
	return ep, ""
}

@(private = "file")
open_run_dir :: proc(buf: ^[96]byte, create: bool) -> (files.Directory, string, string) {
	uid := posix.geteuid()
	base := runtime_base(uid)
	path := fmt.bprintf(buf[:len(buf) - 1], "%s/sig-%d", base, u64(uid))
	buf[len(path)] = 0
	cpath := cstring(raw_data(buf[:]))

	if create {
		for {
			if posix.mkdir(cpath, OWNER_DIR_MODE) == .OK {break}
			code := posix.errno()
			if code == .EINTR {continue}
			if code == .EEXIST {break}
			return files.INVALID, "", "cannot create ipc runtime directory"
		}
	}

	fd: posix.FD = files.INVALID
	for {
		fd = posix.open(cpath, {.CLOEXEC, .DIRECTORY, .NOFOLLOW})
		if fd >= 0 {break}
		code := posix.errno()
		if code == .EINTR {continue}
		if !create && code == .ENOENT {return files.INVALID, "", "no active session"}
		return files.INVALID, "", "cannot open ipc runtime directory"
	}

	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK ||
	   !posix.S_ISDIR(st.st_mode) ||
	   st.st_uid != uid ||
	   (st.st_mode & ALL_PERM_BITS) != OWNER_DIR_MODE {
		files.close(fd)
		return files.INVALID, "", "insecure ipc runtime directory"
	}
	return fd, path, ""
}

@(private = "file")
runtime_base :: proc(uid: posix.uid_t) -> string {
	when ODIN_OS == .Darwin {
		_ = uid
		return "/private/tmp"
	} else {
		raw := posix.getenv("XDG_RUNTIME_DIR")
		if raw != nil {
			s := files.clean_dir(string(raw))
			if len(s) > 1 && len(s) <= 48 && s[0] == '/' {
				fd, err := files.open_dir(s)
				if err == "" {
					defer files.close(fd)
					st: posix.stat_t
					if posix.fstat(fd, &st) == .OK &&
					   posix.S_ISDIR(st.st_mode) &&
					   st.st_uid == uid &&
					   (st.st_mode & ALL_PERM_BITS) == OWNER_DIR_MODE {
						return s
					}
				}
			}
		}
		return "/tmp"
	}
}

@(private = "file")
same_inode :: proc(fd: posix.FD, dir: files.Directory, leaf: cstring) -> bool {
	a, b: posix.stat_t
	return(
		posix.fstat(fd, &a) == .OK &&
		posix.fstatat(dir, leaf, &b, {.SYMLINK_NOFOLLOW}) == .OK &&
		a.st_dev == b.st_dev &&
		a.st_ino == b.st_ino \
	)
}

@(private = "file")
unlink_if_same_inode :: proc(fd: posix.FD, dir: files.Directory, leaf: cstring) {
	if same_inode(fd, dir, leaf) {
		posix.unlinkat(dir, leaf, {})
	}
}

@(private = "file")
lock_session :: proc(run_fd: files.Directory, lock_leaf: cstring) -> (posix.FD, string) {
	uid := posix.geteuid()
	LOCK_EX_NB :: 2 | 4
	for _ in 0 ..< 8 {
		fd: posix.FD = files.INVALID
		for {
			fd = posix.openat(
				run_fd,
				lock_leaf,
				{.RDWR, .CREAT, .CLOEXEC, .NOFOLLOW},
				{.IRUSR, .IWUSR},
			)
			if fd >= 0 {break}
			if posix.errno() != .EINTR {return files.INVALID, "cannot open session lock"}
		}
		st: posix.stat_t
		if posix.fstat(fd, &st) != .OK ||
		   !posix.S_ISREG(st.st_mode) ||
		   st.st_uid != uid ||
		   (st.st_mode & OTHER_PERM_BITS) != {} {
			posix.close(fd)
			return files.INVALID, "invalid session lock"
		}
		locked := false
		for {
			if files.flock(fd, LOCK_EX_NB) == 0 {locked = true; break}
			code := posix.errno()
			if code == .EINTR {continue}
			posix.close(fd)
			if code == .EWOULDBLOCK ||
			   code == .EAGAIN {return files.INVALID, "session already active"}
			return files.INVALID, "cannot lock session"
		}
		// Re-verify the locked fd is still the linked lockfile (guards against close-time unlink).
		if locked && same_inode(fd, run_fd, lock_leaf) {return fd, ""}
		posix.close(fd)
	}
	return files.INVALID, "cannot lock session"
}

@(private = "file")
prepare_socket_path :: proc(
	run_fd: files.Directory,
	sock_leaf: cstring,
	addr: ^posix.sockaddr_un,
	addr_len: posix.socklen_t,
) -> string {
	st: posix.stat_t
	if posix.fstatat(run_fd, sock_leaf, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return "" if posix.errno() == .ENOENT else "cannot inspect existing socket path"
	}
	if !posix.S_ISSOCK(st.st_mode) || st.st_uid != posix.geteuid() {
		return "unexpected non-socket at session path"
	}
	if socket_is_live(addr, addr_len) {return "session already active"}
	if posix.unlinkat(run_fd, sock_leaf, {}) != .OK && posix.errno() != .ENOENT {
		return "cannot remove stale session socket"
	}
	return ""
}

@(private = "file")
socket_is_live :: proc(addr: ^posix.sockaddr_un, addr_len: posix.socklen_t) -> bool {
	fd, err := open_socket()
	if err != "" {return true}
	defer posix.close(fd)
	for {
		if posix.connect(fd, (^posix.sockaddr)(addr), addr_len) == .OK {return true}
		code := posix.errno()
		if code == .EINTR {continue}
		return code != .ECONNREFUSED && code != .ENOENT
	}
}

@(private = "file")
open_socket :: proc() -> (posix.FD, string) {
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 {return files.INVALID, "cannot create unix socket"}
	if !configure_socket(fd) {
		posix.close(fd)
		return files.INVALID, "cannot configure unix socket"
	}
	return fd, ""
}

@(private = "file")
configure_socket :: proc(fd: posix.FD) -> bool {
	fd_flags := posix.fcntl(fd, .GETFD)
	if fd_flags < 0 ||
	   posix.fcntl(fd, .SETFD, c.int(fd_flags | posix.FD_CLOEXEC)) < 0 {return false}
	fl := posix.fcntl(fd, .GETFL)
	if fl < 0 || posix.fcntl(fd, .SETFL, c.int(fl | posix.O_NONBLOCK)) < 0 {return false}
	when ODIN_OS == .Darwin {
		one: c.int = 1
		if posix.setsockopt(
			   fd,
			   posix.SOL_SOCKET,
			   posix.Sock_Option(SO_NOSIGPIPE),
			   &one,
			   size_of(one),
		   ) !=
		   .OK {return false}
	}
	buf_size: c.int = SOCKET_BUF_SIZE
	posix.setsockopt(fd, posix.SOL_SOCKET, .SNDBUF, &buf_size, size_of(buf_size))
	posix.setsockopt(fd, posix.SOL_SOCKET, .RCVBUF, &buf_size, size_of(buf_size))
	return true
}

@(private = "file")
peer_uid :: proc(fd: posix.FD) -> (posix.uid_t, bool) {
	when ODIN_OS == .Darwin {
		euid: posix.uid_t
		egid: posix.gid_t
		ok := getpeereid(fd, &euid, &egid) == 0
		return euid, ok
	} else {
		cred: Ucred
		n: posix.socklen_t = size_of(cred)
		ok :=
			posix.getsockopt(fd, posix.SOL_SOCKET, posix.Sock_Option(SO_PEERCRED), &cred, &n) ==
				.OK &&
			n == size_of(cred)
		return cred.uid, ok
	}
}

@(private = "file")
accept_one :: proc(listen_fd: posix.FD) -> posix.FD {
	for _ in 0 ..< 16 {
		fd := posix.accept(listen_fd, nil, nil)
		if fd >= 0 {return fd}
		code := posix.errno()
		if code == .EINTR || code == .ECONNABORTED {continue}
		return files.INVALID
	}
	return files.INVALID
}

@(private = "file")
close_slot :: proc(slot: ^Slot) {
	if slot.fd >= 0 {
		posix.close(slot.fd)
		slot.fd = files.INVALID
	}
	slot.active = false
	slot.got = 0
	slot.expected = 0
}

@(private = "file")
drain_slot :: proc(slot: ^Slot) -> (bool, string) {
	for _ in 0 ..< MAX_RECVS_PER_POLL {
		if slot.expected > 0 && slot.got == HEADER_SIZE + slot.expected {return true, ""}
		avail := len(slot.buf) - slot.got
		if avail <= 0 {return false, "oversized message"}
		n := posix.recv(slot.fd, raw_data(slot.buf[slot.got:]), uint(avail), {})
		if n > 0 {
			slot.got += int(n)
			if slot.expected == 0 && slot.got >= HEADER_SIZE {
				msg_len := int(slot.buf[0]) << 8 | int(slot.buf[1])
				if msg_len < 1 || msg_len > MAX_MESSAGE {return false, "invalid message length"}
				slot.expected = msg_len
			}
			if slot.expected > 0 {
				if slot.got > HEADER_SIZE + slot.expected {return false, "trailing request bytes"}
				if slot.got == HEADER_SIZE + slot.expected {return true, ""}
			}
			continue
		}
		if n == 0 {return false, "peer closed"}
		code := posix.errno()
		if code == .EINTR {continue}
		if code == .EAGAIN || code == .EWOULDBLOCK {return false, ""}
		return false, "recv error"
	}
	return false, ""
}

@(private = "file")
wait_ready :: proc(fd: posix.FD, events: posix.Poll_Event, deadline: time.Tick) -> string {
	for {
		rem := time.tick_diff(time.tick_now(), deadline)
		if rem <= 0 {return "ipc timeout"}
		ms := clamp(int(time.duration_milliseconds(rem)), 1, 60_000)
		pfd := posix.pollfd {
			fd     = fd,
			events = events,
		}
		rc := posix.poll(&pfd, 1, c.int(ms))
		if rc > 0 {
			if .NVAL in pfd.revents {return "invalid socket"}
			return ""
		}
		if rc == 0 {continue}
		if posix.errno() == .EINTR {continue}
		return "poll failed"
	}
}

@(private = "file")
connect_deadline :: proc(
	fd: posix.FD,
	addr: ^posix.sockaddr_un,
	addr_len: posix.socklen_t,
	deadline: time.Tick,
) -> string {
	for {
		if posix.connect(fd, (^posix.sockaddr)(addr), addr_len) == .OK {return ""}
		code := posix.errno()
		if code == .EINTR {continue}
		if code == .ENOENT || code == .ECONNREFUSED {return "no active session"}
		if code == .EINPROGRESS || code == .EAGAIN || code == .EWOULDBLOCK {
			if err := wait_ready(fd, {.OUT}, deadline); err != "" {return err}
			so_err: c.int
			n: posix.socklen_t = size_of(so_err)
			if posix.getsockopt(fd, posix.SOL_SOCKET, .ERROR, &so_err, &n) != .OK {
				return "cannot check connection status"
			}
			if so_err == 0 {return ""}
			if posix.Errno(so_err) == .ECONNREFUSED || posix.Errno(so_err) == .ENOENT {
				return "no active session"
			}
			return "cannot connect to session"
		}
		return "cannot connect to session"
	}
}

@(private = "file")
send_all :: proc(fd: posix.FD, data: []byte, deadline: time.Tick) -> string {
	for sent := 0; sent < len(data); {
		left := len(data) - sent
		n := posix.send(fd, raw_data(data[sent:]), uint(left), SEND_FLAGS)
		if n > 0 {sent += int(n); continue}
		if n == 0 {return "connection closed"}
		code := posix.errno()
		if code == .EINTR {continue}
		if code == .EAGAIN || code == .EWOULDBLOCK {
			if err := wait_ready(fd, {.OUT}, deadline); err != "" {return err}
			continue
		}
		if code == .EPIPE || code == .ECONNRESET {return "connection closed"}
		return "send failed"
	}
	return ""
}

@(private = "file")
recv_exact :: proc(fd: posix.FD, dst: []byte, deadline: time.Tick) -> string {
	for got := 0; got < len(dst); {
		left := len(dst) - got
		n := posix.recv(fd, raw_data(dst[got:]), uint(left), {})
		if n > 0 {got += int(n); continue}
		if n == 0 {return "connection closed"}
		code := posix.errno()
		if code == .EINTR {continue}
		if code == .EAGAIN || code == .EWOULDBLOCK {
			if err := wait_ready(fd, {.IN}, deadline); err != "" {return err}
			continue
		}
		if code == .ECONNRESET {return "connection closed"}
		return "recv failed"
	}
	return ""
}
