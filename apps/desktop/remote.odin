package main

import "../../src/audio"
import "../../src/ipc"
import "../../src/model"
import vm "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

// Maximum IPC transport requests drained per UI poll cycle so bursty peers
// cannot stall rendering or audio handoff on the main thread.
REMOTE_POLL_BUDGET :: 8

// Project-scoped local Unix-domain IPC transport server owned by the UI thread.
//
// Main-loop integration cadence:
// - Call remote_sync(&e.remote, &e) after initial refresh() and on every
//   switch_project() so the active socket follows e.root's (dev, ino).
// - Call remote_poll(&e.remote, &e) once per UI loop tick (~8-16 ms active,
//   <= 250 ms idle; wake promptly when it returns true). It is nonblocking and
//   drains at most REMOTE_POLL_BUDGET ready requests per call.
// - Call remote_close(&e.remote) in close_editor() before exiting.
Remote :: struct {
	server:     ipc.Server,
	root:       string, // owned clone of e.root currently bound or attempted
	failed:     bool,
	last_error: string,
}

remote_close :: proc(r: ^Remote) {
	if r == nil {return}
	ipc.close(&r.server)
	delete(r.root)
	r^ = {}
}

remote_sync :: proc(r: ^Remote, e: ^Editor) {
	if r == nil {return}
	if e == nil || e.root == "" {
		remote_close(r)
		return
	}
	if r.root == e.root && (r.server.open || r.failed) {return}
	remote_close(r)
	r.root = strings.clone(e.root)
	srv, err := ipc.listen(e.root)
	if err != "" {
		r.failed = true
		r.last_error = err
		return
	}
	r.server = srv
}

remote_poll :: proc(r: ^Remote, e: ^Editor) -> bool {
	if r == nil || e == nil || !r.server.open {return false}
	handled := false
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	sa := vm.arena_allocator(&scratch)

	for _ in 0 ..< REMOTE_POLL_BUDGET {
		vm.arena_free_all(&scratch)
		raw_req, treq, ready, err := ipc.accept_transport(&r.server, sa)
		if !ready {
			if err == "" {break}
			// accept_transport already replied to malformed frames; continue within budget.
			continue
		}
		// Another client can commit between periodic file checks. Refresh
		// before checking the precondition so immediate edit → seek works.
		resp: ipc.Transport_Response
		if e.drag.action.op != .None || e.rename.active || e.swap.active {
			if treq.op ==
			   .Status {resp = transport_request(e, treq)} else {resp = remote_error(e, treq.request_id, "transport busy during a local edit or audition")}
		} else if e.manifest != "" && !refresh(e, false) {
			resp = remote_error(e, treq.request_id, "cannot refresh the current project")
		} else {
			resp = transport_request(e, treq)
		}
		_ = ipc.respond_transport(&r.server, &raw_req, resp)
		handled = true
	}
	return handled
}

transport_request :: proc(e: ^Editor, req: ipc.Transport_Request) -> ipc.Transport_Response {
	if e == nil || e.current == nil || e.current.project == nil {
		return {
			version = ipc.TRANSPORT_VERSION,
			request_id = req.request_id,
			revision = -1,
			ok = false,
			error = "no project loaded",
		}
	}

	s := e.current
	p := s.project
	if req.version != 0 && req.version != ipc.TRANSPORT_VERSION {
		return remote_error(e, req.request_id, "unsupported transport version")
	}
	if expected, has_exp := req.expected_revision.?; has_exp && expected != s.revision {
		return remote_error(e, req.request_id, "stale revision conflict")
	}

	if req.op != .Status && (e.drag.action.op == .Seek || e.swap.active) {
		return remote_error(e, req.request_id, "transport busy during local audition or drag")
	}
	dur := clamp(song_end(p), 0, ipc.MAX_TICK)
	switch req.op {
	case .Status:
		return remote_ok(e, req.request_id, remote_snapshot(e))

	case .Play:
		if !e.device {return remote_error(e, req.request_id, "no audio output available")}
		if s.plan == nil {return remote_error(e, req.request_id, remote_plan_error(s.problem))}
		if s.plan.length <= 0 || dur <= 0 {
			return remote_error(e, req.request_id, "arrangement is empty")
		}
		if monitor_view(e).audition {monitor_stop(e)}
		transport_play(&e.rt)
		return remote_ok(e, req.request_id, remote_snapshot(e))

	case .Pause:
		if monitor_view(e).audition {monitor_stop(e)}
		transport_pause(&e.rt)
		return remote_ok(e, req.request_id, remote_snapshot(e))

	case .Stop:
		if monitor_view(e).audition {monitor_stop(e)}
		dispatch(e, {op = .Stop})
		return remote_ok(e, req.request_id, remote_snapshot(e))

	case .Seek:
		if s.plan == nil {return remote_error(e, req.request_id, remote_plan_error(s.problem))}
		limit := last_seek_frame(e)
		if req.tick < 0 ||
		   limit < 0 ||
		   (len(p.clips) != 0 && req.tick >= dur) ||
		   (len(p.clips) == 0 && req.tick > int(timeline_limit(e))) {
			return remote_error(e, req.request_id, "seek tick outside arrangement")
		}
		target := model.frame(req.tick, model.clock(p), RATE)
		if target < 0 {return remote_error(e, req.request_id, "invalid seek tick")}
		target = clamp(target, 0, limit)
		sec := selection(&e.rt)
		if sec.last > 0 && (req.tick < sec.first || req.tick >= sec.last) {
			clear_section(&e.rt)
		}
		transport_seek(&e.rt, target)
		return remote_ok(e, req.request_id, remote_position(e, req.tick, target))

	case .Loop:
		if s.plan == nil {return remote_error(e, req.request_id, remote_plan_error(s.problem))}
		if s.plan.length <= 0 || dur <= 0 {
			return remote_error(e, req.request_id, "arrangement is empty")
		}
		if req.start_tick < 0 || req.end_tick <= req.start_tick || req.end_tick > dur {
			return remote_error(e, req.request_id, "loop range outside arrangement")
		}
		if _, rerr := audio.region(s.plan, req.start_tick, req.end_tick); rerr != "" {
			return remote_error(e, req.request_id, "invalid loop range")
		}
		if !select_section(e, req.start_tick, req.end_tick) {
			return remote_error(e, req.request_id, "loop range outside arrangement")
		}
		target := clamp(model.frame(req.start_tick, model.clock(p), RATE), 0, s.plan.length - 1)
		return remote_ok(e, req.request_id, remote_position(e, req.start_tick, target))

	case .Click:
		v := click_view(&e.rt)
		if on, ok := req.enabled.?; ok {v.enabled = on}
		if db, ok := req.db.?; ok {
			if db < CLICK_MIN_DB ||
			   db > 0 {return remote_error(e, req.request_id, "invalid click level")}
			v.db = db
		}
		if req.enabled != nil || req.db != nil {click_set(&e.rt, v.enabled, v.db)}
		st := remote_snapshot(e)
		st.click = ipc.Click_State{v.enabled, v.db}
		return remote_ok(e, req.request_id, st)

	case .Clear:
		clear_section(&e.rt)
		return remote_ok(e, req.request_id, remote_snapshot(e))
	}
	return remote_error(e, req.request_id, "unknown transport op")
}

@(private = "file")
remote_snapshot :: proc(e: ^Editor) -> ipc.Transport_State {
	frame := max(0, display_frame(e))
	return remote_position(e, frame_to_tick(frame, model.clock(e.current.project)), frame)
}

// Seek and loop acknowledge the exact requested tick before the callback
// catches up. Derive the position and its meter from that same tick.
@(private = "file")
remote_position :: proc(e: ^Editor, tick, frame: int) -> ipc.Transport_State {
	p := e.current.project
	sec := selection(&e.rt)
	rng: Maybe(ipc.Tick_Range)
	if sec.last > sec.first {
		rng = ipc.Tick_Range{sec.first, sec.last}
	}
	#assert(ipc.LEGACY_GRID.beat_ticks == model.PPQ && ipc.LEGACY_GRID.bar_ticks == model.BAR)
	#assert(ipc.MAX_BAR_TICKS == model.MAX_BAR_STEPS * (model.PPQ / 4))
	#assert(ipc.MAX_BAR_CUTS == model.MAX_METER_POINTS)
	grid: Maybe(ipc.Transport_Grid)
	bar: Maybe(ipc.Transport_Bar)
	if len(p.meter_points) > 0 {
		b := model.bar_at(model.meter_map(p), tick)
		grid = ipc.Transport_Grid{b.beat_ticks, model.bar_ticks(b.meter)}
		bar = ipc.Transport_Bar{b.number, b.start, b.end}
	} else if model.resolved_meter(p.meter) != (model.Meter{4, 4}) {
		grid = ipc.Transport_Grid{model.beat_ticks(p.meter), model.bar_ticks(p.meter)}
	}
	return ipc.Transport_State {
		grid = grid,
		bar = bar,
		tick = tick,
		frame = frame,
		playing = transport_running(&e.rt),
		range = rng,
		looping = !sync.atomic_load(&e.rt.once),
		sample_rate = RATE,
		duration_ticks = clamp(song_end(p), 0, ipc.MAX_TICK),
		device = "ready" if e.device else "offline",
	}
}

@(private = "file")
remote_ok :: proc(
	e: ^Editor,
	request_id: string,
	st: ipc.Transport_State,
) -> ipc.Transport_Response {
	return {
		version = ipc.TRANSPORT_VERSION,
		request_id = request_id,
		revision = e.current.revision,
		ok = true,
		has_state = true,
		state = st,
	}
}

@(private = "file")
remote_error :: proc(e: ^Editor, request_id, message: string) -> ipc.Transport_Response {
	return {
		version = ipc.TRANSPORT_VERSION,
		request_id = request_id,
		revision = e.current.revision,
		ok = false,
		error = message,
		has_state = true,
		state = remote_snapshot(e),
	}
}

@(private = "file")
remote_plan_error :: proc(problem: string) -> string {
	if len(problem) >= 1 && len(problem) <= 256 && utf8.valid_string(problem) {
		ok := true
		for c in problem {
			if c < 32 || c == 127 {ok = false; break}
		}
		if ok {return problem}
	}
	return "project audio plan unavailable"
}
