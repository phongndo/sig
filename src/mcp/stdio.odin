package mcp

import "../api"
import "core:bufio"
import "core:encoding/json"
import "core:io"
import "core:mem/virtual"
import "core:os"

// Single reader, one request at a time. Recover framing after a long line
// without interpreting any suffix of the discarded frame as a new request.
serve :: proc(root: string, grants: api.Grants) {
	tools, parse_err := json.parse(#load("tools.json", string), .JSON, true)
	assert(parse_err == nil)
	defer json.destroy_value(tools)
	available := make(json.Array)
	defer delete(available)
	for tool in tools.(json.Array) {
		name := tool.(json.Object)["name"].(string)
		if name == "sig_new" && !grants.allow_new {continue}
		if name == "sig_midi_import" && grants.midi_dir == "" {continue}
		if (name == "sig_import" || name == "sig_audio_import") &&
		   grants.import_dir == "" {continue}
		if name == "sig_transport" && !grants.transport {continue}
		if (name == "sig_library_list" || name == "sig_library_use") &&
		   grants.library_dir == "" {continue}
		append(&available, tool)
	}
	server := Server {
		root   = root,
		tools  = available,
		grants = grants,
	}
	reader: bufio.Reader
	bufio.reader_init(&reader, io.to_reader(os.to_stream(os.stdin)), 2 << 20)
	defer bufio.reader_destroy(&reader)
	for {
		line, err := bufio.reader_read_slice(&reader, '\n')
		if err == .Buffer_Full {
			for err == .Buffer_Full {
				_, err = bufio.reader_read_slice(&reader, '\n')
			}
			line = nil
		}
		if err != nil {return}

		arena: virtual.Arena
		if virtual.arena_init_growing(&arena) != nil {return}
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		context.temp_allocator = context.allocator

		reply := dispatch(&server, line)
		if reply == nil {continue}
		data, encode_err := json.unparse(reply, {sort_maps_by_key = true})
		if encode_err != nil {return}
		if n, e := os.write(os.stdout, transmute([]byte)data); e != nil || n != len(data) {return}
		if _, e := os.write(os.stdout, transmute([]byte)string("\n")); e != nil {return}
	}
}
