package config

import "../files"
import pref "../preferences"
import ws "../workspace"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"

// Profiles are immutable. Mutable editor state lives outside the source and
// never leaks into project files. The entire generation belongs to one arena.
Profile :: struct {
	using spec:                   ^Config,
	home, dir, layouts, revision: string,
}

@(private)
join :: proc(dir, leaf: string) -> string {
	if dir == "" {return ""}
	when ODIN_OS == .Windows {return fmt.aprintf("%s\\%s", dir, leaf)} else {return fmt.aprintf("%s/%s", dir, leaf)}
}

unconfigured :: proc(home: string) -> ^Profile {
	p := new(Profile)
	p.home, p.dir, p.revision = home, home, "none"
	p.layouts = join(home, "workspaces")
	p.spec = new(Config)
	p.base = defaults()
	return p
}

@(private)
inherit_values :: proc(home: string) -> (Values, string) {
	v: Values
	err: string
	v.settings, err = pref.load_settings_at(home)
	if err != "" {return {}, err}
	v.keys, err = pref.load_keys(home)
	if err != "" {return {}, err}
	v.theme, err = pref.load_theme_at(home)
	return v, err
}

// The original settings are inherited for fields the script omits. Native
// edits in a Lua profile never rewrite code or shadow future script versions.
from_source :: proc(home: string, data: []byte) -> (^Profile, string) {
	base, why := inherit_values(home)
	if why != "" {return nil, why}
	spec, err := compile(data, &base)
	if err != "" {return nil, err}
	p := new(Profile)
	p.spec, p.home, p.revision = spec, home, pref.source_revision(data)
	p.dir = join(home, fmt.aprintf("state-%s", p.revision[:32]))
	p.layouts = join(p.dir, "workspaces")
	return p, ""
}

// File previews have no connection to personal preferences or writable
// workspace state. Loading a musical project never searches for scripts.
preview :: proc(path: string) -> (^Profile, string) {
	data, why := files.read(path, MAX_BYTES)
	if why != "" {return nil, why}
	return from_source("", data)
}

load :: proc(home: string) -> (^Profile, string) {
	data, rev, err := pref.read_source(home, MAX_BYTES)
	if err != "" {return nil, err}
	if rev == "none" {return unconfigured(home), ""}
	return from_source(home, data)
}

resolve :: proc(p: ^Profile, name: string) -> (ws.Workspace, string) {
	if name == pref.CURRENT && p.workspace != "" {
		file := pref.workspace_path(p.layouts)
		defer delete(file)
		if _, err := os.lstat(file, context.temp_allocator); file == "" || err == .Not_Exist {
			if value, ok := preset(p.spec, p.workspace); ok {return value, ""}
		}
	}
	if value, ok := preset(p.spec, name); ok {return value, ""}
	w, why := pref.resolve(p.layouts, name)
	if why != "" {return {}, why}
	if !bound(&w, p.panels) {return {}, "workspace requires custom panels missing from config.lua"}
	return w, ""
}

names :: proc(p: ^Profile) -> ([]string, string) {
	raw: []string
	err: string
	if p.layouts != "" {raw, err = pref.list(p.layouts)}
	if err != "" {return nil, err}
	if len(p.workspaces) == 0 {return raw, ""}
	items := make([]string, len(raw) + len(p.workspaces))
	for &ws, i in p.workspaces {items[i] = strings.clone(ws.name)}
	copy(items[len(p.workspaces):], raw)
	delete(raw)
	return items, ""
}

// Library and plug-in location queries use the same snapshot as Settings.
// The caller receives value-owned paths, with no references into this arena.
effective_settings :: proc() -> (pref.Settings, string) {
	tmp: vm.Arena
	defer vm.arena_destroy(&tmp)
	context.allocator = vm.arena_allocator(&tmp)
	p, why := load(pref.settings_dir())
	if why != "" {return pref.settings_default(), "invalid config.lua (run sig config check)"}
	return pref.load_settings_at(p.dir, &p.settings)
}
