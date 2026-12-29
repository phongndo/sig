package ipc_tests

import "../../src/ipc"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
transport_request_encode_decode_all_ops :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	cases := []ipc.Transport_Request {
		{version = 1, request_id = "r-status", op = .Status},
		{version = 1, request_id = "r-play", op = .Play, expected_revision = 7},
		{version = 1, request_id = "r-pause", op = .Pause},
		{version = 1, request_id = "r-stop", op = .Stop, expected_revision = 0},
		{version = 1, request_id = "r-seek", op = .Seek, tick = 3840},
		{
			version = 1,
			request_id = "r-loop",
			op = .Loop,
			expected_revision = 12,
			start_tick = 960,
			end_tick = 7680,
		},
		{version = 1, request_id = "r-clear", op = .Clear},
		{version = 1, request_id = "r-click", op = .Click},
		{version = 1, request_id = "r-on", op = .Click, enabled = true, db = 0},
		{version = 1, request_id = "r-off", op = .Click, enabled = false, db = -60},
	}

	for want in cases {
		raw, enc_err := ipc.encode_request(want)
		testing.expect_value(t, enc_err, "")
		got, dec_err := ipc.decode_request(raw)
		testing.expect_value(t, dec_err, "")
		testing.expect_value(t, got, want)
	}
}

@(test)
transport_invalid_requests_rejected :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	bad := []string {
		// Malformed / wrong root / duplicate keys.
		"",
		"{",
		"[]",
		`{"version":1,"version":1,"request_id":"r1","op":"status"}`,
		// Version / op / request_id errors.
		`{"version":2,"request_id":"r1","op":"status"}`,
		`{"version":1.0,"request_id":"r1","op":"status"}`,
		`{"request_id":"r1","op":"status"}`,
		`{"version":1,"request_id":"","op":"status"}`,
		`{"version":1,"request_id":"bad\nctrl","op":"status"}`,
		`{"version":1,"request_id":"r1","op":"record"}`,
		`{"version":1,"request_id":"r1","op":"apply"}`,
		// Unknown / extra fields by op.
		`{"version":1,"request_id":"r1","op":"status","extra":1}`,
		`{"version":1,"request_id":"r1","op":"play","tick":0}`,
		`{"version":1,"request_id":"r1","op":"pause","start_tick":0,"end_tick":960}`,
		`{"version":1,"request_id":"r1","op":"stop","tick":960}`,
		`{"version":1,"request_id":"r1","op":"clear","start_tick":0,"end_tick":960}`,
		`{"version":1,"request_id":"r1","op":"click","enabled":1}`,
		`{"version":1,"request_id":"r1","op":"click","db":-7.0}`,
		`{"version":1,"request_id":"r1","op":"click","db":-61}`,
		`{"version":1,"request_id":"r1","op":"click","tick":0}`,
		`{"version":1,"request_id":"r1","op":"status","enabled":true}`,
		// Missing / invalid seek fields.
		`{"version":1,"request_id":"r1","op":"seek"}`,
		`{"version":1,"request_id":"r1","op":"seek","tick":-1}`,
		`{"version":1,"request_id":"r1","op":"seek","tick":1000000001}`,
		`{"version":1,"request_id":"r1","op":"seek","tick":1.5}`,
		`{"version":1,"request_id":"r1","op":"seek","tick":0,"start_tick":0}`,
		// Missing / invalid loop fields.
		`{"version":1,"request_id":"r1","op":"loop"}`,
		`{"version":1,"request_id":"r1","op":"loop","start_tick":960}`,
		`{"version":1,"request_id":"r1","op":"loop","start_tick":960,"end_tick":960}`,
		`{"version":1,"request_id":"r1","op":"loop","start_tick":960,"end_tick":480}`,
		`{"version":1,"request_id":"r1","op":"loop","start_tick":0,"end_tick":960,"tick":0}`,
		// Invalid expected_revision.
		`{"version":1,"request_id":"r1","op":"status","expected_revision":-1}`,
		`{"version":1,"request_id":"r1","op":"status","expected_revision":null}`,
		`{"version":1,"request_id":"r1","op":"status","expected_revision":"1"}`,
	}

	for raw, i in bad {
		_, err := ipc.decode_request(transmute([]byte)raw)
		testing.expectf(t, err != "", "bad request #%d accepted: %s", i, raw)
	}
}

@(test)
transport_response_roundtrip_and_untrusted_rejected :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	ok_resp := ipc.Transport_Response {
		version = 1,
		request_id = `req-"1"`,
		revision = 4,
		ok = true,
		has_state = true,
		state = {
			tick = 1920,
			frame = 48000,
			playing = true,
			range = ipc.Tick_Range{960, 7680},
			looping = true,
			sample_rate = 48000,
			duration_ticks = 30720,
			device = "MacBook Pro Speakers",
			click = ipc.Click_State{true, -18},
			grid = ipc.Transport_Grid{480, 3360},
		},
	}
	raw_ok, enc_err := ipc.encode_response(ok_resp)
	testing.expect_value(t, enc_err, "")
	got_ok, dec_err := ipc.decode_response(raw_ok)
	testing.expect_value(t, dec_err, "")
	testing.expect_value(t, got_ok, ok_resp)

	for grid in ([3]ipc.Transport_Grid{{0, 0}, {960, 480}, {480, 3361}}) {
		bad := ok_resp
		bad.state.grid = grid
		_, why := ipc.encode_response(bad)
		testing.expect(t, why != "")
	}

	// Null range + idle device (sample_rate 0, device "") + failed response with no state.
	idle_resp := ipc.Transport_Response {
		version = 1,
		request_id = "req-2",
		revision = 0,
		ok = true,
		has_state = true,
		state = {duration_ticks = 3840},
	}
	raw_idle, e2 := ipc.encode_response(idle_resp)
	testing.expect_value(t, e2, "")
	got_idle, d2 := ipc.decode_response(raw_idle)
	testing.expect_value(t, d2, "")
	testing.expect_value(t, got_idle, idle_resp)

	fail_resp := ipc.Transport_Response {
		version    = 1,
		request_id = "req-3",
		revision   = 4,
		ok         = false,
		error      = "expected revision 3, found 4",
	}
	raw_fail, e3 := ipc.encode_response(fail_resp)
	testing.expect_value(t, e3, "")
	got_fail, d3 := ipc.decode_response(raw_fail)
	testing.expect_value(t, d3, "")
	testing.expect_value(t, got_fail, fail_resp)

	valid_state :: `{"tick":0,"frame":0,"playing":false,"range":null,"looping":false,"sample_rate":48000,"duration_ticks":3840,"device":"CoreAudio"}`
	valid_response :=
		`{"version":1,"request_id":"r","revision":0,"ok":true,"state":` + valid_state + "}"
	_, accepted := ipc.decode_response(transmute([]byte)valid_response)
	testing.expect_value(t, accepted, "")
	bad := []string {
		"",
		"{",
		`{"version":2,"request_id":"r","revision":0,"ok":true,"state":` + valid_state + "}",
		`{"version":1,"request_id":"r","revision":0,"ok":true,"ok":true,"state":` + valid_state + "}",
		`{"version":1,"request_id":"r","revision":0,"ok":true}`,
		`{"version":1,"request_id":"r","revision":0,"ok":true,"error":"boom","state":` + valid_state + "}",
		`{"version":1,"request_id":"r","revision":0,"ok":true,"extra":1,"state":` + valid_state + "}",
		`{"version":1,"request_id":"r","revision":-1,"ok":true,"state":` + valid_state + "}",
		`{"version":1,"request_id":"r","revision":0,"ok":false}`,
		`{"version":1,"request_id":"r","revision":0,"ok":false,"error":""}`,
		`{"version":1,"request_id":"r","revision":0,"ok":false,"error":"bad\nerr"}`,
		// Invalid state fields.
		`{"version":1,"request_id":"r","revision":0,"ok":true,"state":{"tick":0,"frame":0,"playing":false,"range":null,"looping":false,"sample_rate":48000,"duration_ticks":3840,"device":"","click":{"enabled":1,"db":-8}}}`,
		`{"version":1,"request_id":"r","revision":0,"ok":true,"state":{"tick":0,"frame":0,"playing":false,"range":null,"looping":false,"sample_rate":48000,"duration_ticks":3840,"device":"","click":{"enabled":true,"db":-61}}}`,
		`{"version":1,"request_id":"r","revision":0,"ok":true,"state":{"tick":-1,"frame":0,"playing":false,"range":null,"looping":false,"sample_rate":48000,"duration_ticks":3840,"device":""}}`,
		`{"version":1,"request_id":"r","revision":0,"ok":true,"state":{"tick":0,"frame":0,"playing":false,"range":{"start_tick":960,"end_tick":960},"looping":false,"sample_rate":48000,"duration_ticks":3840,"device":""}}`,
		`{"version":1,"request_id":"r","revision":0,"ok":true,"state":{"tick":0,"frame":0,"playing":false,"range":{"start_tick":0,"end_tick":960,"x":1},"looping":false,"sample_rate":48000,"duration_ticks":3840,"device":""}}`,
		`{"version":1,"request_id":"r","revision":0,"ok":true,"state":{"tick":0,"frame":0,"playing":false,"range":null,"looping":false,"sample_rate":1000,"duration_ticks":3840,"device":""}}`,
		`{"version":1,"request_id":"r","revision":0,"ok":true,"state":{"tick":0,"frame":0,"playing":false,"range":null,"looping":false,"sample_rate":48000,"duration_ticks":3840,"device":"bad\x07dev"}}`,
		`{"version":1,"request_id":"r","revision":0,"ok":true,"state":{"tick":0,"frame":0,"playing":false,"range":null,"looping":false,"sample_rate":48000,"duration_ticks":3840,"device":"","extra":1}}`,
	}
	for raw, i in bad {
		_, err := ipc.decode_response(transmute([]byte)raw)
		testing.expectf(t, err != "", "untrusted response #%d accepted: %s", i, raw)
	}
}

@(test)
transport_end_to_end_call_and_untrusted_server_reply :: proc(t: ^testing.T) {
	tmp, err := os.mkdir_temp("", "sig-ipc-tr-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		os.remove_all(tmp)
		delete(tmp)
	}

	root := fmt.aprintf("%s/session.sigproj", tmp)
	defer delete(root)
	testing.expect(t, os.mkdir(root) == nil)

	s, l_err := ipc.listen(root)
	testing.expect_value(t, l_err, "")
	if l_err != "" {return}
	defer ipc.close(&s)

	// 1. Valid typed roundtrip over real local IPC (verifies 0 leaks on default heap allocator).
	Call_Job :: struct {
		root:   string,
		req:    ipc.Transport_Request,
		ok:     bool,
		rev:    int,
		rng:    Maybe(ipc.Tick_Range),
		dev_ok: bool,
		err:    string,
	}
	job := Call_Job {
		root = root,
		req = {
			version = ipc.TRANSPORT_VERSION,
			request_id = "cli-loop-1",
			op = .Loop,
			expected_revision = 3,
			start_tick = 3840,
			end_tick = 11520,
		},
	}
	th := thread.create_and_start_with_poly_data(&job, proc(j: ^Call_Job) {
		resp, err := ipc.call_transport(j.root, j.req)
		defer ipc.destroy_response(&resp)
		j.err = err
		j.ok = resp.ok
		j.rev = resp.revision
		j.rng = resp.state.range
		j.dev_ok = resp.state.device == "Studio Out"
	})

	deadline := time.tick_add(time.tick_now(), time.Second)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		raw_req, treq, got, a_err := ipc.accept_transport(&s)
		if a_err != "" || !got {
			time.sleep(2 * time.Millisecond)
			continue
		}
		defer ipc.destroy_request(&treq)
		testing.expect_value(t, treq.op, ipc.Transport_Op.Loop)
		testing.expect_value(t, treq.start_tick, 3840)
		testing.expect_value(t, treq.end_tick, 11520)
		r_err := ipc.respond_transport(
			&s,
			&raw_req,
			{
				version = ipc.TRANSPORT_VERSION,
				request_id = treq.request_id,
				revision = 3,
				ok = true,
				has_state = true,
				state = {
					tick = 3840,
					frame = 96000,
					playing = true,
					range = ipc.Tick_Range{treq.start_tick, treq.end_tick},
					looping = true,
					sample_rate = 48000,
					duration_ticks = 30720,
					device = "Studio Out",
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
	testing.expect_value(t, job.rev, 3)
	testing.expect_value(t, job.rng, Maybe(ipc.Tick_Range)(ipc.Tick_Range{3840, 11520}))
	testing.expect(t, job.dev_ok)

	// 2. Malformed raw client request gets structured ok:false error reply from accept_transport.
	Raw_Job :: struct {
		root:   string,
		err:    string,
		got_ok: bool,
	}
	rjob := Raw_Job {
		root = root,
	}
	rth := thread.create_and_start_with_poly_data(&rjob, proc(j: ^Raw_Job) {
		raw, err := ipc.call(
			j.root,
			transmute([]byte)string(`{"version":1,"request_id":"bad1","op":"play","tick":0}`),
		)
		defer delete(raw)
		j.err = err
		if err == "" {
			resp, d_err := ipc.decode_response(raw)
			defer ipc.destroy_response(&resp)
			j.got_ok = d_err == "" && !resp.ok && resp.error != ""
		}
	})
	deadline = time.tick_add(time.tick_now(), time.Second)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		_, _, got, a_err := ipc.accept_transport(&s)
		if a_err != "" {
			testing.expect(t, !got)
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	thread.join(rth)
	thread.destroy(rth)
	testing.expect_value(t, rjob.err, "")
	testing.expect(t, rjob.got_ok)

	// 3. Untrusted server returning mismatched request_id or corrupt JSON is rejected by call_transport.
	bad_replies := []string {
		`not json`,
		`{"version":1,"request_id":"wrong-id","revision":1,"ok":true,"state":{"tick":0,"frame":0,"playing":false,"range":null,"looping":false,"sample_rate":48000,"duration_ticks":3840,"device":""}}`,
	}
	for reply in bad_replies {
		bad_job := Call_Job {
			root = root,
			req = {version = 1, request_id = "expected-id", op = .Status},
		}
		bth := thread.create_and_start_with_poly_data(&bad_job, proc(j: ^Call_Job) {
			resp, err := ipc.call_transport(j.root, j.req, 500 * time.Millisecond)
			defer ipc.destroy_response(&resp)
			j.err = err
		})
		buf: [ipc.MAX_MESSAGE]byte
		deadline = time.tick_add(time.tick_now(), time.Second)
		for time.tick_diff(time.tick_now(), deadline) > 0 {
			raw_req, n, _ := ipc.accept_request(&s, buf[:])
			if n == 0 {
				time.sleep(2 * time.Millisecond)
				continue
			}
			_ = ipc.respond(&s, &raw_req, transmute([]byte)reply)
			break
		}
		thread.join(bth)
		thread.destroy(bth)
		testing.expect(t, bad_job.err != "")
	}
}
