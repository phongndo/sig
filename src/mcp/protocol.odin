#+feature dynamic-literals
package mcp

import "core:encoding/json"

import "../api"
import "../wire"

MODERN :: "2026-07-28"
LEGACY :: "2025-11-25"
PREFIX :: "io.modelcontextprotocol/"

Server :: struct {
	root:   string,
	grants: api.Grants,
	tools:  json.Array,
	// Only the older initialize handshake retains connection state.
	legacy: enum {
		None,
		Initializing,
		Ready,
	},
}

server_info :: proc() -> json.Object {
	return {"name" = "sig", "version" = api.VERSION}
}

supported :: proc() -> json.Array {
	return {MODERN, LEGACY, "2025-06-18"}
}

failure :: proc(
	id: json.Value,
	code: int,
	message: string,
	data: json.Value = nil,
) -> json.Object {
	err := json.Object {
		"code"    = i64(code),
		"message" = message,
	}
	if data != nil {err["data"] = data}
	return {"jsonrpc" = "2.0", "id" = id, "error" = err}
}

result :: proc(
	id: json.Value,
	body: json.Object,
	modern: bool,
	cacheable := false,
) -> json.Object {
	body := body
	if modern {
		body["resultType"] = "complete"
		body["_meta"] = json.Object {
			PREFIX + "serverInfo" = server_info(),
		}
		if cacheable {
			body["ttlMs"] = i64(60_000)
			body["cacheScope"] = "private"
		}
	}
	return {"jsonrpc" = "2.0", "id" = id, "result" = body}
}

valid_client :: proc(v: json.Value) -> bool {
	info, ok := v.(json.Object)
	return(
		ok &&
		(info["name"].(string) or_else "") != "" &&
		(info["version"].(string) or_else "") != "" \
	)
}

dispatch :: proc(server: ^Server, line: []byte) -> json.Object {
	if len(line) == 0 {return failure(nil, -32600, "Frame exceeds 2 MiB")}
	if !wire.safe(line) {return failure(nil, -32700, "Malformed JSON or message outside limits")}
	value, err := json.parse(line, .JSON, true)
	if err != nil {return failure(nil, -32700, "Parse error")}
	request, object := value.(json.Object)
	method, named := request["method"].(string)
	id, has_id := request["id"]
	_, str_id := id.(string)
	_, int_id := id.(i64)
	if !object || has_id && !(str_id || int_id) {
		return failure(nil, -32600, "Invalid request")
	}
	// Correlate errors whenever the sender provided a readable request ID.
	if (request["jsonrpc"].(string) or_else "") != "2.0" || !named {
		return failure(id, -32600, "Invalid request")
	}
	params, got_params := request["params"].(json.Object)
	if !has_id {
		if method == "notifications/initialized" && server.legacy == .Initializing {
			server.legacy = .Ready
		}
		return nil
	}
	if "params" in request && !got_params {return failure(id, -32602, "Expected object params")}
	meta, got_meta := params["_meta"].(json.Object)
	if "_meta" in params && !got_meta {return failure(id, -32602, "Expected object _meta")}
	const_version :: PREFIX + "protocolVersion"
	const_caps :: PREFIX + "clientCapabilities"
	const_client :: PREFIX + "clientInfo"

	modern := const_version in meta || const_caps in meta
	if modern || (server.legacy == .None && method != "initialize") {
		version, version_ok := meta[const_version].(string)
		_, capabilities_ok := meta[const_caps].(json.Object)
		if !version_ok || !capabilities_ok {
			return failure(
				id,
				-32602,
				"Missing or invalid protocolVersion or clientCapabilities in _meta",
			)
		}
		if version != MODERN {
			return failure(
				id,
				-32022,
				"Unsupported protocol version",
				json.Object{"supported" = supported(), "requested" = version},
			)
		}
		if const_client in meta && !valid_client(meta[const_client]) {
			return failure(id, -32602, "Invalid clientInfo")
		}
		if method == "server/discover" {
			return result(
				id,
				{
					"supportedVersions" = supported(),
					"capabilities" = json.Object{"tools" = json.Object{}},
				},
				true,
				true,
			)
		}
	} else if method == "initialize" {
		if server.legacy != .None {return failure(id, -32600, "Already initialized")}
		version, ok := params["protocolVersion"].(string)
		_, capabilities_ok := params["capabilities"].(json.Object)
		if !ok || !valid_client(params["clientInfo"]) || !capabilities_ok {
			return failure(id, -32602, "Expected protocolVersion, capabilities and clientInfo")
		}
		if version != "2025-06-18" {version = LEGACY}
		server.legacy = .Initializing
		return result(
			id,
			{
				"protocolVersion" = version,
				"serverInfo" = server_info(),
				"capabilities" = json.Object{"tools" = json.Object{}},
			},
			false,
		)
	} else if method == "ping" {
		return result(id, {}, false)
	} else if server.legacy != .Ready {
		return failure(id, -32600, "Expected notifications/initialized")
	}
	switch method {
	case "tools/list":
		if "cursor" in params {return failure(id, -32602, "Invalid cursor")}
		return result(id, {"tools" = server.tools}, modern, true)
	case "tools/call":
		return invoke(server, id, modern, params)
	case:
		return failure(id, -32601, "Method not found")
	}
}

invoke :: proc(server: ^Server, id: json.Value, modern: bool, params: json.Object) -> json.Object {
	name, named := params["name"].(string)
	args, object := params["arguments"].(json.Object)
	if !named || "arguments" in params && !object {
		return failure(id, -32602, "Expected a tool name and optional arguments object")
	}
	for tool in server.tools {
		if tool.(json.Object)["name"].(string) != name {continue}
		method := name[len("sig_"):]
		if method == "history" {
			action, ok := args["action"].(string)
			if !ok || action != "undo" && action != "redo" {
				return tool_result(
					id,
					modern,
					`{"ok":false,"error":{"code":"invalid","message":"Expected undo or redo"}}`,
					false,
				)
			}
			method = action
			delete_key(&args, "action")
		}
		response, ok := api.call_object(server.root, method, args, "mcp", server.grants)
		return tool_result(id, modern, string(response), ok)
	}
	return failure(id, -32602, "Unknown tool")
}

tool_result :: proc(id: json.Value, modern: bool, data: string, ok: bool) -> json.Object {
	value, err := json.parse(data, .JSON, true)
	if err != nil {return failure(id, -32603, "Invalid API response")}
	return result(
		id,
		{
			"content" = json.Array{json.Object{"type" = "text", "text" = data}},
			"structuredContent" = value,
			"isError" = !ok,
		},
		modern,
	)
}
