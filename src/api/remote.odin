package api

import "../ipc"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:strings"
import "core:time"

// Stateless remote live-transport bridge for MCP callers after upstream
// capability checks. Validates args via ipc.decode_request and returns the
// strict transport response wire JSON on success or structured API error JSON.
transport :: proc(root: string, obj: json.Object) -> ([]byte, bool) {
	if obj == nil {return failure("invalid", "expected a JSON object")}

	caller_rid := ""
	if rv, has_rid := obj["request_id"]; has_rid {
		if rs, ok := rv.(string); ok {caller_rid = rs}
	}
	if root == "" {
		return failure("invalid", "project root is required", request_id = caller_rid)
	}
	if "version" in obj {
		return failure("invalid", "unexpected field version", request_id = caller_rid)
	}
	for k, v in obj {
		if _, is_float := v.(f64); is_float {
			return failure("invalid", fmt.aprintf("invalid %s", k), request_id = caller_rid)
		}
	}

	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	sa := vm.arena_allocator(&scratch)

	wrapped := make(json.Object, len(obj) + 2, sa)
	for k, v in obj {wrapped[k] = v}
	wrapped["version"] = i64(ipc.TRANSPORT_VERSION)
	if "request_id" not_in obj {
		wrapped["request_id"] = fmt.aprintf("tr-%x", u64(time.tick_now()._nsec), allocator = sa)
	}

	raw_req, m_err := json.marshal(wrapped, {sort_maps_by_key = true}, sa)
	if m_err != nil {
		return failure("invalid", "cannot encode transport request", request_id = caller_rid)
	}
	req, dec_err := ipc.decode_request(raw_req, sa)
	if dec_err != "" {
		return failure("invalid", dec_err, request_id = caller_rid)
	}

	resp, call_err := ipc.call_transport(root, req, ipc.DEFAULT_TIMEOUT, sa)
	if call_err != "" {
		return transport_ipc_error(call_err, caller_rid)
	}
	if !resp.ok {
		return transport_server_error(resp)
	}

	out, enc_err := ipc.encode_response(resp, context.allocator)
	if enc_err != "" {
		return failure("internal", enc_err, resp.revision, resp.request_id)
	}
	return out, true
}

@(private = "file")
transport_ipc_error :: proc(err, request_id: string) -> ([]byte, bool) {
	switch err {
	case "no active session":
		return failure(
			"unavailable",
			"no live Sig desktop session is open for this project; open the project in the editor to control live playback",
			request_id = request_id,
		)
	case "ipc timeout":
		return failure(
			"timeout",
			"live Sig desktop session did not respond in time",
			request_id = request_id,
		)
	case "session owned by another user", "peer uid mismatch":
		return failure("denied", err, request_id = request_id)
	}
	return failure("unavailable", err, request_id = request_id)
}

@(private = "file")
transport_server_error :: proc(resp: ipc.Transport_Response) -> ([]byte, bool) {
	code := "transport"
	if strings.contains(resp.error, "revision") || strings.contains(resp.error, "conflict") {
		code = "conflict"
	}
	if !resp.has_state {
		return failure(code, resp.error, resp.revision, resp.request_id)
	}
	// Preserve structured API error envelope while attaching live state when supplied.
	return reply(struct {
			ok:         bool,
			error:      struct {
				code, message: string,
			},
			revision:   int,
			request_id: string,
			state:      ipc.Transport_State,
		}{false, {code, resp.error}, resp.revision, resp.request_id, resp.state}, false)
}
