package main

import "../../src/ipc"
import "../../src/model"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
remote_transport_ops_and_validation :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-remote-ops-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)

	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)

	// Status works even when audio device is offline; Play rejects offline device.
	e.device = false
	st_resp := transport_request(
		&e,
		{version = ipc.TRANSPORT_VERSION, request_id = "r1", op = .Status},
	)
	testing.expect(
		t,
		st_resp.ok &&
		st_resp.revision == e.current.revision &&
		!st_resp.state.playing &&
		st_resp.state.duration_ticks == model.BAR &&
		st_resp.state.sample_rate == RATE &&
		st_resp.state.looping &&
		st_resp.state.device == "offline",
	)
	play_off := transport_request(
		&e,
		{version = ipc.TRANSPORT_VERSION, request_id = "r2", op = .Play},
	)
	testing.expect(t, !play_off.ok && play_off.has_state && !play_off.state.playing)

	// Online playback, seek, loop, clear, pause, stop, and callback advancement.
	e.device = true
	play_ok := transport_request(
		&e,
		{
			version = ipc.TRANSPORT_VERSION,
			request_id = "r3",
			op = .Play,
			expected_revision = e.current.revision,
		},
	)
	testing.expect(t, play_ok.ok && play_ok.state.playing && play_ok.state.device == "ready")

	buf: [512][2]f32
	process(&e.rt, buf[:])
	mid := transport_request(
		&e,
		{version = ipc.TRANSPORT_VERSION, request_id = "r4", op = .Status},
	)
	testing.expect(t, mid.ok && mid.state.frame == 512 && mid.state.playing)

	pause_ok := transport_request(
		&e,
		{version = ipc.TRANSPORT_VERSION, request_id = "r5", op = .Pause},
	)
	testing.expect(t, pause_ok.ok && !pause_ok.state.playing && pause_ok.state.frame == 512)

	seek_ok := transport_request(
		&e,
		{version = ipc.TRANSPORT_VERSION, request_id = "r6", op = .Seek, tick = model.PPQ},
	)
	testing.expect(
		t,
		seek_ok.ok &&
		seek_ok.state.tick == model.PPQ &&
		seek_ok.state.frame == model.frame(model.PPQ, e.current.project.tempo_milli, RATE),
	)

	loop_ok := transport_request(
		&e,
		{
			version = ipc.TRANSPORT_VERSION,
			request_id = "r7",
			op = .Loop,
			start_tick = model.PPQ,
			end_tick = 3 * model.PPQ,
		},
	)
	rng, has_rng := loop_ok.state.range.?
	testing.expect(
		t,
		loop_ok.ok &&
		has_rng &&
		rng.start_tick == model.PPQ &&
		rng.end_tick == 3 * model.PPQ &&
		loop_ok.state.looping &&
		loop_ok.state.tick == model.PPQ,
	)

	// Seeking outside active loop range clears range; Clear clears explicitly.
	seek_out := transport_request(
		&e,
		{version = ipc.TRANSPORT_VERSION, request_id = "r8", op = .Seek, tick = 0},
	)
	_, still_rng := seek_out.state.range.?
	testing.expect(t, seek_out.ok && !still_rng)

	_ = transport_request(
		&e,
		{
			version = ipc.TRANSPORT_VERSION,
			request_id = "r9",
			op = .Loop,
			start_tick = 0,
			end_tick = model.BAR,
		},
	)
	clr_ok := transport_request(
		&e,
		{version = ipc.TRANSPORT_VERSION, request_id = "r10", op = .Clear},
	)
	_, clr_rng := clr_ok.state.range.?
	testing.expect(t, clr_ok.ok && !clr_rng)

	stop_ok := transport_request(
		&e,
		{version = ipc.TRANSPORT_VERSION, request_id = "r11", op = .Stop},
	)
	testing.expect(
		t,
		stop_ok.ok &&
		!stop_ok.state.playing &&
		stop_ok.state.frame == 0 &&
		stop_ok.state.tick == 0,
	)

	// Conflict errors and range/seek validation leave state intact.
	conflict := transport_request(
		&e,
		{
			version = ipc.TRANSPORT_VERSION,
			request_id = "r12",
			op = .Play,
			expected_revision = e.current.revision + 9,
		},
	)
	testing.expect(
		t,
		!conflict.ok &&
		conflict.revision == e.current.revision &&
		strings.contains(conflict.error, "revision") &&
		!transport_running(&e.rt),
	)

	bad_seek := transport_request(
		&e,
		{version = ipc.TRANSPORT_VERSION, request_id = "r13", op = .Seek, tick = model.BAR},
	)
	testing.expect(t, !bad_seek.ok)
	bad_loop := transport_request(
		&e,
		{
			version = ipc.TRANSPORT_VERSION,
			request_id = "r14",
			op = .Loop,
			start_tick = model.PPQ,
			end_tick = model.BAR + 1,
		},
	)
	testing.expect(t, !bad_loop.ok)

	// Empty arrangement (no clips): seek for a first take, reject playback and loops.
	e_empty := Editor {
		root       = fmt.aprintf("%s/Empty.sigproj", dir),
		manifest   = fmt.aprintf("%s/Empty.sigproj/project.json", dir),
		owned_root = true,
		device     = true,
	}
	defer close_editor(&e_empty)
	if !testing.expect(
		t,
		request(&e_empty, "new", `{"name":"Empty"}`) && refresh(&e_empty, true),
	) {
		return
	}
	empty_st := transport_request(
		&e_empty,
		{version = ipc.TRANSPORT_VERSION, request_id = "e1", op = .Status},
	)
	testing.expect(t, empty_st.ok && empty_st.state.duration_ticks == 0)
	testing.expect(
		t,
		!transport_request(&e_empty, {version = ipc.TRANSPORT_VERSION, request_id = "e2", op = .Play}).ok,
	)
	first := transport_request(
		&e_empty,
		{version = ipc.TRANSPORT_VERSION, request_id = "e3", op = .Seek, tick = model.BAR},
	)
	testing.expect(t, first.ok && first.state.tick == model.BAR && first.state.duration_ticks == 0)
	block: [128][2]f32
	process(&e_empty.rt, block[:])
	testing.expect(
		t,
		transport_request(&e_empty, {op = .Status}).state.tick == model.BAR &&
		!transport_running(&e_empty.rt),
	)
	testing.expect(t, !transport_request(&e_empty, {op = .Seek, tick = model.MAX_TICK}).ok)
	testing.expect(
		t,
		!transport_request(&e_empty, {version = ipc.TRANSPORT_VERSION, request_id = "e4", op = .Loop, start_tick = 0, end_tick = model.PPQ}).ok,
	)
}

@(private = "file")
IPC_Client_Job :: struct {
	allocator: mem.Allocator,
	root:      string,
	req:       ipc.Transport_Request,
	resp:      ipc.Transport_Response,
	call_err:  string,
	done:      bool,
}

@(private = "file")
run_client_job :: proc(job: ^IPC_Client_Job) {
	job.resp, job.call_err = ipc.call_transport(job.root, job.req, 2 * time.Second, job.allocator)
	sync.atomic_store(&job.done, true)
}

@(private = "file")
roundtrip_remote :: proc(
	t: ^testing.T,
	r: ^Remote,
	e: ^Editor,
	root: string,
	req: ipc.Transport_Request,
) -> (
	ipc.Transport_Response,
	string,
) {
	job := IPC_Client_Job {
		allocator = context.allocator,
		root      = root,
		req       = req,
	}
	th := thread.create_and_start_with_poly_data(&job, run_client_job)
	if !testing.expect(t, th != nil) {return {}, "thread spawn failed"}
	defer thread.destroy(th)

	deadline := time.tick_add(time.tick_now(), 2 * time.Second)
	for !sync.atomic_load(&job.done) && time.tick_diff(time.tick_now(), deadline) > 0 {
		if !remote_poll(r, e) {
			time.sleep(1 * time.Millisecond)
		}
	}
	thread.join(th)
	return job.resp, job.call_err
}

@(test)
remote_ipc_roundtrip_and_project_switch :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-remote-ipc-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)

	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)

	root_a := strings.clone(e.root)
	defer delete(root_a)

	r: Remote
	defer remote_close(&r)
	remote_sync(&r, &e)
	if !testing.expect(t, r.server.open && !r.failed, r.last_error) {return}
	// Nonblocking empty poll returns false immediately.
	testing.expect(t, !remote_poll(&r, &e))

	// Round-trip Play, Loop, Status, and stale conflict over real Unix-domain IPC.
	resp, cerr := roundtrip_remote(
		t,
		&r,
		&e,
		root_a,
		{version = ipc.TRANSPORT_VERSION, request_id = "ipc-1", op = .Play},
	)
	defer ipc.destroy_response(&resp)
	testing.expect(t, cerr == "" && resp.ok && resp.state.playing, cerr)

	resp2, cerr2 := roundtrip_remote(
		t,
		&r,
		&e,
		root_a,
		{
			version = ipc.TRANSPORT_VERSION,
			request_id = "ipc-2",
			op = .Loop,
			start_tick = 0,
			end_tick = 2 * model.PPQ,
		},
	)
	defer ipc.destroy_response(&resp2)
	rng2, has_rng2 := resp2.state.range.?
	testing.expect(t, cerr2 == "" && resp2.ok && has_rng2 && rng2.end_tick == 2 * model.PPQ, cerr2)

	resp3, cerr3 := roundtrip_remote(
		t,
		&r,
		&e,
		root_a,
		{
			version = ipc.TRANSPORT_VERSION,
			request_id = "ipc-3",
			op = .Stop,
			expected_revision = e.current.revision + 5,
		},
	)
	defer ipc.destroy_response(&resp3)
	testing.expect(t, cerr3 == "" && !resp3.ok && strings.contains(resp3.error, "revision"), cerr3)

	pulse, click_err := roundtrip_remote(
		t,
		&r,
		&e,
		root_a,
		{
			version = ipc.TRANSPORT_VERSION,
			request_id = "metronome",
			op = .Click,
			enabled = true,
			db = -24,
		},
	)
	defer ipc.destroy_response(&pulse)
	testing.expect(t, click_err == "" && pulse.ok && pulse.state.playing, click_err)
	testing.expect(t, pulse.state.click == ipc.Click_State{true, -24})
	testing.expect_value(t, click_view(&e.rt), Click_View{true, -24})

	// Create a second temp project, switch to it, and verify remote_sync moves the socket.
	root_b := fmt.aprintf("%s/Second.sigproj", dir)
	defer delete(root_b)
	rep: Report
	if !testing.expect(t, send(root_b, &rep, "new", `{"name":"Second"}`)) {return}
	switch_project(&e, root_b, false)
	remote_sync(&r, &e)
	if !testing.expect(t, r.server.open && r.root == e.root, r.last_error) {return}

	// Old project socket is closed; new project responds to Status.
	old_resp, old_err := ipc.call_transport(
		root_a,
		{version = ipc.TRANSPORT_VERSION, request_id = "old-1", op = .Status},
		200 * time.Millisecond,
	)
	defer ipc.destroy_response(&old_resp)
	testing.expect(t, old_err == "no active session", old_err)

	new_resp, new_err := roundtrip_remote(
		t,
		&r,
		&e,
		root_b,
		{version = ipc.TRANSPORT_VERSION, request_id = "new-1", op = .Status},
	)
	defer ipc.destroy_response(&new_resp)
	testing.expect(t, new_err == "" && new_resp.ok && new_resp.state.duration_ticks == 0, new_err)

	// Closing remote unlinks the socket cleanly.
	remote_close(&r)
	testing.expect(t, !r.server.open && r.root == "")
	closed_resp, closed_err := ipc.call_transport(
		root_b,
		{version = ipc.TRANSPORT_VERSION, request_id = "closed-1", op = .Status},
		200 * time.Millisecond,
	)
	defer ipc.destroy_response(&closed_resp)
	testing.expect(t, closed_err == "no active session", closed_err)
}
