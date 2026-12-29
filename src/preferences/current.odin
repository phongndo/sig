package preferences

import ws "../workspace"
import "core:fmt"
import "core:os"
import "core:strings"

// The editor keeps one working layout distinct from saved, reusable layouts.
CURRENT :: "current"

builtin :: proc(name: string) -> (ws.Preset, bool) {
	for p in ws.Preset {
		if strings.equal_fold(name, ws.preset_name(p)) {return p, true}
	}
	return .Studio, false
}

workspace_path :: proc(dir: string) -> string {
	if dir == "" {return ""}
	when ODIN_OS == .Windows {return fmt.aprintf("%s\\current.json", dir)} else {return fmt.aprintf("%s/current.json", dir)}
}

resolve :: proc(dir, name: string) -> (ws.Workspace, string) {
	if p, ok := builtin(name); ok {return ws.preset(p), ""}
	if name == CURRENT {
		if dir == "" {return ws.preset(.Studio), ""}
		path := workspace_path(dir)
		defer delete(path)
		if _, err := os.lstat(path, context.temp_allocator);
		   err == .Not_Exist {return ws.preset(.Studio), ""}
	}
	return load(dir, name)
}
