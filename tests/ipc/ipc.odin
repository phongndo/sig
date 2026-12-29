#+build darwin, linux

package ipc_tests

import "../../src/files"
import "../../src/ipc"
import "core:c"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
serve_once :: proc(s: ^ipc.Server, reply_fn: proc(req: []byte) -> []byte, wait: time.Duration) {
	buf: [ipc.MAX_MESSAGE]byte
	deadline := time.tick_add(time.tick_now(), wait)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		req, n, err := ipc.accept_request(s, buf[:])
		if err != "" || n == 0 {
			time.sleep(2 * time.Millisecond)
			continue
		}
		_ = ipc.respond(s, &req, reply_fn(buf[:n]))
		return
	}
}

@(private = "file")
entry_exists :: proc(dir: files.Directory, leaf: cstring) -> bool {
	st: posix.stat_t
	return posix.fstatat(dir, leaf, &st, {.SYMLINK_NOFOLLOW}) == .OK
}

@(test)
client_server_roundtrip_modes_cleanup_and_long_root :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-rt-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	// Deep nested path > 120 chars exercises macOS sun_path safety (keyed by dev/ino).
	deep := tmp
	for i in 0 ..< 4 {
		deep = fmt.aprintf("%s/nested_project_segment_%d_padding", deep, i)
		testing.expect(t, os.mkdir(deep) == nil)
	}
	root := fmt.aprintf("%s/session.sigproj", deep)
	testing.expect(t, os.mkdir(root) == nil)
	testing.expect(t, len(root) > 120)

	s, l_err := ipc.listen(root)
	testing.expect_value(t, l_err, "")
	if l_err != "" {return}

	// Keep a dup of run_fd and copies of leaf names to verify zero litter after ipc.close.
	run_dup := posix.dup(s.run_fd)
	testing.expect(t, run_dup >= 0)
	defer files.close(run_dup)
	sock_copy := s.sock_leaf
	lock_copy := s.lock_leaf

	// Verify strict owner-only modes: 0o700 runtime dir, 0o600 socket & lockfile.
	ALL :: posix.mode_t{.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}
	run_st, sock_st, lock_st: posix.stat_t
	testing.expect(t, posix.fstat(s.run_fd, &run_st) == .OK)
	testing.expect_value(t, run_st.st_mode & ALL, posix.mode_t{.IRUSR, .IWUSR, .IXUSR})
	testing.expect(
		t,
		posix.fstatat(s.run_fd, cstring(raw_data(sock_copy[:])), &sock_st, {.SYMLINK_NOFOLLOW}) ==
		.OK,
	)
	testing.expect(t, posix.S_ISSOCK(sock_st.st_mode))
	testing.expect_value(t, sock_st.st_mode & ALL, posix.mode_t{.IRUSR, .IWUSR})
	testing.expect(
		t,
		posix.fstatat(s.run_fd, cstring(raw_data(lock_copy[:])), &lock_st, {.SYMLINK_NOFOLLOW}) ==
		.OK,
	)
	testing.expect_value(t, lock_st.st_mode & ALL, posix.mode_t{.IRUSR, .IWUSR})

	// Nonblocking poll with no pending clients returns 0 bytes and empty error immediately.
	poll_buf: [ipc.MAX_MESSAGE]byte
	t0 := time.tick_now()
	idle_req, idle_n, idle_err := ipc.accept_request(&s, poll_buf[:])
	testing.expect(t, time.tick_since(t0) < 20 * time.Millisecond)
	testing.expect_value(t, idle_n, 0)
	testing.expect_value(t, idle_err, "")
	testing.expect(t, !idle_req.open)

	// Zero-initialized Server and Request are safe to close/respond/discard.
	zero_s: ipc.Server
	ipc.close(&zero_s)
	zero_r: ipc.Request
	ipc.discard_request(&zero_r)
	testing.expect(t, ipc.respond(&s, &zero_r, nil) != "")

	// Echo 8 KiB exact max payload from a client thread while server polls every ~2ms.
	Client_Args :: struct {
		root: string,
		send: []byte,
		got:  []byte,
		err:  string,
	}
	big := make([]byte, ipc.MAX_MESSAGE)
	for i in 0 ..< len(big) {big[i] = byte((i * 37 + 11) & 0xff)}
	args := Client_Args {
		root = fmt.aprintf("%s/.", root),
		send = big,
	}
	worker := thread.create_and_start_with_poly_data(&args, proc(a: ^Client_Args) {
		a.got, a.err = ipc.call(a.root, a.send)
	})
	serve_once(&s, proc(req: []byte) -> []byte {return req}, time.Second)
	thread.join(worker)
	thread.destroy(worker)
	defer delete(args.got)

	testing.expect_value(t, args.err, "")
	testing.expect_value(t, string(args.got), string(big))

	// Reject empty, > 8 KiB, and out-of-range timeouts.
	_, empty_err := ipc.call(root, nil)
	testing.expect(t, empty_err != "")
	over := make([]byte, ipc.MAX_MESSAGE + 1)
	_, over_err := ipc.call(root, over)
	testing.expect(t, over_err != "")
	_, zero_to := ipc.call_timeout(root, transmute([]byte)string("x"), 0)
	testing.expect(t, zero_to != "")
	_, huge_to := ipc.call_timeout(
		root,
		transmute([]byte)string("x"),
		ipc.MAX_TIMEOUT + time.Second,
	)
	testing.expect(t, huge_to != "")

	// Close removes both socket and own lockfile (zero runtime litter).
	ipc.close(&s)
	testing.expect(t, !entry_exists(run_dup, cstring(raw_data(sock_copy[:]))))
	testing.expect(t, !entry_exists(run_dup, cstring(raw_data(lock_copy[:]))))
}

@(test)
no_listener_and_symlink_root_rejected :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-nolisten-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	root := fmt.aprintf("%s/idle.sigproj", tmp)
	testing.expect(t, os.mkdir(root) == nil)
	link := fmt.aprintf("%s/link.sigproj", tmp)
	testing.expect(t, os.symlink(root, link) == nil)

	_, call_err := ipc.call(root, transmute([]byte)string("ping"))
	testing.expect(t, call_err != "")

	for bad in ([]string{link, fmt.aprintf("%s/", link), fmt.aprintf("%s/.", link)}) {
		s, l_err := ipc.listen(bad)
		testing.expect(t, l_err != "" && !s.open)
		_, c_err := ipc.call(bad, transmute([]byte)string("ping"))
		testing.expect(t, c_err != "")
	}
}

@(test)
client_timeout_backlog_and_accepted_unanswered :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-timeout-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	root := fmt.aprintf("%s/stalled.sigproj", tmp)
	testing.expect(t, os.mkdir(root) == nil)

	s, l_err := ipc.listen(root)
	testing.expect_value(t, l_err, "")
	if l_err != "" {return}
	defer ipc.close(&s)

	// Case 1: server never polls -> client times out cleanly.
	t0 := time.tick_now()
	_, call_err := ipc.call_timeout(root, transmute([]byte)string("hello"), 60 * time.Millisecond)
	elapsed := time.tick_since(t0)
	testing.expect(t, call_err != "")
	testing.expect(t, elapsed >= 40 * time.Millisecond && elapsed < time.Second)

	// Drain any closed stale request before Case 2.
	drain_buf: [64]byte
	for {
		r, n, _ := ipc.accept_request(&s, drain_buf[:])
		if n == 0 {break}
		ipc.discard_request(&r)
	}

	// Case 2: server accepts request and holds it without responding -> client times out cleanly.
	Job :: struct {
		root: string,
		err:  string,
	}
	job := Job {
		root = root,
	}
	th := thread.create_and_start_with_poly_data(&job, proc(j: ^Job) {
		_, j.err = ipc.call_timeout(j.root, transmute([]byte)string("hold"), 80 * time.Millisecond)
	})
	held: ipc.Request
	deadline := time.tick_add(time.tick_now(), 200 * time.Millisecond)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		r, n, _ := ipc.accept_request(&s, drain_buf[:])
		if n > 0 {held = r; break}
		time.sleep(2 * time.Millisecond)
	}
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, held.open)
	testing.expect(t, job.err != "")
	ipc.discard_request(&held)
	testing.expect(t, !held.open)
}

@(test)
wrong_peer_uid_rejected :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-uid-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	root := fmt.aprintf("%s/auth.sigproj", tmp)
	testing.expect(t, os.mkdir(root) == nil)

	s, l_err := ipc.listen(root)
	testing.expect_value(t, l_err, "")
	if l_err != "" {return}
	defer ipc.close(&s)

	s.expected_uid = posix.geteuid() + 1

	Result :: struct {
		root: string,
		err:  string,
	}
	res := Result {
		root = root,
	}
	worker := thread.create_and_start_with_poly_data(&res, proc(r: ^Result) {
		_, r.err = ipc.call_timeout(
			r.root,
			transmute([]byte)string("secret"),
			200 * time.Millisecond,
		)
	})

	buf: [64]byte
	got_any := false
	deadline := time.tick_add(time.tick_now(), 80 * time.Millisecond)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		req, n, err := ipc.accept_request(&s, buf[:])
		if err != "" || n > 0 || req.open {
			got_any = true
			ipc.discard_request(&req)
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	thread.join(worker)
	thread.destroy(worker)

	testing.expect(t, !got_any)
	testing.expect(t, res.err != "")
}

@(test)
server_contention_preserves_live_socket :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-contend-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	root := fmt.aprintf("%s/shared.sigproj", tmp)
	testing.expect(t, os.mkdir(root) == nil)

	s1, err1 := ipc.listen(root)
	testing.expect_value(t, err1, "")
	if err1 != "" {return}
	defer ipc.close(&s1)

	// Second listener on same project (and "/." variant) must fail without deleting s1's socket.
	s2, err2 := ipc.listen(root)
	testing.expect(t, err2 != "" && !s2.open)
	s3, err3 := ipc.listen(fmt.aprintf("%s/.", root))
	testing.expect(t, err3 != "" && !s3.open)

	Reply :: struct {
		root: string,
		got:  []byte,
		err:  string,
	}
	rep := Reply {
		root = root,
	}
	worker := thread.create_and_start_with_poly_data(&rep, proc(r: ^Reply) {
		r.got, r.err = ipc.call(r.root, transmute([]byte)string("alive?"))
	})
	serve_once(
		&s1,
		proc(req: []byte) -> []byte {return transmute([]byte)string("yes")},
		time.Second,
	)
	thread.join(worker)
	thread.destroy(worker)
	defer delete(rep.got)

	testing.expect_value(t, rep.err, "")
	testing.expect_value(t, string(rep.got), "yes")
}

@(test)
crashed_session_stale_socket_recovery_and_non_socket_refused :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-crash-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	root := fmt.aprintf("%s/crashed.sigproj", tmp)
	testing.expect(t, os.mkdir(root) == nil)

	s1, err1 := ipc.listen(root)
	testing.expect_value(t, err1, "")
	if err1 != "" {return}

	run_dup := posix.dup(s1.run_fd)
	testing.expect(t, run_dup >= 0)
	defer files.close(run_dup)
	sock_copy := s1.sock_leaf
	lock_copy := s1.lock_leaf

	// Simulate an abrupt process crash: release fds WITHOUT unlinking socket or lockfile.
	posix.close(s1.listen_fd)
	posix.close(s1.lock_fd)
	files.close(s1.run_fd)
	free(s1.slots, s1.allocator)
	s1.open = false

	_, dead_err := ipc.call(root, transmute([]byte)string("ping"))
	testing.expect(t, dead_err != "")

	// A new server safely recovers the stale socket and serves requests.
	s2, err2 := ipc.listen(root)
	testing.expect_value(t, err2, "")
	if err2 != "" {return}

	Reply :: struct {
		root: string,
		got:  []byte,
		err:  string,
	}
	rep := Reply {
		root = root,
	}
	worker := thread.create_and_start_with_poly_data(&rep, proc(r: ^Reply) {
		r.got, r.err = ipc.call(r.root, transmute([]byte)string("recovered"))
	})
	serve_once(&s2, proc(req: []byte) -> []byte {return req}, time.Second)
	thread.join(worker)
	thread.destroy(worker)
	defer delete(rep.got)

	testing.expect_value(t, rep.err, "")
	testing.expect_value(t, string(rep.got), "recovered")
	ipc.close(&s2)
	testing.expect(t, !entry_exists(run_dup, cstring(raw_data(sock_copy[:]))))
	testing.expect(t, !entry_exists(run_dup, cstring(raw_data(lock_copy[:]))))

	// A regular file planted at the socket path must NOT be unlinked by listen().
	testing.expect_value(
		t,
		files.publish_leaf(
			run_dup,
			string(cstring(raw_data(sock_copy[:]))),
			transmute([]byte)string("keep"),
			false,
		),
		"",
	)
	defer files.remove_leaf(run_dup, string(cstring(raw_data(sock_copy[:]))))
	s3, err3 := ipc.listen(root)
	testing.expect(t, err3 != "" && !s3.open)
	// Failed listen must clean up its own lockfile and preserve the non-socket file.
	testing.expect(t, entry_exists(run_dup, cstring(raw_data(sock_copy[:]))))
	testing.expect(t, !entry_exists(run_dup, cstring(raw_data(lock_copy[:]))))
}

@(test)
concurrent_clients_nonblocking_respond_and_no_sigpipe :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-multi-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	root := fmt.aprintf("%s/multi.sigproj", tmp)
	testing.expect(t, os.mkdir(root) == nil)

	s, l_err := ipc.listen(root)
	testing.expect_value(t, l_err, "")
	if l_err != "" {return}
	defer ipc.close(&s)

	N :: 8
	Job :: struct {
		root: string,
		idx:  int,
		ok:   bool,
	}
	jobs: [N]Job
	threads: [N]^thread.Thread
	done: int
	for i in 0 ..< N {
		jobs[i] = {
			root = root,
			idx  = i,
		}
		threads[i] = thread.create_and_start_with_poly_data(&jobs[i], proc(j: ^Job) {
			msg := fmt.tprintf("req-%d", j.idx)
			got, c_err := ipc.call(j.root, transmute([]byte)msg)
			defer delete(got)
			j.ok = c_err == "" && string(got) == msg
		})
	}

	buf: [128]byte
	deadline := time.tick_add(time.tick_now(), 2 * time.Second)
	for done < N && time.tick_diff(time.tick_now(), deadline) > 0 {
		req, n, a_err := ipc.accept_request(&s, buf[:])
		if a_err != "" || n == 0 {
			time.sleep(2 * time.Millisecond)
			continue
		}
		if ipc.respond(&s, &req, buf[:n]) == "" {done += 1}
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	for j in jobs {testing.expect(t, j.ok)}

	// Strictly nonblocking respond: peer with full/tiny recv buffer must not stall UI thread.
	pair: [2]posix.FD
	testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &pair) == .OK)
	defer posix.close(pair[1])
	fl := posix.fcntl(pair[0], .GETFL)
	testing.expect(t, fl >= 0 && posix.fcntl(pair[0], .SETFL, c.int(fl | posix.O_NONBLOCK)) >= 0)
	tiny: c.int = 1024
	_ = posix.setsockopt(pair[1], posix.SOL_SOCKET, .RCVBUF, &tiny, size_of(tiny))
	_ = posix.setsockopt(pair[0], posix.SOL_SOCKET, .SNDBUF, &tiny, size_of(tiny))
	// Pre-fill socket buffer so the next send hits EAGAIN immediately.
	filler: [1024]byte
	for _ in 0 ..< 256 {
		if posix.send(pair[0], &filler[0], len(filler), {}) <= 0 {break}
	}
	full_req := ipc.Request {
		fd   = pair[0],
		open = true,
	}
	t0 := time.tick_now()
	full_err := ipc.respond(&s, &full_req, make([]byte, ipc.MAX_MESSAGE))
	testing.expect(t, time.tick_since(t0) < 10 * time.Millisecond)
	testing.expect(t, full_err != "")
	testing.expect(t, !full_req.open)

	// Verify SIGPIPE resistance through real accepted socket after client disconnects early.
	Early :: struct {
		root: string,
		err:  string,
	}
	early := Early {
		root = root,
	}
	early_th := thread.create_and_start_with_poly_data(&early, proc(e: ^Early) {
		_, e.err = ipc.call_timeout(e.root, transmute([]byte)string("bye"), 30 * time.Millisecond)
	})
	thread.join(early_th)
	thread.destroy(early_th)
	testing.expect(t, early.err != "")

	req, n, a_err := ipc.accept_request(&s, buf[:])
	testing.expect_value(t, a_err, "")
	if req.open {
		testing.expect_value(t, string(buf[:n]), "bye")
		_ = ipc.respond(&s, &req, transmute([]byte)string("late-reply"))
		testing.expect(t, !req.open)
		testing.expect_value(t, req.fd, files.INVALID)
	}
}
