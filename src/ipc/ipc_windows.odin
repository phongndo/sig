#+build windows

// Local Win32 named-pipe session transport keyed by project root directory
// identity (volume serial + 128-bit/64-bit file ID) and current user/session.
// Single opaque framed request-response per connection, max 8 KiB per message,
// protected owner-only DACL + local-only pipe mode + mutual peer SID checks,
// strictly nonblocking on UI poll/reply via overlapped I/O.
package ipc

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/windows"
import "core:time"

MAX_MESSAGE :: 8192
MAX_CLIENTS :: 16
DEFAULT_TIMEOUT :: 2 * time.Second
MAX_TIMEOUT :: 30 * time.Second

@(private = "file")
HEADER_SIZE :: 2
@(private = "file")
PIPE_BUF_SIZE: windows.DWORD : 16384
@(private = "file")
PIPE_NAME_CAP :: 160
@(private = "file")
SLOW_PEER_TIMEOUT :: 500 * time.Millisecond
@(private = "file")
MAX_RECVS_PER_POLL :: 8

@(private = "file")
PIPE_UNLIMITED_INSTANCES: windows.DWORD : 255
@(private = "file")
SDDL_REVISION_1: windows.DWORD : 1
@(private = "file")
SE_KERNEL_OBJECT: windows.DWORD : 6
@(private = "file")
SECURITY_IDENTIFICATION: windows.DWORD : 0x00010000
@(private = "file")
FILE_READ_ATTRIBUTES: windows.DWORD : 0x0080

@(private = "file")
ERROR_SUCCESS: windows.DWORD : 0
@(private = "file")
ERROR_SEM_TIMEOUT: windows.DWORD : 121
@(private = "file")
ERROR_INSUFFICIENT_BUFFER: windows.DWORD : 122
@(private = "file")
ERROR_BAD_PIPE: windows.DWORD : 230
@(private = "file")
ERROR_PIPE_NOT_CONNECTED: windows.DWORD : 233
@(private = "file")
ERROR_PIPE_LISTENING: windows.DWORD : 536
@(private = "file")
ERROR_OPERATION_ABORTED: windows.DWORD : 995
@(private = "file")
ERROR_IO_INCOMPLETE: windows.DWORD : 996

foreign import kernel32_ipc "system:Kernel32.lib"
foreign import advapi32_ipc "system:Advapi32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign kernel32_ipc {
	GetNamedPipeClientProcessId :: proc(Pipe: windows.HANDLE, ClientProcessId: ^windows.ULONG) -> windows.BOOL ---
	GetNamedPipeServerProcessId :: proc(Pipe: windows.HANDLE, ServerProcessId: ^windows.ULONG) -> windows.BOOL ---
	ProcessIdToSessionId :: proc(dwProcessId: windows.DWORD, pSessionId: ^windows.DWORD) -> windows.BOOL ---
}

@(private = "file")
@(default_calling_convention = "system")
foreign advapi32_ipc {
	ConvertSidToStringSidW :: proc(Sid: windows.PSID, StringSid: ^windows.LPWSTR) -> windows.BOOL ---
	ConvertStringSecurityDescriptorToSecurityDescriptorW :: proc(StringSecurityDescriptor: windows.LPCWSTR, StringSDRevision: windows.DWORD, SecurityDescriptor: ^windows.PSECURITY_DESCRIPTOR, SecurityDescriptorSize: ^windows.ULONG) -> windows.BOOL ---
	EqualSid :: proc(pSid1: windows.PSID, pSid2: windows.PSID) -> windows.BOOL ---
	GetLengthSid :: proc(pSid: windows.PSID) -> windows.DWORD ---
	CopySid :: proc(nDestinationSidLength: windows.DWORD, pDestinationSid: windows.PSID, pSourceSid: windows.PSID) -> windows.BOOL ---
	IsValidSid :: proc(pSid: windows.PSID) -> windows.BOOL ---
	GetSecurityInfo :: proc(handle: windows.HANDLE, ObjectType: windows.DWORD, SecurityInfo: windows.SECURITY_INFORMATION, ppsidOwner: ^windows.PSID, ppsidGroup: ^windows.PSID, ppDacl: ^windows.PACL, ppSacl: ^windows.PACL, ppSecurityDescriptor: ^windows.PSECURITY_DESCRIPTOR) -> windows.DWORD ---
	ImpersonateNamedPipeClient :: proc(hNamedPipe: windows.HANDLE) -> windows.BOOL ---
	RevertToSelf :: proc() -> windows.BOOL ---
}

@(private = "file")
Slot_State :: enum {
	Empty,
	Connecting,
	Reading,
}

@(private = "file")
Slot :: struct {
	pipe:          windows.HANDLE,
	event:         windows.HANDLE,
	ov:            windows.OVERLAPPED,
	state:         Slot_State,
	io_pending:    bool,
	peer_verified: bool,
	started:       time.Tick,
	got:           int,
	expected:      int,
	buf:           [HEADER_SIZE + MAX_MESSAGE]byte,
}

Server :: struct {
	open:             bool,
	pipe_name_w:      [PIPE_NAME_CAP]u16,
	expected_sid:     [windows.SECURITY_MAX_SID_SIZE]byte,
	expected_sid_len: windows.DWORD,
	sd:               windows.PSECURITY_DESCRIPTOR,
	reply_event:      windows.HANDLE,
	slots:            ^[MAX_CLIENTS]Slot,
	allocator:        mem.Allocator,
	next_slot:        int,
}

Request :: struct {
	pipe: windows.HANDLE,
	open: bool,
}

@(private = "file")
Dir_Identity :: struct {
	volume: u64,
	id_hi:  u64,
	id_lo:  u64,
	is_128: bool,
}

@(private = "file")
Endpoint :: struct {
	pipe_name_w:  [PIPE_NAME_CAP]u16,
	user_sid:     [windows.SECURITY_MAX_SID_SIZE]byte,
	user_sid_len: windows.DWORD,
}

@(private = "file")
Peer_Check :: enum {
	Match,
	Mismatch,
	Inconclusive,
}

listen :: proc(root: string) -> (Server, string) {
	s := Server{}
	ep, ep_err := resolve_endpoint(root)
	if ep_err != "" {return s, ep_err}

	sd, sd_err := build_owner_security_descriptor(windows.PSID(raw_data(ep.user_sid[:])))
	if sd_err != "" {return s, sd_err}
	defer if !s.open && sd != nil {windows.LocalFree(sd)}

	reply_ev := windows.CreateEventW(nil, windows.TRUE, windows.FALSE, nil)
	if !valid_handle(reply_ev) {return s, "cannot create reply event"}
	defer if !s.open && valid_handle(reply_ev) {windows.CloseHandle(reply_ev)}

	slots, alloc_err := new([MAX_CLIENTS]Slot)
	if alloc_err != nil {return s, "cannot allocate client table"}
	for &slot in slots {
		slot.pipe = windows.INVALID_HANDLE_VALUE
		slot.event = nil
	}
	defer if !s.open {
		for &slot in slots {
			cancel_and_close_slot(&slot, true)
			if valid_handle(slot.event) {
				windows.CloseHandle(slot.event)
				slot.event = nil
			}
		}
		free(slots)
	}

	s.pipe_name_w = ep.pipe_name_w
	s.expected_sid = ep.user_sid
	s.expected_sid_len = ep.user_sid_len
	s.sd = sd
	s.reply_event = reply_ev
	s.slots = slots
	s.allocator = context.allocator

	for i in 0 ..< MAX_CLIENTS {
		ev := windows.CreateEventW(nil, windows.TRUE, windows.FALSE, nil)
		if !valid_handle(ev) {return Server{}, "cannot create pipe event"}
		slots[i].event = ev
		ok, arm_err := arm_slot(&s, &slots[i], i == 0)
		if !ok {return Server{}, arm_err}
	}

	s.open = true
	return s, ""
}

close :: proc(s: ^Server) {
	if s == nil || !s.open {return}
	s.open = false
	if s.slots != nil {
		for &slot in s.slots {
			cancel_and_close_slot(&slot, true)
			if valid_handle(slot.event) {
				windows.CloseHandle(slot.event)
				slot.event = nil
			}
		}
		free(s.slots, s.allocator)
		s.slots = nil
	}
	if valid_handle(s.reply_event) {
		windows.CloseHandle(s.reply_event)
		s.reply_event = nil
	}
	if s.sd != nil {
		windows.LocalFree(s.sd)
		s.sd = nil
	}
	s.pipe_name_w = {}
	s.expected_sid = {}
	s.expected_sid_len = 0
	s.next_slot = 0
}

discard_request :: proc(req: ^Request) {
	if req == nil || !req.open {return}
	// Close without DisconnectNamedPipe so any reply already buffered in the
	// pipe queue remains readable by the client until it observes EOF.
	if valid_handle(req.pipe) {
		windows.CloseHandle(req.pipe)
	}
	req.pipe = windows.INVALID_HANDLE_VALUE
	req.open = false
}

// Strictly nonblocking on the UI thread: polls overlapped connect/read state
// with zero wait, enforces slow-peer timeouts and peer SID checks, and refills
// listening instances on handoff.
accept_request :: proc(s: ^Server, buf: []byte) -> (Request, int, string) {
	empty := Request {
		pipe = windows.INVALID_HANDLE_VALUE,
	}
	if s == nil || !s.open || s.slots == nil {return empty, 0, "server not open"}

	now := time.tick_now()
	expected_sid := windows.PSID(raw_data(s.expected_sid[:]))

	for &slot in s.slots {
		if slot.state == .Empty {
			_, _ = arm_slot(s, &slot, false)
			continue
		}
		if slot.state == .Connecting {
			transferred: windows.DWORD
			if windows.GetOverlappedResult(slot.pipe, &slot.ov, &transferred, windows.FALSE) {
				slot.io_pending = false
				slot.state = .Reading
				slot.started = now
				slot.got = 0
				slot.expected = 0
				slot.peer_verified = false
			} else {
				code := windows.GetLastError()
				if code == ERROR_IO_INCOMPLETE || code == windows.ERROR_IO_PENDING {
					continue
				}
				cancel_and_close_slot(&slot, true)
				_, _ = arm_slot(s, &slot, false)
				continue
			}
		}
		if slot.state == .Reading {
			if time.tick_diff(slot.started, now) > SLOW_PEER_TIMEOUT {
				cancel_and_close_slot(&slot, true)
				_, _ = arm_slot(s, &slot, false)
				continue
			}
			if !slot.peer_verified {
				switch check_peer_via_pid(slot.pipe, expected_sid) {
				case .Match:
					slot.peer_verified = true
				case .Mismatch:
					cancel_and_close_slot(&slot, true)
					_, _ = arm_slot(s, &slot, false)
					continue
				case .Inconclusive:
				// Defer to post-read impersonation check before delivery.
				}
			}
		}
	}

	for k in 0 ..< MAX_CLIENTS {
		idx := (s.next_slot + k) % MAX_CLIENTS
		slot := &s.slots[idx]
		if slot.state != .Reading {continue}

		ready, err := drain_slot(slot, expected_sid)
		if err != "" {
			cancel_and_close_slot(slot, true)
			_, _ = arm_slot(s, slot, false)
			continue
		}
		if !ready {continue}

		n := slot.expected
		if len(buf) < n {
			cancel_and_close_slot(slot, true)
			_, _ = arm_slot(s, slot, false)
			return empty, 0, "buffer too small"
		}
		copy(buf[:n], slot.buf[HEADER_SIZE:HEADER_SIZE + n])
		req := Request {
			pipe = slot.pipe,
			open = true,
		}
		slot.pipe = windows.INVALID_HANDLE_VALUE
		slot.state = .Empty
		slot.io_pending = false
		slot.peer_verified = false
		slot.got = 0
		slot.expected = 0
		s.next_slot = (idx + 1) % MAX_CLIENTS
		_, _ = arm_slot(s, slot, false)
		return req, n, ""
	}
	return empty, 0, ""
}

// Strictly nonblocking: never waits or sleeps on the UI thread.
respond :: proc(s: ^Server, req: ^Request, data: []byte) -> string {
	if req == nil || !req.open || !valid_handle(req.pipe) {return "invalid request"}
	defer discard_request(req)
	if s == nil || !s.open || !valid_handle(s.reply_event) {return "server not open"}
	if len(data) > MAX_MESSAGE {return "message exceeds 8192 bytes"}

	frame: [HEADER_SIZE + MAX_MESSAGE]byte
	frame[0] = byte(len(data) >> 8)
	frame[1] = byte(len(data) & 0xff)
	copy(frame[HEADER_SIZE:], data)
	total := HEADER_SIZE + len(data)

	for sent := 0; sent < total; {
		left := total - sent
		ov := windows.OVERLAPPED {
			hEvent = s.reply_event,
		}
		_ = windows.ResetEvent(s.reply_event)
		ok := windows.WriteFile(req.pipe, raw_data(frame[sent:]), windows.DWORD(left), nil, &ov)
		written: windows.DWORD
		if ok {
			if !windows.GetOverlappedResult(req.pipe, &ov, &written, windows.FALSE) {
				return map_io_error(windows.GetLastError())
			}
			if written == 0 {return "connection closed"}
			sent += int(written)
			continue
		}
		code := windows.GetLastError()
		if code == windows.ERROR_IO_PENDING {
			// Nonblocking poll: if the write did not complete immediately into
			// the kernel pipe buffer, cancel and fail fast under backpressure.
			if windows.GetOverlappedResult(req.pipe, &ov, &written, windows.FALSE) {
				if written == 0 {return "connection closed"}
				sent += int(written)
				continue
			}
			_ = windows.CancelIoEx(req.pipe, &ov)
			if windows.GetOverlappedResult(req.pipe, &ov, &written, windows.TRUE) {
				if written > 0 {
					sent += int(written)
					continue
				}
			} else if cancel_err := windows.GetLastError(); cancel_err != ERROR_OPERATION_ABORTED {
				return map_io_error(cancel_err)
			}
			return "peer not ready"
		}
		return map_io_error(code)
	}
	return ""
}

call :: proc(root: string, data: []byte) -> ([]byte, string) {
	return call_timeout(root, data, DEFAULT_TIMEOUT)
}

call_timeout :: proc(root: string, data: []byte, timeout: time.Duration) -> ([]byte, string) {
	if len(data) < 1 || len(data) > MAX_MESSAGE {return nil, "message must be 1..8192 bytes"}
	if timeout <= 0 || timeout > MAX_TIMEOUT {return nil, "invalid timeout"}

	ep, ep_err := resolve_endpoint(root)
	if ep_err != "" {return nil, ep_err}

	deadline := time.tick_add(time.tick_now(), timeout)
	pipe_wname := windows.LPCWSTR(raw_data(ep.pipe_name_w[:]))
	pipe, conn_err := connect_pipe_deadline(pipe_wname, deadline)
	if conn_err != "" {return nil, conn_err}
	defer windows.CloseHandle(pipe)

	my_sid := windows.PSID(raw_data(ep.user_sid[:]))
	if auth_err := verify_server_peer(pipe, my_sid); auth_err != "" {
		return nil, auth_err
	}

	ev := windows.CreateEventW(nil, windows.TRUE, windows.FALSE, nil)
	if !valid_handle(ev) {return nil, "cannot create ipc event"}
	defer windows.CloseHandle(ev)

	frame: [HEADER_SIZE + MAX_MESSAGE]byte
	frame[0] = byte(len(data) >> 8)
	frame[1] = byte(len(data) & 0xff)
	copy(frame[HEADER_SIZE:], data)
	if err := write_all_deadline(pipe, ev, frame[:HEADER_SIZE + len(data)], deadline); err != "" {
		return nil, err
	}

	hdr: [HEADER_SIZE]byte
	if err := read_exact_deadline(pipe, ev, hdr[:], deadline); err != "" {return nil, err}
	resp_len := int(hdr[0]) << 8 | int(hdr[1])
	if resp_len > MAX_MESSAGE {return nil, "invalid response size"}
	out := make([]byte, resp_len)
	if resp_len > 0 {
		if err := read_exact_deadline(pipe, ev, out, deadline); err != "" {
			delete(out)
			return nil, err
		}
	}
	return out, ""
}

@(private = "file")
valid_handle :: proc(h: windows.HANDLE) -> bool {
	return h != nil && h != windows.INVALID_HANDLE_VALUE
}

@(private = "file")
clean_dir_path :: proc(path: string) -> string {
	s := path
	for {
		for len(s) > 1 && (s[len(s) - 1] == '/' || s[len(s) - 1] == '\\') {
			// Preserve drive root "C:\" or "C:/" and extended prefix "\\?\C:\".
			if len(s) == 3 && s[1] == ':' {break}
			if len(s) == 7 &&
			   s[0] == '\\' &&
			   s[1] == '\\' &&
			   (s[2] == '?' || s[2] == '.') &&
			   s[3] == '\\' &&
			   s[5] == ':' {
				break
			}
			s = s[:len(s) - 1]
		}
		if len(s) >= 2 && (s[len(s) - 2] == '/' || s[len(s) - 2] == '\\') && s[len(s) - 1] == '.' {
			// Keep drive root separator when trimming "C:\." -> "C:\".
			if len(s) == 4 && s[1] == ':' {
				s = s[:3]
				return s
			}
			if len(s) == 8 &&
			   s[0] == '\\' &&
			   s[1] == '\\' &&
			   (s[2] == '?' || s[2] == '.') &&
			   s[3] == '\\' &&
			   s[5] == ':' {
				s = s[:7]
				return s
			}
			s = s[:len(s) - 2]
			if s == "" {return "\\"}
			continue
		}
		return s
	}
}

@(private = "file")
query_dir_identity :: proc(root: string) -> (Dir_Identity, string) {
	clean := clean_dir_path(root)
	if clean == "" || strings.contains(clean, "\x00") {
		return {}, "invalid directory path"
	}

	wpath := windows.utf8_to_utf16(clean, context.allocator)
	if wpath == nil {return {}, "invalid directory path"}
	defer delete(wpath)

	h := windows.CreateFileW(
		windows.LPCWSTR(raw_data(wpath)),
		FILE_READ_ATTRIBUTES,
		windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE | windows.FILE_SHARE_DELETE,
		nil,
		windows.OPEN_EXISTING,
		windows.FILE_FLAG_BACKUP_SEMANTICS | windows.FILE_FLAG_OPEN_REPARSE_POINT,
		nil,
	)
	if !valid_handle(h) {
		switch windows.GetLastError() {
		case windows.ERROR_FILE_NOT_FOUND, windows.ERROR_PATH_NOT_FOUND:
			return {}, "directory missing"
		case windows.ERROR_ACCESS_DENIED:
			return {}, "cannot access directory"
		case:
			return {}, "cannot open directory"
		}
	}
	defer windows.CloseHandle(h)

	bhfi: windows.BY_HANDLE_FILE_INFORMATION
	if !windows.GetFileInformationByHandle(h, &bhfi) {
		return {}, "cannot stat project directory"
	}
	if (bhfi.dwFileAttributes & windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return {}, "directory is symlinked"
	}
	if (bhfi.dwFileAttributes & windows.FILE_ATTRIBUTE_DIRECTORY) == 0 {
		return {}, "path is not a directory"
	}

	fid: windows.FILE_ID_INFO
	if windows.GetFileInformationByHandleEx(h, .FileIdInfo, &fid, size_of(fid)) {
		return Dir_Identity {
				volume = u64(fid.VolumeSerialNumber),
				id_lo = bytes_to_u64le(fid.FileId.Identifier[0:8]),
				id_hi = bytes_to_u64le(fid.FileId.Identifier[8:16]),
				is_128 = true,
			},
			""
	}

	return Dir_Identity {
			volume = u64(bhfi.dwVolumeSerialNumber),
			id_lo = (u64(bhfi.nFileIndexHigh) << 32) | u64(bhfi.nFileIndexLow),
			id_hi = 0,
			is_128 = false,
		},
		""
}

@(private = "file")
bytes_to_u64le :: proc(b: []windows.BYTE) -> u64 {
	return(
		u64(b[0]) |
		(u64(b[1]) << 8) |
		(u64(b[2]) << 16) |
		(u64(b[3]) << 24) |
		(u64(b[4]) << 32) |
		(u64(b[5]) << 40) |
		(u64(b[6]) << 48) |
		(u64(b[7]) << 56) \
	)
}

@(private = "file")
query_token_user_sid :: proc(
	token: windows.HANDLE,
	dst: ^[windows.SECURITY_MAX_SID_SIZE]byte,
) -> (
	windows.DWORD,
	bool,
) {
	buf: [256]byte
	needed: windows.DWORD
	if !windows.GetTokenInformation(token, .TokenUser, raw_data(buf[:]), size_of(buf), &needed) {
		if windows.GetLastError() != ERROR_INSUFFICIENT_BUFFER || needed == 0 || needed > 4096 {
			return 0, false
		}
		dyn, err := make([]byte, int(needed))
		if err != nil {return 0, false}
		defer delete(dyn)
		if !windows.GetTokenInformation(token, .TokenUser, raw_data(dyn), needed, &needed) {
			return 0, false
		}
		tu := (^windows.TOKEN_USER)(raw_data(dyn))
		return copy_sid_into(windows.PSID(tu.User.Sid), dst)
	}
	tu := (^windows.TOKEN_USER)(raw_data(buf[:]))
	return copy_sid_into(windows.PSID(tu.User.Sid), dst)
}

@(private = "file")
copy_sid_into :: proc(
	src: windows.PSID,
	dst: ^[windows.SECURITY_MAX_SID_SIZE]byte,
) -> (
	windows.DWORD,
	bool,
) {
	if src == nil || !IsValidSid(src) {return 0, false}
	n := GetLengthSid(src)
	if n == 0 || n > windows.SECURITY_MAX_SID_SIZE {return 0, false}
	if !CopySid(n, windows.PSID(raw_data(dst[:])), src) {return 0, false}
	return n, true
}

@(private = "file")
current_user_sid :: proc(dst: ^[windows.SECURITY_MAX_SID_SIZE]byte) -> (windows.DWORD, bool) {
	token: windows.HANDLE
	if !windows.OpenProcessToken(windows.GetCurrentProcess(), windows.TOKEN_QUERY, &token) {
		return 0, false
	}
	defer windows.CloseHandle(token)
	return query_token_user_sid(token, dst)
}

@(private = "file")
current_session_id :: proc() -> (windows.DWORD, bool) {
	session_id: windows.DWORD
	if !ProcessIdToSessionId(windows.GetCurrentProcessId(), &session_id) {
		return 0, false
	}
	return session_id, true
}

@(private = "file")
resolve_endpoint :: proc(root: string) -> (Endpoint, string) {
	ep := Endpoint{}
	dir_id, dir_err := query_dir_identity(root)
	if dir_err != "" {return ep, dir_err}

	sid_len, sid_ok := current_user_sid(&ep.user_sid)
	if !sid_ok {return ep, "cannot query current user sid"}
	ep.user_sid_len = sid_len

	session_id, sess_ok := current_session_id()
	if !sess_ok {return ep, "cannot query desktop session id"}

	digest: [sha2.DIGEST_SIZE_256]byte
	hctx: sha2.Context_256
	sha2.init_256(&hctx)
	sha2.update(&hctx, ep.user_sid[:sid_len])
	sha2.final(&hctx, digest[:])

	hex_chars := "0123456789abcdef"
	sid_hex: [sha2.DIGEST_SIZE_256 * 2]byte
	for b, i in digest {
		sid_hex[2 * i] = hex_chars[b >> 4]
		sid_hex[2 * i + 1] = hex_chars[b & 0xf]
	}

	kind := 1 if dir_id.is_128 else 0
	ascii_buf: [PIPE_NAME_CAP]byte
	name := fmt.bprintf(
		ascii_buf[:len(ascii_buf) - 1],
		`\\.\pipe\sig-%s-%x-%d-%x-%x-%x`,
		string(sid_hex[:]),
		u64(session_id),
		kind,
		dir_id.volume,
		dir_id.id_hi,
		dir_id.id_lo,
	)
	if len(name) == 0 || len(name) >= PIPE_NAME_CAP {
		return Endpoint{}, "pipe name exceeds limit"
	}
	for i in 0 ..< len(name) {
		ep.pipe_name_w[i] = u16(name[i])
	}
	ep.pipe_name_w[len(name)] = 0
	return ep, ""
}

@(private = "file")
build_owner_security_descriptor :: proc(
	owner_sid: windows.PSID,
) -> (
	windows.PSECURITY_DESCRIPTOR,
	string,
) {
	sid_w: windows.LPWSTR
	if !ConvertSidToStringSidW(owner_sid, &sid_w) || sid_w == nil {
		return nil, "cannot format owner sid"
	}
	defer windows.LocalFree(sid_w)

	sid_ptr := ([^]u16)(sid_w)
	sid_len := 0
	for sid_len < 240 && sid_ptr[sid_len] != 0 {
		sid_len += 1
	}
	if sid_len == 0 || sid_ptr[sid_len] != 0 {
		return nil, "owner sid string too long"
	}

	// Explicit owner plus a protected DACL. An elevated token's default
	// owner can be a group, but clients verify the individual user SID.
	sddl: [512]u16
	pos := 0
	for prefix in ([2]string{"O:", "D:P(A;;GA;;;"}) {
		for ch in prefix {
			sddl[pos] = u16(ch)
			pos += 1
		}
		pos += copy(sddl[pos:], sid_ptr[:sid_len])
	}
	sddl[pos] = u16(')')
	pos += 1
	sddl[pos] = 0

	sd: windows.PSECURITY_DESCRIPTOR
	if !ConvertStringSecurityDescriptorToSecurityDescriptorW(
		   windows.LPCWSTR(raw_data(sddl[:])),
		   SDDL_REVISION_1,
		   &sd,
		   nil,
	   ) ||
	   sd == nil {
		return nil, "cannot build pipe security descriptor"
	}
	return sd, ""
}

@(private = "file")
arm_slot :: proc(s: ^Server, slot: ^Slot, first: bool) -> (bool, string) {
	if !valid_handle(slot.event) || s.sd == nil {
		return false, "cannot initialize pipe slot"
	}
	_ = windows.ResetEvent(slot.event)

	open_mode := windows.PIPE_ACCESS_DUPLEX | windows.FILE_FLAG_OVERLAPPED
	if first {
		open_mode |= windows.FILE_FLAG_FIRST_PIPE_INSTANCE
	}
	pipe_mode :=
		windows.PIPE_TYPE_BYTE |
		windows.PIPE_READMODE_BYTE |
		windows.PIPE_WAIT |
		windows.PIPE_REJECT_REMOTE_CLIENTS

	sa := windows.SECURITY_ATTRIBUTES {
		nLength              = size_of(windows.SECURITY_ATTRIBUTES),
		lpSecurityDescriptor = s.sd,
		bInheritHandle       = windows.FALSE,
	}

	h := windows.CreateNamedPipeW(
		windows.LPCWSTR(raw_data(s.pipe_name_w[:])),
		open_mode,
		pipe_mode,
		PIPE_UNLIMITED_INSTANCES,
		PIPE_BUF_SIZE,
		PIPE_BUF_SIZE,
		0,
		&sa,
	)
	if !valid_handle(h) {
		if first && windows.GetLastError() == windows.ERROR_ACCESS_DENIED {
			return false, "session already active"
		}
		return false, "cannot create session pipe"
	}

	slot.ov = {
		hEvent = slot.event,
	}
	ok := windows.ConnectNamedPipe(h, &slot.ov)
	if ok {
		slot.pipe = h
		slot.state = .Reading
		slot.io_pending = false
		slot.peer_verified = false
		slot.started = time.tick_now()
		slot.got = 0
		slot.expected = 0
		return true, ""
	}
	code := windows.GetLastError()
	if code == windows.ERROR_IO_PENDING {
		slot.pipe = h
		slot.state = .Connecting
		slot.io_pending = true
		slot.peer_verified = false
		slot.got = 0
		slot.expected = 0
		return true, ""
	}
	if code == windows.ERROR_PIPE_CONNECTED {
		slot.pipe = h
		slot.state = .Reading
		slot.io_pending = false
		slot.peer_verified = false
		slot.started = time.tick_now()
		slot.got = 0
		slot.expected = 0
		return true, ""
	}
	windows.CloseHandle(h)
	return false, "cannot listen on session pipe"
}

@(private = "file")
cancel_and_close_slot :: proc(slot: ^Slot, disconnect: bool) {
	if valid_handle(slot.pipe) {
		if slot.io_pending {
			_ = windows.CancelIoEx(slot.pipe, &slot.ov)
			transferred: windows.DWORD
			_ = windows.GetOverlappedResult(slot.pipe, &slot.ov, &transferred, windows.TRUE)
			slot.io_pending = false
		}
		if disconnect {
			_ = windows.DisconnectNamedPipe(slot.pipe)
		}
		windows.CloseHandle(slot.pipe)
		slot.pipe = windows.INVALID_HANDLE_VALUE
	}
	slot.state = .Empty
	slot.io_pending = false
	slot.peer_verified = false
	slot.got = 0
	slot.expected = 0
}

@(private = "file")
verify_process_sid :: proc(pid: windows.ULONG, expected_sid: windows.PSID) -> Peer_Check {
	if pid == 0 {return .Inconclusive}
	proc_h := windows.OpenProcess(
		windows.PROCESS_QUERY_LIMITED_INFORMATION,
		windows.FALSE,
		windows.DWORD(pid),
	)
	if !valid_handle(proc_h) {return .Inconclusive}
	defer windows.CloseHandle(proc_h)

	tok: windows.HANDLE
	if !windows.OpenProcessToken(proc_h, windows.TOKEN_QUERY, &tok) {
		return .Inconclusive
	}
	defer windows.CloseHandle(tok)

	peer_sid: [windows.SECURITY_MAX_SID_SIZE]byte
	if _, ok := query_token_user_sid(tok, &peer_sid); !ok {
		return .Inconclusive
	}
	if EqualSid(windows.PSID(raw_data(peer_sid[:])), expected_sid) {
		return .Match
	}
	return .Mismatch
}

@(private = "file")
check_peer_via_pid :: proc(pipe: windows.HANDLE, expected_sid: windows.PSID) -> Peer_Check {
	pid: windows.ULONG
	if !GetNamedPipeClientProcessId(pipe, &pid) {return .Inconclusive}
	return verify_process_sid(pid, expected_sid)
}

@(private = "file")
check_peer_via_impersonation :: proc(
	pipe: windows.HANDLE,
	expected_sid: windows.PSID,
) -> Peer_Check {
	if !ImpersonateNamedPipeClient(pipe) {return .Inconclusive}
	tok: windows.HANDLE
	got_tok := windows.OpenThreadToken(
		windows.GetCurrentThread(),
		windows.TOKEN_QUERY,
		windows.TRUE,
		&tok,
	)
	_ = RevertToSelf()
	if !got_tok {return .Inconclusive}
	defer windows.CloseHandle(tok)

	peer_sid: [windows.SECURITY_MAX_SID_SIZE]byte
	if _, ok := query_token_user_sid(tok, &peer_sid); !ok {
		return .Inconclusive
	}
	if EqualSid(windows.PSID(raw_data(peer_sid[:])), expected_sid) {
		return .Match
	}
	return .Mismatch
}

@(private = "file")
verify_server_peer :: proc(pipe: windows.HANDLE, expected_sid: windows.PSID) -> string {
	owner_sid: windows.PSID
	sd: windows.PSECURITY_DESCRIPTOR
	rc := GetSecurityInfo(
		pipe,
		SE_KERNEL_OBJECT,
		windows.OWNER_SECURITY_INFORMATION,
		&owner_sid,
		nil,
		nil,
		nil,
		&sd,
	)
	defer if sd != nil {windows.LocalFree(sd)}
	if rc != ERROR_SUCCESS || owner_sid == nil || !EqualSid(owner_sid, expected_sid) {
		return "session owned by another user"
	}

	server_pid: windows.ULONG
	if GetNamedPipeServerProcessId(pipe, &server_pid) {
		if verify_process_sid(server_pid, expected_sid) == .Mismatch {
			return "peer uid mismatch"
		}
	}
	return ""
}

@(private = "file")
drain_slot :: proc(slot: ^Slot, expected_sid: windows.PSID) -> (bool, string) {
	for _ in 0 ..< MAX_RECVS_PER_POLL {
		if slot.expected > 0 && slot.got == HEADER_SIZE + slot.expected {
			if !ensure_peer_verified(slot, expected_sid) {
				return false, "peer uid mismatch"
			}
			return true, ""
		}

		if slot.io_pending {
			transferred: windows.DWORD
			if !windows.GetOverlappedResult(slot.pipe, &slot.ov, &transferred, windows.FALSE) {
				code := windows.GetLastError()
				if code == ERROR_IO_INCOMPLETE || code == windows.ERROR_IO_PENDING {
					return false, ""
				}
				slot.io_pending = false
				return false, map_io_error(code)
			}
			slot.io_pending = false
			if transferred == 0 {return false, "peer closed"}
			if done, err := advance_slot_frame(slot, int(transferred)); err != "" {
				return false, err
			} else if done {
				if !ensure_peer_verified(slot, expected_sid) {
					return false, "peer uid mismatch"
				}
				return true, ""
			}
			continue
		}

		avail := len(slot.buf) - slot.got
		if avail <= 0 {return false, "oversized message"}
		slot.ov = {
			hEvent = slot.event,
		}
		_ = windows.ResetEvent(slot.event)
		ok := windows.ReadFile(
			slot.pipe,
			raw_data(slot.buf[slot.got:]),
			windows.DWORD(avail),
			nil,
			&slot.ov,
		)
		if ok {
			transferred: windows.DWORD
			if !windows.GetOverlappedResult(slot.pipe, &slot.ov, &transferred, windows.FALSE) {
				return false, map_io_error(windows.GetLastError())
			}
			if transferred == 0 {return false, "peer closed"}
			if done, err := advance_slot_frame(slot, int(transferred)); err != "" {
				return false, err
			} else if done {
				if !ensure_peer_verified(slot, expected_sid) {
					return false, "peer uid mismatch"
				}
				return true, ""
			}
			continue
		}
		code := windows.GetLastError()
		if code == windows.ERROR_IO_PENDING {
			slot.io_pending = true
			return false, ""
		}
		return false, map_io_error(code)
	}
	return false, ""
}

@(private = "file")
advance_slot_frame :: proc(slot: ^Slot, n: int) -> (bool, string) {
	slot.got += n
	if slot.expected == 0 && slot.got >= HEADER_SIZE {
		msg_len := int(slot.buf[0]) << 8 | int(slot.buf[1])
		if msg_len < 1 || msg_len > MAX_MESSAGE {return false, "invalid message length"}
		slot.expected = msg_len
	}
	if slot.expected > 0 {
		if slot.got > HEADER_SIZE + slot.expected {return false, "trailing request bytes"}
		if slot.got == HEADER_SIZE + slot.expected {return true, ""}
	}
	return false, ""
}

@(private = "file")
ensure_peer_verified :: proc(slot: ^Slot, expected_sid: windows.PSID) -> bool {
	if slot.peer_verified {return true}
	if check_peer_via_impersonation(slot.pipe, expected_sid) == .Match {
		slot.peer_verified = true
		return true
	}
	if check_peer_via_pid(slot.pipe, expected_sid) == .Match {
		slot.peer_verified = true
		return true
	}
	return false
}

@(private = "file")
remaining_ms :: proc(rem: time.Duration) -> windows.DWORD {
	return windows.DWORD(clamp(int(time.duration_milliseconds(rem)), 1, 60_000))
}

@(private = "file")
connect_pipe_deadline :: proc(
	pipe_wname: windows.LPCWSTR,
	deadline: time.Tick,
) -> (
	windows.HANDLE,
	string,
) {
	flags := windows.FILE_FLAG_OVERLAPPED | windows.SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION
	for {
		h := windows.CreateFileW(
			pipe_wname,
			windows.GENERIC_READ | windows.GENERIC_WRITE,
			0,
			nil,
			windows.OPEN_EXISTING,
			flags,
			nil,
		)
		if valid_handle(h) {return h, ""}

		code := windows.GetLastError()
		switch code {
		case windows.ERROR_FILE_NOT_FOUND:
			return windows.INVALID_HANDLE_VALUE, "no active session"
		case windows.ERROR_ACCESS_DENIED:
			return windows.INVALID_HANDLE_VALUE, "session owned by another user"
		case windows.ERROR_PIPE_BUSY:
			rem := time.tick_diff(time.tick_now(), deadline)
			if rem <= 0 {return windows.INVALID_HANDLE_VALUE, "ipc timeout"}
			if !windows.WaitNamedPipeW(pipe_wname, remaining_ms(rem)) {
				werr := windows.GetLastError()
				if werr == windows.ERROR_FILE_NOT_FOUND {
					return windows.INVALID_HANDLE_VALUE, "no active session"
				}
				if werr == ERROR_SEM_TIMEOUT {
					return windows.INVALID_HANDLE_VALUE, "ipc timeout"
				}
				if time.tick_diff(time.tick_now(), deadline) <= 0 {
					return windows.INVALID_HANDLE_VALUE, "ipc timeout"
				}
				time.sleep(time.Millisecond)
			}
		case:
			return windows.INVALID_HANDLE_VALUE, "cannot connect to session"
		}
	}
}

@(private = "file")
finish_overlapped :: proc(
	h: windows.HANDLE,
	ov: ^windows.OVERLAPPED,
	immediate_ok: windows.BOOL,
	deadline: time.Tick,
) -> (
	windows.DWORD,
	string,
) {
	transferred: windows.DWORD
	if immediate_ok {
		if windows.GetOverlappedResult(h, ov, &transferred, windows.FALSE) {
			return transferred, ""
		}
		return 0, map_io_error(windows.GetLastError())
	}
	code := windows.GetLastError()
	if code != windows.ERROR_IO_PENDING {
		return 0, map_io_error(code)
	}
	for {
		rem := time.tick_diff(time.tick_now(), deadline)
		if rem <= 0 {
			_ = windows.CancelIoEx(h, ov)
			_ = windows.GetOverlappedResult(h, ov, &transferred, windows.TRUE)
			return 0, "ipc timeout"
		}
		w := windows.WaitForSingleObject(ov.hEvent, remaining_ms(rem))
		if w == windows.WAIT_OBJECT_0 {
			if windows.GetOverlappedResult(h, ov, &transferred, windows.FALSE) {
				return transferred, ""
			}
			return 0, map_io_error(windows.GetLastError())
		}
		if w == windows.WAIT_TIMEOUT {continue}
		_ = windows.CancelIoEx(h, ov)
		_ = windows.GetOverlappedResult(h, ov, &transferred, windows.TRUE)
		return 0, "ipc wait failed"
	}
}

@(private = "file")
write_all_deadline :: proc(
	h: windows.HANDLE,
	ev: windows.HANDLE,
	data: []byte,
	deadline: time.Tick,
) -> string {
	for sent := 0; sent < len(data); {
		if time.tick_diff(time.tick_now(), deadline) <= 0 {return "ipc timeout"}
		ov := windows.OVERLAPPED {
			hEvent = ev,
		}
		_ = windows.ResetEvent(ev)
		ok := windows.WriteFile(
			h,
			raw_data(data[sent:]),
			windows.DWORD(len(data) - sent),
			nil,
			&ov,
		)
		n, err := finish_overlapped(h, &ov, ok, deadline)
		if err != "" {return err}
		if n == 0 {return "connection closed"}
		sent += int(n)
	}
	return ""
}

@(private = "file")
read_exact_deadline :: proc(
	h: windows.HANDLE,
	ev: windows.HANDLE,
	dst: []byte,
	deadline: time.Tick,
) -> string {
	for got := 0; got < len(dst); {
		if time.tick_diff(time.tick_now(), deadline) <= 0 {return "ipc timeout"}
		ov := windows.OVERLAPPED {
			hEvent = ev,
		}
		_ = windows.ResetEvent(ev)
		ok := windows.ReadFile(h, raw_data(dst[got:]), windows.DWORD(len(dst) - got), nil, &ov)
		n, err := finish_overlapped(h, &ov, ok, deadline)
		if err != "" {return err}
		if n == 0 {return "connection closed"}
		got += int(n)
	}
	return ""
}

@(private = "file")
map_io_error :: proc(code: windows.DWORD) -> string {
	switch code {
	case windows.ERROR_BROKEN_PIPE,
	     windows.ERROR_NO_DATA,
	     ERROR_PIPE_NOT_CONNECTED,
	     ERROR_BAD_PIPE,
	     ERROR_PIPE_LISTENING,
	     ERROR_OPERATION_ABORTED:
		return "connection closed"
	case:
		return "ipc io failed"
	}
}
