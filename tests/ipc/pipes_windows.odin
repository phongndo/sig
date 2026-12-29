#+build windows

package ipc_tests

import "../../src/ipc"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
SE_KERNEL_OBJECT: windows.DWORD : 6
@(private = "file")
SE_DACL_PRESENT: windows.WORD : 0x0004
@(private = "file")
SE_DACL_PROTECTED: windows.WORD : 0x1000
@(private = "file")
SECURITY_IDENTIFICATION: windows.DWORD : 0x00010000
@(private = "file")
SYMBOLIC_LINK_FLAG_DIRECTORY: windows.DWORD : 0x1
@(private = "file")
SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE: windows.DWORD : 0x2

foreign import advapi32_test "system:Advapi32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign advapi32_test {
	GetSecurityInfo :: proc(handle: windows.HANDLE, ObjectType: windows.DWORD, SecurityInfo: windows.SECURITY_INFORMATION, ppsidOwner: ^windows.PSID, ppsidGroup: ^windows.PSID, ppDacl: ^windows.PACL, ppSacl: ^windows.PACL, ppSecurityDescriptor: ^windows.PSECURITY_DESCRIPTOR) -> windows.DWORD ---
	GetSecurityDescriptorControl :: proc(pSecurityDescriptor: windows.PSECURITY_DESCRIPTOR, pControl: ^windows.WORD, lpdwRevision: ^windows.DWORD) -> windows.BOOL ---
	EqualSid :: proc(pSid1: windows.PSID, pSid2: windows.PSID) -> windows.BOOL ---
}

@(private = "file")
serve_once_win :: proc(
	s: ^ipc.Server,
	reply_fn: proc(req: []byte) -> []byte,
	wait: time.Duration,
) {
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
pipe_exists :: proc(pipe_wname: windows.LPCWSTR) -> bool {
	if windows.WaitNamedPipeW(pipe_wname, 1) {return true}
	return windows.GetLastError() != windows.ERROR_FILE_NOT_FOUND
}

@(private = "file")
open_raw_client_pipe :: proc(pipe_wname: windows.LPCWSTR) -> windows.HANDLE {
	flags := windows.SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION
	return windows.CreateFileW(
		pipe_wname,
		windows.GENERIC_READ | windows.GENERIC_WRITE,
		0,
		nil,
		windows.OPEN_EXISTING,
		flags,
		nil,
	)
}

@(test)
client_server_roundtrip_acl_cleanup_and_long_root :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-win-rt-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	// Deep nested path > 120 chars exercises directory-identity pipe naming.
	deep := tmp
	for i in 0 ..< 4 {
		deep = fmt.aprintf(`%s\nested_project_segment_%d_padding`, deep, i)
		testing.expect(t, os.mkdir(deep) == nil)
	}
	root := fmt.aprintf(`%s\session.sigproj`, deep)
	testing.expect(t, os.mkdir(root) == nil)
	testing.expect(t, len(root) > 120)

	s, l_err := ipc.listen(root)
	testing.expect_value(t, l_err, "")
	if l_err != "" {return}

	pipe_name_copy := s.pipe_name_w
	pipe_wname := windows.LPCWSTR(raw_data(pipe_name_copy[:]))
	testing.expect(t, pipe_exists(pipe_wname))

	// Inspect live pipe security descriptor: owner matches current user and DACL is protected.
	probe := open_raw_client_pipe(pipe_wname)
	testing.expect(t, probe != nil && probe != windows.INVALID_HANDLE_VALUE)
	if probe != nil && probe != windows.INVALID_HANDLE_VALUE {
		owner_sid: windows.PSID
		dacl: windows.PACL
		sd: windows.PSECURITY_DESCRIPTOR
		rc := GetSecurityInfo(
			probe,
			SE_KERNEL_OBJECT,
			windows.OWNER_SECURITY_INFORMATION | windows.DACL_SECURITY_INFORMATION,
			&owner_sid,
			nil,
			&dacl,
			nil,
			&sd,
		)
		testing.expect_value(t, rc, windows.DWORD(0))
		if rc == 0 && sd != nil {
			defer windows.LocalFree(sd)
			testing.expect(t, owner_sid != nil)
			testing.expect(t, dacl != nil)
			testing.expect(t, bool(EqualSid(owner_sid, windows.PSID(raw_data(s.expected_sid[:])))))
			ctrl: windows.WORD
			rev: windows.DWORD
			testing.expect(t, bool(GetSecurityDescriptorControl(sd, &ctrl, &rev)))
			testing.expect(t, (ctrl & SE_DACL_PRESENT) != 0)
			testing.expect(t, (ctrl & SE_DACL_PROTECTED) != 0)
		}
		windows.CloseHandle(probe)
	}

	// Drain probe disconnect and verify nonblocking idle poll returns immediately.
	poll_buf: [ipc.MAX_MESSAGE]byte
	_, _, _ = ipc.accept_request(&s, poll_buf[:])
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

	// Echo 8 KiB exact max payload from a client thread using "\." variant.
	Client_Args :: struct {
		root: string,
		send: []byte,
		got:  []byte,
		err:  string,
	}
	big := make([]byte, ipc.MAX_MESSAGE)
	for i in 0 ..< len(big) {big[i] = byte((i * 37 + 11) & 0xff)}
	args := Client_Args {
		root = fmt.aprintf(`%s\.`, root),
		send = big,
	}
	worker := thread.create_and_start_with_poly_data(&args, proc(a: ^Client_Args) {
		a.got, a.err = ipc.call(a.root, a.send)
	})
	serve_once_win(&s, proc(req: []byte) -> []byte {return req}, time.Second)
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

	// Close tears down all server handles so the named pipe disappears immediately.
	ipc.close(&s)
	testing.expect(t, !s.open)
	testing.expect(t, !pipe_exists(pipe_wname))
	_, after_err := ipc.call(root, transmute([]byte)string("after"))
	testing.expect_value(t, after_err, "no active session")
}

@(test)
same_project_directory_identity_variants_and_isolation :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-win-id-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	root_a := fmt.aprintf(`%s\ProjectAlpha.sigproj`, tmp)
	root_b := fmt.aprintf(`%s\ProjectBeta.sigproj`, tmp)
	testing.expect(t, os.mkdir(root_a) == nil)
	testing.expect(t, os.mkdir(root_b) == nil)

	sa, err_a := ipc.listen(root_a)
	testing.expect_value(t, err_a, "")
	if err_a != "" {return}
	defer ipc.close(&sa)

	sb, err_b := ipc.listen(root_b)
	testing.expect_value(t, err_b, "")
	if err_b != "" {return}
	defer ipc.close(&sb)

	variants := []string {
		root_a,
		fmt.aprintf(`%s\`, root_a),
		fmt.aprintf(`%s\.`, root_a),
		fmt.aprintf(`%s/.`, root_a),
		strings.to_upper(root_a, context.allocator),
	}

	Job :: struct {
		root: string,
		got:  []byte,
		err:  string,
	}
	for path in variants {
		job := Job {
			root = path,
		}
		th := thread.create_and_start_with_poly_data(&job, proc(j: ^Job) {
			j.got, j.err = ipc.call(j.root, transmute([]byte)string("who"))
		})
		serve_once_win(
			&sa,
			proc(req: []byte) -> []byte {return transmute([]byte)string("alpha")},
			time.Second,
		)
		thread.join(th)
		thread.destroy(th)
		testing.expect_value(t, job.err, "")
		testing.expect_value(t, string(job.got), "alpha")
		delete(job.got)
	}

	// Distinct directory routes to its own independent server.
	job_b := Job {
		root = root_b,
	}
	th_b := thread.create_and_start_with_poly_data(&job_b, proc(j: ^Job) {
		j.got, j.err = ipc.call(j.root, transmute([]byte)string("who"))
	})
	serve_once_win(
		&sb,
		proc(req: []byte) -> []byte {return transmute([]byte)string("beta")},
		time.Second,
	)
	thread.join(th_b)
	thread.destroy(th_b)
	defer delete(job_b.got)
	testing.expect_value(t, job_b.err, "")
	testing.expect_value(t, string(job_b.got), "beta")
}

@(test)
no_listener_invalid_paths_and_reparse_root_rejected :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-win-nolisten-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	root := fmt.aprintf(`%s\idle.sigproj`, tmp)
	testing.expect(t, os.mkdir(root) == nil)
	file_path := fmt.aprintf(`%s\plain.txt`, tmp)
	testing.expect(t, os.write_entire_file(file_path, transmute([]byte)string("x")) == nil)

	_, call_err := ipc.call(root, transmute([]byte)string("ping"))
	testing.expect_value(t, call_err, "no active session")

	bad_paths := []string{"", fmt.aprintf(`%s\missing.sigproj`, tmp), file_path, "bad\x00path"}
	for bad in bad_paths {
		s, l_err := ipc.listen(bad)
		testing.expect(t, l_err != "" && !s.open)
		_, c_err := ipc.call(bad, transmute([]byte)string("ping"))
		testing.expect(t, c_err != "")
	}

	// If unprivileged or elevated directory symlink creation is enabled on this host,
	// verify symlinked roots and their trailing separator variants are rejected.
	link := fmt.aprintf(`%s\link.sigproj`, tmp)
	wlink := windows.utf8_to_utf16(link, context.allocator)
	wroot := windows.utf8_to_utf16(root, context.allocator)
	if wlink != nil && wroot != nil {
		created := bool(
			windows.CreateSymbolicLinkW(
				windows.LPCWSTR(raw_data(wlink)),
				windows.LPCWSTR(raw_data(wroot)),
				SYMBOLIC_LINK_FLAG_DIRECTORY | SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE,
			),
		)
		if created {
			link_variants := []string {
				link,
				fmt.aprintf(`%s\`, link),
				fmt.aprintf(`%s\.`, link),
				fmt.aprintf(`%s/.`, link),
			}
			for bad in link_variants {
				s, l_err := ipc.listen(bad)
				testing.expect(t, l_err != "" && !s.open)
				_, c_err := ipc.call(bad, transmute([]byte)string("ping"))
				testing.expect(t, c_err != "")
			}
		}
	}
}

@(test)
client_timeout_backlog_and_accepted_unanswered :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-win-timeout-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	root := fmt.aprintf(`%s\stalled.sigproj`, tmp)
	testing.expect(t, os.mkdir(root) == nil)

	s, l_err := ipc.listen(root)
	testing.expect_value(t, l_err, "")
	if l_err != "" {return}
	defer ipc.close(&s)

	// Case 1: server never polls -> client times out cleanly.
	t0 := time.tick_now()
	_, call_err := ipc.call_timeout(root, transmute([]byte)string("hello"), 60 * time.Millisecond)
	elapsed := time.tick_since(t0)
	testing.expect_value(t, call_err, "ipc timeout")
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
	testing.expect_value(t, job.err, "ipc timeout")
	ipc.discard_request(&held)
	testing.expect(t, !held.open)
}

@(test)
wrong_peer_sid_rejected :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-win-sid-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	root := fmt.aprintf(`%s\auth.sigproj`, tmp)
	testing.expect(t, os.mkdir(root) == nil)

	s, l_err := ipc.listen(root)
	testing.expect_value(t, l_err, "")
	if l_err != "" {return}
	defer ipc.close(&s)

	// Flip a bit in the final RID byte so expected_sid remains a valid distinct SID.
	testing.expect(t, s.expected_sid_len >= 12)
	if s.expected_sid_len >= 12 {
		s.expected_sid[s.expected_sid_len - 1] ~= 1
	}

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
	deadline := time.tick_add(time.tick_now(), 100 * time.Millisecond)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		req, n, a_err := ipc.accept_request(&s, buf[:])
		if a_err != "" || n > 0 || req.open {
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
server_contention_preserves_live_pipe_and_reopen :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-win-contend-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	root := fmt.aprintf(`%s\shared.sigproj`, tmp)
	testing.expect(t, os.mkdir(root) == nil)

	s1, err1 := ipc.listen(root)
	testing.expect_value(t, err1, "")
	if err1 != "" {return}

	// Second listener on same project (and "\." variant) must fail without disrupting s1.
	s2, err2 := ipc.listen(root)
	testing.expect_value(t, err2, "session already active")
	testing.expect(t, !s2.open)
	s3, err3 := ipc.listen(fmt.aprintf(`%s\.`, root))
	testing.expect_value(t, err3, "session already active")
	testing.expect(t, !s3.open)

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
	serve_once_win(
		&s1,
		proc(req: []byte) -> []byte {return transmute([]byte)string("yes")},
		time.Second,
	)
	thread.join(worker)
	thread.destroy(worker)
	testing.expect_value(t, rep.err, "")
	testing.expect_value(t, string(rep.got), "yes")
	delete(rep.got)

	// Closing s1 releases the kernel pipe so a fresh listener can bind immediately.
	ipc.close(&s1)
	s4, err4 := ipc.listen(root)
	testing.expect_value(t, err4, "")
	if err4 != "" {return}
	defer ipc.close(&s4)

	rep2 := Reply {
		root = root,
	}
	worker2 := thread.create_and_start_with_poly_data(&rep2, proc(r: ^Reply) {
		r.got, r.err = ipc.call(r.root, transmute([]byte)string("reopened"))
	})
	serve_once_win(&s4, proc(req: []byte) -> []byte {return req}, time.Second)
	thread.join(worker2)
	thread.destroy(worker2)
	defer delete(rep2.got)
	testing.expect_value(t, rep2.err, "")
	testing.expect_value(t, string(rep2.got), "reopened")
}

@(test)
concurrent_clients_nonblocking_respond_and_backpressure :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-win-multi-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	root := fmt.aprintf(`%s\multi.sigproj`, tmp)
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

	// Strictly nonblocking respond under backpressure: a tiny 1024-byte outbound pipe
	// whose client never reads must fail fast instead of blocking the UI thread.
	bp_name := fmt.aprintf(
		`\\.\pipe\sig-bp-test-%x-%x`,
		u64(windows.GetCurrentProcessId()),
		u64(time.tick_now()._nsec),
	)
	bp_w := windows.utf8_to_utf16(bp_name, context.allocator)
	testing.expect(t, bp_w != nil)
	if bp_w != nil {
		bp_wname := windows.LPCWSTR(raw_data(bp_w))
		srv_pipe := windows.CreateNamedPipeW(
			bp_wname,
			windows.PIPE_ACCESS_DUPLEX |
			windows.FILE_FLAG_OVERLAPPED |
			windows.FILE_FLAG_FIRST_PIPE_INSTANCE,
			windows.PIPE_TYPE_BYTE |
			windows.PIPE_READMODE_BYTE |
			windows.PIPE_WAIT |
			windows.PIPE_REJECT_REMOTE_CLIENTS,
			1,
			1024,
			1024,
			0,
			nil,
		)
		testing.expect(t, srv_pipe != nil && srv_pipe != windows.INVALID_HANDLE_VALUE)
		if srv_pipe != nil && srv_pipe != windows.INVALID_HANDLE_VALUE {
			bp_ev := windows.CreateEventW(nil, windows.TRUE, windows.FALSE, nil)
			testing.expect(t, bp_ev != nil && bp_ev != windows.INVALID_HANDLE_VALUE)
			if bp_ev != nil && bp_ev != windows.INVALID_HANDLE_VALUE {
				defer windows.CloseHandle(bp_ev)
				bp_ov := windows.OVERLAPPED {
					hEvent = bp_ev,
				}
				_ = windows.ConnectNamedPipe(srv_pipe, &bp_ov)
				cli_pipe := open_raw_client_pipe(bp_wname)
				testing.expect(t, cli_pipe != nil && cli_pipe != windows.INVALID_HANDLE_VALUE)
				if cli_pipe != nil && cli_pipe != windows.INVALID_HANDLE_VALUE {
					defer windows.CloseHandle(cli_pipe)
					transferred: windows.DWORD
					_ = windows.GetOverlappedResult(srv_pipe, &bp_ov, &transferred, windows.TRUE)
					full_req := ipc.Request {
						pipe = srv_pipe,
						open = true,
					}
					t0 := time.tick_now()
					full_err := ipc.respond(&s, &full_req, make([]byte, ipc.MAX_MESSAGE))
					testing.expect(t, time.tick_since(t0) < 20 * time.Millisecond)
					testing.expect_value(t, full_err, "peer not ready")
					testing.expect(t, !full_req.open)
				} else {
					_ = windows.CancelIoEx(srv_pipe, &bp_ov)
					transferred: windows.DWORD
					_ = windows.GetOverlappedResult(srv_pipe, &bp_ov, &transferred, windows.TRUE)
					windows.CloseHandle(srv_pipe)
				}
			} else {
				windows.CloseHandle(srv_pipe)
			}
		}
	}

	// Client disconnects early after sending -> late respond fails cleanly without blocking.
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
		testing.expect_value(t, req.pipe, windows.INVALID_HANDLE_VALUE)
	}
}

@(test)
slow_peer_eviction_and_malformed_frames_dropped :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig-ipc-win-bad-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp)

	root := fmt.aprintf(`%s\bad.sigproj`, tmp)
	testing.expect(t, os.mkdir(root) == nil)

	s, l_err := ipc.listen(root)
	testing.expect_value(t, l_err, "")
	if l_err != "" {return}
	defer ipc.close(&s)

	pipe_wname := windows.LPCWSTR(raw_data(s.pipe_name_w[:]))

	// Malformed frames: 0-length, > MAX_MESSAGE, and trailing bytes beyond declared length.
	bad_frames := [][]byte{{0, 0}, {0x20, 0x01, 'a'}, {0, 2, 'o', 'k', '!'}}
	buf: [64]byte
	for frame in bad_frames {
		raw := open_raw_client_pipe(pipe_wname)
		testing.expect(t, raw != nil && raw != windows.INVALID_HANDLE_VALUE)
		if raw != nil && raw != windows.INVALID_HANDLE_VALUE {
			written: windows.DWORD
			_ = windows.WriteFile(raw, raw_data(frame), windows.DWORD(len(frame)), &written, nil)
			req, n, a_err := ipc.accept_request(&s, buf[:])
			testing.expect_value(t, a_err, "")
			testing.expect_value(t, n, 0)
			testing.expect(t, !req.open)
			windows.CloseHandle(raw)
		}
	}

	// Slow peer writes only 1 byte and stalls past SLOW_PEER_TIMEOUT (500ms).
	slow := open_raw_client_pipe(pipe_wname)
	testing.expect(t, slow != nil && slow != windows.INVALID_HANDLE_VALUE)
	if slow != nil && slow != windows.INVALID_HANDLE_VALUE {
		defer windows.CloseHandle(slow)
		one := [1]byte{0}
		written: windows.DWORD
		_ = windows.WriteFile(slow, &one[0], 1, &written, nil)
		// First poll registers the connection and starts slow-peer timer.
		req0, n0, err0 := ipc.accept_request(&s, buf[:])
		testing.expect_value(t, err0, "")
		testing.expect_value(t, n0, 0)
		testing.expect(t, !req0.open)

		time.sleep(560 * time.Millisecond)
		req1, n1, err1 := ipc.accept_request(&s, buf[:])
		testing.expect_value(t, err1, "")
		testing.expect_value(t, n1, 0)
		testing.expect(t, !req1.open)

		// Verify the slow peer handle was actively disconnected by the server.
		probe_buf: [1]byte
		read_n: windows.DWORD
		testing.expect(t, !windows.ReadFile(slow, &probe_buf[0], 1, &read_n, nil))
	}

	// Server remains healthy for normal clients after malformed and slow peers.
	Reply :: struct {
		root: string,
		got:  []byte,
		err:  string,
	}
	rep := Reply {
		root = root,
	}
	th := thread.create_and_start_with_poly_data(&rep, proc(r: ^Reply) {
		r.got, r.err = ipc.call(r.root, transmute([]byte)string("healthy"))
	})
	serve_once_win(&s, proc(req: []byte) -> []byte {return req}, time.Second)
	thread.join(th)
	thread.destroy(th)
	defer delete(rep.got)
	testing.expect_value(t, rep.err, "")
	testing.expect_value(t, string(rep.got), "healthy")
}

@(test)
transport_over_named_pipes_unmodified :: proc(t: ^testing.T) {
	tmp, err := os.mkdir_temp("", "sig-ipc-win-tr-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		os.remove_all(tmp)
		delete(tmp)
	}

	root := fmt.aprintf(`%s\transport.sigproj`, tmp)
	defer delete(root)
	testing.expect(t, os.mkdir(root) == nil)

	s, l_err := ipc.listen(root)
	testing.expect_value(t, l_err, "")
	if l_err != "" {return}
	defer ipc.close(&s)

	Call_Job :: struct {
		root:   string,
		req:    ipc.Transport_Request,
		ok:     bool,
		rev:    int,
		dev_ok: bool,
		err:    string,
	}
	job := Call_Job {
		root = root,
		req = {version = ipc.TRANSPORT_VERSION, request_id = "win-tr-1", op = .Status},
	}
	th := thread.create_and_start_with_poly_data(&job, proc(j: ^Call_Job) {
		resp, c_err := ipc.call_transport(j.root, j.req)
		defer ipc.destroy_response(&resp)
		j.err = c_err
		j.ok = resp.ok
		j.rev = resp.revision
		j.dev_ok = resp.state.device == "WASAPI"
	})

	deadline := time.tick_add(time.tick_now(), time.Second)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		raw_req, treq, got, a_err := ipc.accept_transport(&s)
		if a_err != "" || !got {
			time.sleep(2 * time.Millisecond)
			continue
		}
		defer ipc.destroy_request(&treq)
		r_err := ipc.respond_transport(
			&s,
			&raw_req,
			{
				version = ipc.TRANSPORT_VERSION,
				request_id = treq.request_id,
				revision = 5,
				ok = true,
				has_state = true,
				state = {
					tick = 960,
					frame = 24000,
					playing = true,
					sample_rate = 48000,
					duration_ticks = 3840,
					device = "WASAPI",
				},
			},
		)
		testing.expect_value(t, r_err, "")
		break
	}
	thread.join(th)
	thread.destroy(th)

	testing.expect_value(t, job.err, "")
	testing.expect(t, job.ok)
	testing.expect_value(t, job.rev, 5)
	testing.expect(t, job.dev_ok)
}
