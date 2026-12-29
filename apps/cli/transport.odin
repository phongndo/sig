package main

import "../../src/api"
import "../../src/ipc"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

@(private = "file")
TRANSPORT_USAGE :: "use sig transport status|play|pause|stop|clear|seek TICK|loop START END|click [on [DB]|off|level DB] [--expected-revision N]"

// Execute `sig transport ...` against an active desktop session over local IPC.
// `args` is pos[1:] after `transport`; `expected` is the optional --expected-revision value.
transport_command :: proc(
	root: string,
	args: []string,
	machine: bool,
	expected: Maybe(int),
) -> int {
	if len(args) == 0 {return usage(machine, TRANSPORT_USAGE)}
	if rev, ok := expected.?; ok && rev < 0 {
		return usage(machine, "expected-revision must be >= 0")
	}

	req := ipc.Transport_Request {
		version           = ipc.TRANSPORT_VERSION,
		request_id        = fmt.aprintf("cli-%d", time.to_unix_nanoseconds(time.now())),
		expected_revision = expected,
	}

	switch args[0] {
	case "status":
		if len(args) != 1 {return usage(machine, "use sig transport status")}
		req.op = .Status
	case "play":
		if len(args) != 1 {return usage(machine, "use sig transport play")}
		req.op = .Play
	case "pause":
		if len(args) != 1 {return usage(machine, "use sig transport pause")}
		req.op = .Pause
	case "stop":
		if len(args) != 1 {return usage(machine, "use sig transport stop")}
		req.op = .Stop
	case "clear":
		if len(args) != 1 {return usage(machine, "use sig transport clear")}
		req.op = .Clear
	case "click":
		syntax :: "use sig transport click [on [DB]|off|level DB]"
		req.op = .Click
		if len(args) > 3 {return usage(machine, syntax)}
		if len(args) >= 2 {
			switch args[1] {
			case "on":
				req.enabled = true
			case "off":
				if len(args) != 2 {return usage(machine, syntax)}
				req.enabled = false
			case "level":
				if len(args) != 3 {return usage(machine, syntax)}
			case:
				return usage(machine, syntax)
			}
		}
		if len(args) == 3 {
			db, ok := strconv.parse_int(args[2], 10)
			if !ok || db < -60 || db > 0 || fmt.tprint(db) != args[2] {
				return usage(machine, "click DB must be an integer from -60 to 0")
			}
			req.db = db
		}
	case "seek":
		if len(args) != 2 {return usage(machine, "use sig transport seek TICK")}
		tick, ok := parse_transport_tick(args[1])
		if !ok {return usage(machine, "seek tick must be an integer 0..1000000000")}
		req.op = .Seek
		req.tick = tick
	case "loop":
		if len(args) != 3 {return usage(machine, "use sig transport loop START END")}
		start, s_ok := parse_transport_tick(args[1])
		end, e_ok := parse_transport_tick(args[2])
		if !s_ok || !e_ok || end <= start {
			return usage(machine, "loop requires integer START < END in 0..1000000000")
		}
		req.op = .Loop
		req.start_tick = start
		req.end_tick = end
	case:
		return usage(machine, TRANSPORT_USAGE)
	}

	resp, ipc_err := ipc.call_transport(root, req)
	defer ipc.destroy_response(&resp)
	if ipc_err != "" {
		msg :=
			"no active desktop session for this project" if ipc_err == "no active session" else ipc_err
		return transport_error(machine, "transport", msg, -1, req.request_id, 1)
	}
	if !resp.ok {
		code := "transport"
		exit_code := 1
		if transport_is_conflict(resp.error) {
			code = "conflict"
			exit_code = 3
		}
		return transport_error(
			machine,
			code,
			resp.error,
			resp.revision,
			resp.request_id,
			exit_code,
		)
	}

	if machine {
		encoded, enc_err := ipc.encode_response(resp)
		if enc_err != "" {
			return transport_error(machine, "internal", enc_err, resp.revision, resp.request_id, 1)
		}
		fmt.println(string(encoded))
		return 0
	}

	show_transport(resp)
	return 0
}

@(private = "file")
parse_transport_tick :: proc(raw: string) -> (int, bool) {
	if len(raw) == 0 || len(raw) > 10 {return 0, false}
	for i in 0 ..< len(raw) {
		if raw[i] < '0' || raw[i] > '9' {return 0, false}
	}
	v, ok := strconv.parse_int(raw, 10)
	if !ok || v < 0 || v > ipc.MAX_TICK {return 0, false}
	return v, true
}

@(private = "file")
transport_is_conflict :: proc(msg: string) -> bool {
	return(
		strings.contains(msg, "revision") ||
		strings.contains(msg, "conflict") ||
		strings.contains(msg, "stale") \
	)
}

@(private = "file")
transport_error :: proc(
	machine: bool,
	code, message: string,
	revision: int,
	request_id: string,
	exit_code: int,
) -> int {
	if machine {
		data, _ := api.failure(code, message, revision, request_id)
		fmt.println(string(data))
	} else {
		fmt.eprintf("sig: %s\n", message)
	}
	return exit_code
}

@(private = "file")
show_transport :: proc(resp: ipc.Transport_Response) {
	st := resp.state
	status := "Playing" if st.playing else ("Stopped" if st.tick == 0 else "Paused")
	grid := st.grid.? or_else ipc.LEGACY_GRID
	bar := st.tick / grid.bar_ticks + 1
	offset := st.tick % grid.bar_ticks
	if current, ok := st.bar.?; ok {
		bar = current.number
		offset = st.tick - current.start_tick
	}
	beat := offset / grid.beat_ticks + 1
	sub := offset % grid.beat_ticks
	fmt.printf(
		"%s · %d:%d.%03d (tick %d / %d) · frame %d @ %d Hz · revision %d\n",
		status,
		bar,
		beat,
		sub,
		st.tick,
		st.duration_ticks,
		st.frame,
		st.sample_rate,
		resp.revision,
	)
	if click, ok := st.click.?; ok {
		fmt.printf("  Click %s · %d dB\n", "on" if click.enabled else "off", click.db)
	}
	has_range := false
	rng: ipc.Tick_Range
	if r, ok := st.range.?; ok {
		has_range = true
		rng = r
	}
	if has_range || st.device != "" {
		fmt.print("  ")
		if has_range {
			label := "loop" if st.looping else "range"
			fmt.printf("%s [%d, %d)", label, rng.start_tick, rng.end_tick)
			if st.device != "" {fmt.print(" · ")}
		}
		if st.device != "" {
			fmt.printf("device %s", st.device)
		}
		fmt.println()
	}
}
