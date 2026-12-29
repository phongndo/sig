// A local list of paths, kept out of project history and exported Lua.
// Loading this file never opens or stats any listed project.
package preferences

import "../files"
import "../wire"
import "core:encoding/json"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

RECENT_LIMIT :: 12
@(private)
RECENT_FILE :: "recent.json"
@(private)
RECENT_BYTES :: RECENT_LIMIT * size_of(Setting_Path) * 6 + 1024

Recent_Projects :: struct {
	paths: [RECENT_LIMIT]Setting_Path,
	count: int,
}

recent_path :: proc(r: ^Recent_Projects, i: int) -> string {
	if i < 0 || i >= r.count {return ""}
	path := string(r.paths[i][:])
	n := strings.index_byte(path, 0)
	return path[:n] if n >= 0 else path
}

@(private)
valid_recent :: proc(path: string) -> bool {
	if len(path) > size_of(Setting_Path) ||
	   !utf8.valid_string(path) ||
	   !strings.has_suffix(path, ".sigproj") {return false}
	for c in path {if c < 32 || c == 127 {return false}}
	when ODIN_OS == .Windows {
		buf: [512]byte
		_, ok := valid_windows_abs_dir(path, &buf)
	} else {
		_, ok := valid_posix_abs_dir(path)
	}
	return ok
}

@(private)
same_recent :: proc(a, b: string) -> bool {
	when ODIN_OS == .Windows {return strings.equal_fold(a, b)} else {return a == b}
}

@(private)
read_recent :: proc(dir: string, fd: files.Directory, r: ^Recent_Projects) -> string {
	exists, why := settings_regular(dir, fd, RECENT_FILE)
	if why != "" || !exists {return why}
	data, err := files.read_leaf(fd, RECENT_FILE, RECENT_BYTES)
	if err != "" || !wire.safe(data) {return "Cannot read recent.json"}
	raw, issue := json.parse(data, .JSON, true)
	obj, is_obj := raw.(json.Object)
	if issue != nil || !is_obj || len(obj) != 2 {return "Invalid recent project list"}
	version, is_version := obj["version"].(i64)
	list, is_array := obj["projects"].(json.Array)
	if !is_version ||
	   version != 1 ||
	   !is_array ||
	   len(list) > RECENT_LIMIT {return "Invalid recent project list"}
	for item, i in list {
		path, ok := item.(string)
		if !ok || !valid_recent(path) {return "Invalid recent project path"}
		for j in 0 ..< i {if same_recent(path, recent_path(r, j)) {return "Duplicate recent project path"}}
		copy(r.paths[i][:], path)
		r.count += 1
	}
	return ""
}

load_recent :: proc(dir: string, r: ^Recent_Projects) -> string {
	r^ = {}
	if dir == "" {return ""}
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	fd, why := settings_open(dir, false)
	if fd == files.INVALID {return why}
	defer files.close(fd)
	why = read_recent(dir, fd, r)
	if why != "" {r^ = {}}
	return why
}

// Serialize changes under the same short per-user lock as settings.
// Forget only touches the list, even when a volume has gone offline.
change_recent :: proc(dir, root: string, forget := false) -> string {
	if dir == "" {return "No settings folder"}
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	path := root
	if !forget {
		abs, err := os.get_absolute_path(root, context.allocator)
		if err != nil {return "Cannot resolve recent project path"}
		path = abs
	}
	if !valid_recent(path) {return "Unsupported recent project path"}
	fd, why := settings_open(dir, true)
	if fd == files.INVALID {return why}
	defer files.close(fd)
	r := new(Recent_Projects)
	if err := read_recent(dir, fd, r); err != "" {return err}
	if !forget && same_recent(recent_path(r, 0), path) {return ""}
	list := make(json.Array, 0, RECENT_LIMIT)
	if !forget {append(&list, path)}
	for i in 0 ..< r.count {
		item := recent_path(r, i)
		if !same_recent(path, item) {append(&list, item)}
		if len(list) == RECENT_LIMIT {break}
	}
	if forget && len(list) == r.count {return ""}
	obj := make(json.Object, 2)
	obj["version"] = i64(1)
	obj["projects"] = list
	data, issue := json.marshal(obj, {sort_maps_by_key = true})
	if issue != nil || len(data) > RECENT_BYTES {return "Cannot encode recent project list"}
	if !files.matches(fd, dir) {return "Settings folder changed"}
	return files.publish_leaf(fd, RECENT_FILE, data, true)
}
