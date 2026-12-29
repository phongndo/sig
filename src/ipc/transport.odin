// Typed versioned remote transport request/response vocabulary over local IPC.
// Strict bounded JSON encoding/decoding with no API or model dependencies.
package ipc

import "../wire"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:strings"
import "core:unicode/utf8"

TRANSPORT_VERSION :: 1
MAX_TICK :: 1_000_000_000

Transport_Op :: enum {
	Status,
	Play,
	Pause,
	Stop,
	Seek,
	Loop,
	Clear,
	Click,
}

Transport_Request :: struct {
	version:           int,
	request_id:        string,
	op:                Transport_Op,
	expected_revision: Maybe(int),
	tick:              int,
	start_tick:        int,
	end_tick:          int,
	enabled:           Maybe(bool),
	db:                Maybe(int),
}

Tick_Range :: struct {
	start_tick: int,
	end_tick:   int,
}

Click_State :: struct {
	enabled: bool,
	db:      int,
}

// The editor owns the musical clock. Older sessions omit grid and use 4/4.
Transport_Grid :: struct {
	beat_ticks, bar_ticks: int,
}

// A meter marker can end a bar early. Keep the enclosing span separate
// from the active signature's nominal length.
Transport_Bar :: struct {
	number, start_tick, end_tick: int,
}

LEGACY_GRID :: Transport_Grid{960, 3840}
MAX_BAR_TICKS :: 64 * 240
MAX_BAR_CUTS :: 4096

Transport_State :: struct {
	tick:           int,
	frame:          int,
	playing:        bool,
	range:          Maybe(Tick_Range),
	looping:        bool,
	sample_rate:    int,
	duration_ticks: int,
	device:         string,
	click:          Maybe(Click_State),
	grid:           Maybe(Transport_Grid),
	bar:            Maybe(Transport_Bar) `json:",omitempty"`,
}

Transport_Response :: struct {
	version:    int,
	request_id: string,
	revision:   int,
	ok:         bool,
	error:      string,
	has_state:  bool,
	state:      Transport_State,
}

destroy_request :: proc(req: ^Transport_Request, allocator := context.allocator) {
	if req == nil {return}
	delete(req.request_id, allocator)
	req.request_id = ""
}

destroy_response :: proc(resp: ^Transport_Response, allocator := context.allocator) {
	if resp == nil {return}
	delete(resp.request_id, allocator)
	delete(resp.error, allocator)
	delete(resp.state.device, allocator)
	resp.request_id = ""
	resp.error = ""
	resp.state.device = ""
}

encode_request :: proc(
	req: Transport_Request,
	allocator := context.allocator,
) -> (
	[]byte,
	string,
) {
	ver := TRANSPORT_VERSION if req.version == 0 else req.version
	if ver != TRANSPORT_VERSION {return nil, "unsupported transport version"}
	if !valid_text(req.request_id, 1, 128) {return nil, "invalid request_id"}
	if rev, ok := req.expected_revision.?; ok && (rev < 0 || rev > wire.MAX_INT) {
		return nil, "invalid expected_revision"
	}
	op_str, op_ok := op_name(req.op)
	if !op_ok {return nil, "invalid op"}
	if req.op != .Click &&
	   (req.enabled != nil || req.db != nil) {return nil, "unexpected click setting"}
	if db, ok := req.db.?; ok && (db < -60 || db > 0) {return nil, "invalid click level"}
	if req.op == .Seek && (req.tick < 0 || req.tick > MAX_TICK) {return nil, "invalid tick"}
	if req.op == .Loop &&
	   (req.start_tick < 0 || req.end_tick <= req.start_tick || req.end_tick > MAX_TICK) {
		return nil, "invalid loop range"
	}

	b := strings.builder_make(allocator)
	err := ""
	defer if err != "" {strings.builder_destroy(&b)}

	fmt.sbprintf(&b, `{{"version":%d,"request_id":`, ver)
	if json.marshal_to_builder(&b, req.request_id) !=
	   nil {err = "cannot encode request"; return nil, err}
	fmt.sbprintf(&b, `,"op":"%s"`, op_str)
	if rev, ok := req.expected_revision.?; ok {fmt.sbprintf(&b, `,"expected_revision":%d`, rev)}
	if enabled, ok := req.enabled.?;
	   ok {fmt.sbprintf(&b, `,"enabled":%s`, "true" if enabled else "false")}
	if db, ok := req.db.?; ok {fmt.sbprintf(&b, `,"db":%d`, db)}
	if req.op == .Seek {fmt.sbprintf(&b, `,"tick":%d`, req.tick)}
	if req.op == .Loop {
		fmt.sbprintf(&b, `,"start_tick":%d,"end_tick":%d`, req.start_tick, req.end_tick)
	}
	strings.write_byte(&b, '}')

	out := b.buf[:]
	if len(out) > MAX_MESSAGE ||
	   !wire.safe(out) {err = "encoded request exceeds limits"; return nil, err}
	return out, ""
}

decode_request :: proc(
	data: []byte,
	allocator := context.allocator,
) -> (
	Transport_Request,
	string,
) {
	if len(data) == 0 || len(data) > MAX_MESSAGE || !wire.safe(data) {
		return {}, "malformed or oversized transport request"
	}
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	val, parse_err := json.parse(data, .JSON, true, vm.arena_allocator(&scratch))
	obj, is_obj := val.(json.Object)
	if parse_err != nil || !is_obj {return {}, "expected strict JSON object"}

	ver, ver_ok := obj["version"].(i64)
	if !ver_ok || ver != TRANSPORT_VERSION {return {}, "unsupported transport version"}
	rid, rid_ok := obj["request_id"].(string)
	if !rid_ok || !valid_text(rid, 1, 128) {return {}, "invalid request_id"}
	op_s, op_s_ok := obj["op"].(string)
	op, op_ok := parse_op(op_s)
	if !op_s_ok || !op_ok {return {}, "unknown transport op"}

	for k in obj {
		allowed := k == "version" || k == "request_id" || k == "op" || k == "expected_revision"
		if op == .Click && (k == "enabled" || k == "db") {allowed = true}
		if op == .Seek && k == "tick" {allowed = true}
		if op == .Loop && (k == "start_tick" || k == "end_tick") {allowed = true}
		if !allowed {return {}, "unexpected request field"}
	}

	req := Transport_Request {
		version = TRANSPORT_VERSION,
		op      = op,
	}
	if rev_v, has_rev := obj["expected_revision"]; has_rev {
		rev, ok := rev_v.(i64)
		if !ok || rev < 0 || rev > wire.MAX_INT {return {}, "invalid expected_revision"}
		req.expected_revision = int(rev)
	}
	if op == .Click {
		if v, present := obj["enabled"]; present {
			enabled, ok := v.(bool)
			if !ok {return {}, "expected boolean enabled"}
			req.enabled = enabled
		}
		if v, present := obj["db"]; present {
			db, ok := v.(i64)
			if !ok || db < -60 || db > 0 {return {}, "click db must be an integer from -60 to 0"}
			req.db = int(db)
		}
	} else if op == .Seek {
		tick, ok := obj["tick"].(i64)
		if !ok || tick < 0 || tick > MAX_TICK {return {}, "invalid tick"}
		req.tick = int(tick)
	} else if op == .Loop {
		start, s_ok := obj["start_tick"].(i64)
		end, e_ok := obj["end_tick"].(i64)
		if !s_ok || !e_ok || start < 0 || end <= start || end > MAX_TICK {
			return {}, "invalid loop range"
		}
		req.start_tick = int(start)
		req.end_tick = int(end)
	}
	req.request_id = strings.clone(rid, allocator)
	return req, ""
}

encode_response :: proc(
	resp: Transport_Response,
	allocator := context.allocator,
) -> (
	[]byte,
	string,
) {
	ver := TRANSPORT_VERSION if resp.version == 0 else resp.version
	if ver != TRANSPORT_VERSION {return nil, "unsupported transport version"}
	if resp.ok {
		if !valid_text(resp.request_id, 1, 128) {return nil, "invalid request_id"}
		if resp.revision < 0 || resp.revision > wire.MAX_INT {return nil, "invalid revision"}
		if resp.error != "" {return nil, "ok response cannot include error"}
	} else {
		if !valid_text(resp.request_id, 0, 128) {return nil, "invalid request_id"}
		if resp.revision < -1 || resp.revision > wire.MAX_INT {return nil, "invalid revision"}
		if !valid_text(resp.error, 1, 256) {return nil, "failed response requires error"}
	}
	include_state := resp.ok || resp.has_state
	if include_state {
		if why := validate_state(resp.state); why != "" {return nil, why}
	}

	b := strings.builder_make(allocator)
	err := ""
	defer if err != "" {strings.builder_destroy(&b)}

	fmt.sbprintf(&b, `{{"version":%d,"request_id":`, ver)
	if json.marshal_to_builder(&b, resp.request_id) !=
	   nil {err = "cannot encode response"; return nil, err}
	fmt.sbprintf(&b, `,"revision":%d,"ok":%s`, resp.revision, "true" if resp.ok else "false")
	if !resp.ok {
		strings.write_string(&b, `,"error":`)
		if json.marshal_to_builder(&b, resp.error) !=
		   nil {err = "cannot encode response"; return nil, err}
	}
	if include_state {
		st := resp.state
		fmt.sbprintf(
			&b,
			`,"state":{{"tick":%d,"frame":%d,"playing":%s,"range":`,
			st.tick,
			st.frame,
			"true" if st.playing else "false",
		)
		if r, has_r := st.range.?; has_r {
			fmt.sbprintf(&b, `{{"start_tick":%d,"end_tick":%d}}`, r.start_tick, r.end_tick)
		} else {
			strings.write_string(&b, "null")
		}
		fmt.sbprintf(
			&b,
			`,"looping":%s,"sample_rate":%d,"duration_ticks":%d,"device":`,
			"true" if st.looping else "false",
			st.sample_rate,
			st.duration_ticks,
		)
		if json.marshal_to_builder(&b, st.device) !=
		   nil {err = "cannot encode response"; return nil, err}
		if grid, ok := st.grid.?; ok {
			fmt.sbprintf(
				&b,
				`,"grid":{{"beat_ticks":%d,"bar_ticks":%d}}`,
				grid.beat_ticks,
				grid.bar_ticks,
			)
		}
		if bar, ok := st.bar.?; ok {
			fmt.sbprintf(
				&b,
				`,"bar":{{"number":%d,"start_tick":%d,"end_tick":%d}}`,
				bar.number,
				bar.start_tick,
				bar.end_tick,
			)
		}
		if click, ok := st.click.?; ok {
			fmt.sbprintf(
				&b,
				`,"click":{{"enabled":%s,"db":%d}}`,
				"true" if click.enabled else "false",
				click.db,
			)
		}
		strings.write_byte(&b, '}')
	}
	strings.write_byte(&b, '}')

	out := b.buf[:]
	if len(out) > MAX_MESSAGE ||
	   !wire.safe(out) {err = "encoded response exceeds limits"; return nil, err}
	return out, ""
}

decode_response :: proc(
	data: []byte,
	allocator := context.allocator,
) -> (
	Transport_Response,
	string,
) {
	if len(data) == 0 || len(data) > MAX_MESSAGE || !wire.safe(data) {
		return {}, "malformed or oversized transport response"
	}
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	val, parse_err := json.parse(data, .JSON, true, vm.arena_allocator(&scratch))
	obj, is_obj := val.(json.Object)
	if parse_err != nil || !is_obj {return {}, "expected strict JSON object"}

	ver, ver_ok := obj["version"].(i64)
	if !ver_ok || ver != TRANSPORT_VERSION {return {}, "unsupported transport version"}
	ok_v, ok_ok := obj["ok"].(bool)
	if !ok_ok {return {}, "missing ok field"}
	rid, rid_ok := obj["request_id"].(string)
	if !rid_ok || !valid_text(rid, 1 if ok_v else 0, 128) {return {}, "invalid request_id"}
	rev, rev_ok := obj["revision"].(i64)
	min_rev := i64(0) if ok_v else i64(-1)
	if !rev_ok || rev < min_rev || rev > wire.MAX_INT {return {}, "invalid revision"}

	for k in obj {
		allowed :=
			k == "version" || k == "request_id" || k == "revision" || k == "ok" || k == "state"
		if !ok_v && k == "error" {allowed = true}
		if !allowed {return {}, "unexpected response field"}
	}

	err_str := ""
	if !ok_v {
		e, e_ok := obj["error"].(string)
		if !e_ok || !valid_text(e, 1, 256) {return {}, "invalid error field"}
		err_str = e
	}

	st: Transport_State
	has_state := false
	dev_str := ""
	if state_v, present := obj["state"]; present {
		sobj, sobj_ok := state_v.(json.Object)
		if !sobj_ok {return {}, "invalid state object"}
		parsed_st, d_str, st_err := decode_state(sobj)
		if st_err != "" {return {}, st_err}
		st = parsed_st
		dev_str = d_str
		has_state = true
	} else if ok_v {
		return {}, "missing transport state"
	}

	resp := Transport_Response {
		version    = TRANSPORT_VERSION,
		request_id = strings.clone(rid, allocator),
		revision   = int(rev),
		ok         = ok_v,
		has_state  = has_state,
		state      = st,
	}
	if !ok_v {resp.error = strings.clone(err_str, allocator)}
	if has_state {resp.state.device = strings.clone(dev_str, allocator)}
	return resp, ""
}

call_transport :: proc(
	root: string,
	req: Transport_Request,
	timeout := DEFAULT_TIMEOUT,
	allocator := context.allocator,
) -> (
	Transport_Response,
	string,
) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	sa := vm.arena_allocator(&scratch)

	payload, enc_err := encode_request(req, sa)
	if enc_err != "" {return {}, enc_err}
	raw_resp: []byte
	call_err: string
	{
		context.allocator = sa
		raw_resp, call_err = call_timeout(root, payload, timeout)
	}
	if call_err != "" {return {}, call_err}

	resp, dec_err := decode_response(raw_resp, allocator)
	if dec_err != "" {return {}, dec_err}
	if req.op == .Click && resp.ok && resp.state.click == nil {
		destroy_response(&resp, allocator)
		return {}, "missing click state"
	}
	if resp.request_id != "" && resp.request_id != req.request_id {
		destroy_response(&resp, allocator)
		return {}, "mismatched response request_id"
	}
	return resp, ""
}

accept_transport :: proc(
	s: ^Server,
	allocator := context.allocator,
) -> (
	Request,
	Transport_Request,
	bool,
	string,
) {
	buf: [MAX_MESSAGE]byte
	raw_req, n, err := accept_request(s, buf[:])
	if err != "" {return {}, {}, false, err}
	if n == 0 {return {}, {}, false, ""}

	treq, dec_err := decode_request(buf[:n], allocator)
	if dec_err != "" {
		_ = respond_transport(
			s,
			&raw_req,
			{version = TRANSPORT_VERSION, revision = -1, ok = false, error = dec_err},
		)
		return {}, {}, false, dec_err
	}
	return raw_req, treq, true, ""
}

respond_transport :: proc(s: ^Server, req: ^Request, resp: Transport_Response) -> string {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	payload, enc_err := encode_response(resp, vm.arena_allocator(&scratch))
	if enc_err != "" {
		discard_request(req)
		return enc_err
	}
	return respond(s, req, payload)
}

@(private = "file")
op_name :: proc(op: Transport_Op) -> (string, bool) {
	switch op {
	case .Status:
		return "status", true
	case .Play:
		return "play", true
	case .Pause:
		return "pause", true
	case .Stop:
		return "stop", true
	case .Seek:
		return "seek", true
	case .Loop:
		return "loop", true
	case .Clear:
		return "clear", true
	case .Click:
		return "click", true
	}
	return "", false
}

@(private = "file")
parse_op :: proc(s: string) -> (Transport_Op, bool) {
	switch s {
	case "status":
		return .Status, true
	case "play":
		return .Play, true
	case "pause":
		return .Pause, true
	case "stop":
		return .Stop, true
	case "seek":
		return .Seek, true
	case "loop":
		return .Loop, true
	case "clear":
		return .Clear, true
	case "click":
		return .Click, true
	}
	return .Status, false
}

@(private = "file")
valid_text :: proc(s: string, min_len, max_len: int) -> bool {
	if len(s) < min_len || len(s) > max_len || !utf8.valid_string(s) {return false}
	for c in s {
		if c < 32 || c == 127 {return false}
	}
	return true
}

@(private = "file")
validate_state :: proc(st: Transport_State) -> string {
	if st.tick < 0 || st.tick > MAX_TICK {return "invalid state tick"}
	if st.frame < 0 || st.frame > wire.MAX_INT {return "invalid state frame"}
	if r, ok := st.range.?; ok {
		if r.start_tick < 0 || r.end_tick <= r.start_tick || r.end_tick > MAX_TICK {
			return "invalid state range"
		}
	}
	if st.sample_rate != 0 && (st.sample_rate < 8000 || st.sample_rate > 192000) {
		return "invalid state sample_rate"
	}
	if st.duration_ticks < 0 ||
	   st.duration_ticks > MAX_TICK {return "invalid state duration_ticks"}
	if c, ok := st.click.?; ok && (c.db < -60 || c.db > 0) {return "invalid state click level"}
	if g, ok := st.grid.?; ok {
		if g.beat_ticks <= 0 ||
		   g.bar_ticks < g.beat_ticks ||
		   g.bar_ticks > MAX_TICK ||
		   g.bar_ticks % g.beat_ticks != 0 {return "invalid state grid"}
	}
	if bar, mapped := st.bar.?; mapped {
		g, present := st.grid.?
		// Only mapped replies require a supported 960 PPQ signature. Keep
		// the original grid-only rules for older constant-meter sessions.
		beat := g.beat_ticks
		if !present ||
		   (beat != 240 && beat != 480 && beat != 960 && beat != 1920) ||
		   g.bar_ticks / beat > 16 ||
		   g.bar_ticks > MAX_BAR_TICKS {
			return "invalid state bar grid"
		}
		// The final nominal bar may extend beyond the last seekable tick.
		if bar.start_tick < 0 ||
		   bar.start_tick > st.tick ||
		   bar.end_tick <= st.tick ||
		   bar.end_tick > bar.start_tick + g.bar_ticks ||
		   (bar.end_tick > MAX_TICK && bar.end_tick != bar.start_tick + g.bar_ticks) ||
		   bar.number < 1 ||
		   bar.number > bar.start_tick + 1 {
			return "invalid state bar"
		}
		// At most one truncated bar per change. Other bars span at
		// least one sixteenth, even in the shortest supported meter.
		prior := bar.number - 1
		cuts := min(prior, MAX_BAR_CUTS)
		if bar.start_tick < cuts + (prior - cuts) * 240 || bar.start_tick > prior * MAX_BAR_TICKS {
			return "invalid state bar number"
		}
	}
	if !valid_text(st.device, 0, 128) {return "invalid state device"}
	return ""
}

@(private = "file")
decode_state :: proc(obj: json.Object) -> (Transport_State, string, string) {
	fields := 8 + int("click" in obj) + int("grid" in obj) + int("bar" in obj)
	if len(obj) != fields {return {}, "", "invalid state fields"}
	grid: Maybe(Transport_Grid)
	if v, present := obj["grid"]; present {
		g, ok := v.(json.Object)
		if !ok || len(g) != 2 {return {}, "", "invalid state grid"}
		beat, b_ok := g["beat_ticks"].(i64)
		bar, n_ok := g["bar_ticks"].(i64)
		if !b_ok || !n_ok {return {}, "", "invalid state grid"}
		grid = Transport_Grid{int(beat), int(bar)}
	}
	bar: Maybe(Transport_Bar)
	if v, present := obj["bar"]; present {
		value, ok := v.(json.Object)
		if !ok || len(value) != 3 {return {}, "", "invalid state bar"}
		number, n_ok := value["number"].(i64)
		start, s_ok := value["start_tick"].(i64)
		end, e_ok := value["end_tick"].(i64)
		if !n_ok || !s_ok || !e_ok {return {}, "", "invalid state bar"}
		bar = Transport_Bar{int(number), int(start), int(end)}
	}
	click: Maybe(Click_State)
	if v, present := obj["click"]; present {
		value, ok := v.(json.Object)
		if !ok || len(value) != 2 {return {}, "", "invalid state click"}
		enabled, e_ok := value["enabled"].(bool)
		db, d_ok := value["db"].(i64)
		if !e_ok || !d_ok {return {}, "", "invalid state click"}
		click = Click_State{enabled, int(db)}
	}
	tick, t_ok := obj["tick"].(i64)
	frame, f_ok := obj["frame"].(i64)
	playing, p_ok := obj["playing"].(bool)
	looping, l_ok := obj["looping"].(bool)
	rate, r_ok := obj["sample_rate"].(i64)
	dur, d_ok := obj["duration_ticks"].(i64)
	dev, dev_ok := obj["device"].(string)
	range_v, has_range := obj["range"]
	if !t_ok || !f_ok || !p_ok || !l_ok || !r_ok || !d_ok || !dev_ok || !has_range {
		return {}, "", "missing or invalid state field"
	}

	rng: Maybe(Tick_Range)
	if _, is_null := range_v.(json.Null); !is_null {
		robj, robj_ok := range_v.(json.Object)
		if !robj_ok || len(robj) != 2 {return {}, "", "invalid state range"}
		s_tick, s_ok := robj["start_tick"].(i64)
		e_tick, e_ok := robj["end_tick"].(i64)
		if !s_ok || !e_ok {return {}, "", "invalid state range"}
		rng = Tick_Range{int(s_tick), int(e_tick)}
	}

	st := Transport_State {
		tick           = int(tick),
		frame          = int(frame),
		playing        = playing,
		range          = rng,
		looping        = looping,
		sample_rate    = int(rate),
		duration_ticks = int(dur),
		device         = dev,
		click          = click,
		grid           = grid,
		bar            = bar,
	}
	if why := validate_state(st); why != "" {return {}, "", why}
	st.device = ""
	return st, dev, ""
}
