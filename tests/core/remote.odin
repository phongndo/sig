package core_tests

import "../../src/api"
import "../../src/ipc"
import "core:encoding/json"
import vm "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
parse_obj :: proc(t: ^testing.T, raw: string) -> json.Object {
	val, err := json.parse(transmute([]byte)raw, .JSON, true)
	testing.expect_value(t, err, json.Error.None)
	obj, ok := val.(json.Object)
	testing.expect(t, ok)
	return obj
}

@(private = "file")
expect_error_code :: proc(
	t: ^testing.T,
	data: []byte,
	ok: bool,
	want_code: string,
) -> json.Object {
	testing.expect(t, !ok)
	val, err := json.parse(data, .JSON, true)
	testing.expect_value(t, err, json.Error.None)
	obj, is_obj := val.(json.Object)
	testing.expect(t, is_obj)
	ok_v, ok_ok := obj["ok"].(bool)
	testing.expect(t, ok_ok && !ok_v)
	err_obj, err_ok := obj["error"].(json.Object)
	testing.expect(t, err_ok)
	code, c_ok := err_obj["code"].(string)
	msg, m_ok := err_obj["message"].(string)
	testing.expect(t, c_ok && code == want_code)
	testing.expect(t, m_ok && len(msg) > 0)
	return obj
}

@(test)
remote_transport_rejects_malformed_and_missing_server :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	dir, mk_err := os.mkdir_temp("", "sig-remote-*", context.allocator)
	if !testing.expect(t, mk_err == nil) {return}
	defer os.remove_all(dir)

	// Nil object and empty root rejected as invalid.
	d0, ok0 := api.transport(dir, nil)
	expect_error_code(t, d0, ok0, "invalid")
	d1, ok1 := api.transport("", parse_obj(t, `{"op":"status"}`))
	expect_error_code(t, d1, ok1, "invalid")

	bad_cases := []string {
		`{}`,
		`{"op":"record"}`,
		`{"op":123}`,
		`{"op":"status","version":1}`,
		`{"op":"status","extra":1}`,
		`{"op":"status","request_id":""}`,
		`{"op":"status","request_id":"bad\nctrl"}`,
		`{"op":"status","request_id":42}`,
		`{"op":"status","expected_revision":-1}`,
		`{"op":"status","expected_revision":1.0}`,
		`{"op":"play","tick":0}`,
		`{"op":"pause","start_tick":0,"end_tick":960}`,
		`{"op":"stop","tick":480}`,
		`{"op":"clear","start_tick":0,"end_tick":960}`,
		`{"op":"seek"}`,
		`{"op":"seek","tick":-1}`,
		`{"op":"seek","tick":1.5}`,
		`{"op":"seek","tick":1000000001}`,
		`{"op":"seek","tick":0,"start_tick":0}`,
		`{"op":"loop"}`,
		`{"op":"loop","start_tick":960}`,
		`{"op":"loop","start_tick":960,"end_tick":960}`,
		`{"op":"loop","start_tick":960,"end_tick":480}`,
		`{"op":"loop","start_tick":0,"end_tick":960,"tick":0}`,
	}
	for raw in bad_cases {
		data, ok := api.transport(dir, parse_obj(t, raw))
		expect_error_code(t, data, ok, "invalid")
	}

	// Valid request against a real project dir with no live desktop IPC server.
	data, ok := api.transport(dir, parse_obj(t, `{"op":"status","request_id":"req-offline"}`))
	err_obj := expect_error_code(t, data, ok, "unavailable")
	rid, rid_ok := err_obj["request_id"].(string)
	testing.expect(t, rid_ok && rid == "req-offline")
}

@(private = "file")
Mock_Transport_Server :: struct {
	srv:     ^ipc.Server,
	stop:    bool,
	handled: int,
}

@(private = "file")
mock_transport_loop :: proc(ctx: ^Mock_Transport_Server) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	sa := vm.arena_allocator(&a)

	for !sync.atomic_load(&ctx.stop) {
		raw_req, treq, has_req, err := ipc.accept_transport(ctx.srv, sa)
		if err != "" || !has_req {
			time.sleep(2 * time.Millisecond)
			continue
		}
		state := ipc.Transport_State {
			tick           = treq.tick if treq.op == .Seek else 1920,
			frame          = 96000,
			playing        = treq.op == .Play || treq.op == .Loop,
			looping        = treq.op == .Loop,
			sample_rate    = 48000,
			duration_ticks = 30720,
			device         = "Test Output",
		}
		if treq.op == .Loop {
			state.range = ipc.Tick_Range{treq.start_tick, treq.end_tick}
		}

		resp: ipc.Transport_Response
		if rev, has_rev := treq.expected_revision.?; has_rev && rev != 7 {
			resp = {
				version    = ipc.TRANSPORT_VERSION,
				request_id = treq.request_id,
				revision   = 7,
				ok         = false,
				error      = "expected revision mismatch",
				has_state  = true,
				state      = state,
			}
		} else if treq.op == .Pause {
			resp = {
				version    = ipc.TRANSPORT_VERSION,
				request_id = treq.request_id,
				revision   = 7,
				ok         = false,
				error      = "audio device offline",
			}
		} else {
			resp = {
				version    = ipc.TRANSPORT_VERSION,
				request_id = treq.request_id,
				revision   = 7,
				ok         = true,
				has_state  = true,
				state      = state,
			}
		}
		_ = ipc.respond_transport(ctx.srv, &raw_req, resp)
		sync.atomic_add(&ctx.handled, 1)
		vm.arena_free_all(&a)
	}
}

@(test)
remote_transport_live_roundtrip_and_errors :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	dir, mk_err := os.mkdir_temp("", "sig-remote-live-*", context.allocator)
	if !testing.expect(t, mk_err == nil) {return}
	defer os.remove_all(dir)

	srv, l_err := ipc.listen(dir)
	if !testing.expect_value(t, l_err, "") {return}
	defer ipc.close(&srv)

	ctx := Mock_Transport_Server {
		srv = &srv,
	}
	th := thread.create_and_start_with_poly_data(&ctx, mock_transport_loop)
	defer {
		sync.atomic_store(&ctx.stop, true)
		thread.join(th)
		thread.destroy(th)
	}

	// 1. Omitted request_id auto-generates valid request_id and returns wire JSON.
	raw_status, ok_status := api.transport(dir, parse_obj(t, `{"op":"status"}`))
	testing.expect(t, ok_status)
	resp_status, dec_err := ipc.decode_response(raw_status)
	testing.expect_value(t, dec_err, "")
	testing.expect(
		t,
		resp_status.ok && resp_status.revision == 7 && len(resp_status.request_id) > 0,
	)
	testing.expect_value(t, resp_status.state.tick, 1920)

	// 2. Seek with explicit request_id and expected_revision.
	raw_seek, ok_seek := api.transport(
		dir,
		parse_obj(t, `{"op":"seek","tick":3840,"request_id":"req-seek","expected_revision":7}`),
	)
	testing.expect(t, ok_seek)
	resp_seek, seek_err := ipc.decode_response(raw_seek)
	testing.expect_value(t, seek_err, "")
	testing.expect_value(t, resp_seek.request_id, "req-seek")
	testing.expect_value(t, resp_seek.state.tick, 3840)

	// 3. Loop range returned cleanly in wire JSON.
	raw_loop, ok_loop := api.transport(
		dir,
		parse_obj(t, `{"op":"loop","start_tick":960,"end_tick":7680,"request_id":"req-loop"}`),
	)
	testing.expect(t, ok_loop)
	resp_loop, loop_err := ipc.decode_response(raw_loop)
	testing.expect_value(t, loop_err, "")
	rng, has_rng := resp_loop.state.range.?
	testing.expect(t, has_rng && rng.start_tick == 960 && rng.end_tick == 7680)
	testing.expect(t, resp_loop.state.playing && resp_loop.state.looping)

	// 4. Revision mismatch returns structured conflict error with current revision & state.
	raw_conflict, ok_conflict := api.transport(
		dir,
		parse_obj(t, `{"op":"play","expected_revision":2,"request_id":"req-stale"}`),
	)
	cobj := expect_error_code(t, raw_conflict, ok_conflict, "conflict")
	crev, crev_ok := cobj["revision"].(i64)
	testing.expect(t, crev_ok && crev == 7)
	_, has_state := cobj["state"].(json.Object)
	testing.expect(t, has_state)

	// 5. Server operational error without state maps to structured transport error.
	raw_pause, ok_pause := api.transport(dir, parse_obj(t, `{"op":"pause","request_id":"req-p"}`))
	pobj := expect_error_code(t, raw_pause, ok_pause, "transport")
	_, no_state := pobj["state"]
	testing.expect(t, !no_state)
}
