// Compile user Lua into owned native values. Use a request or profile arena.
// Project documents, the DSP plan, and the renderer never contain Lua state.
package config

import "../blocks"
import "../luavm"
import pref "../preferences"
import ws "../workspace"
import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

VERSION :: 1
MAX_BYTES :: luavm.MAX_SOURCE_BYTES
MAX_LAYOUTS :: 16
PRELUDE :: #load("blocks.lua", string)
FIELDS :: [?]string{"version", "settings", "keys", "theme", "panels", "workspaces", "workspace"}

Values :: struct {
	settings: pref.Settings,
	keys:     pref.Keymap,
	theme:    pref.Theme,
}

Preset :: struct {
	name: string,
	tree: ws.Workspace,
}

Config :: struct {
	using base: Values,
	panels:     []blocks.Panel,
	workspaces: []Preset,
	workspace:  string,
}

defaults :: proc() -> Values {
	return {pref.settings_default(), pref.key_defaults(), pref.theme_default()}
}

@(private)
brief :: proc(s: string) -> string {
	if len(s) > 128 {return "(too long)"}
	for ch in s {if ch < 32 || ch >= 127 && ch <= 159 {return "(invalid characters)"}}
	return s
}

@(private)
ordered :: proc(o: json.Object) -> []string {
	out := make([]string, len(o))
	i := 0
	for name in o {out[i] = name; i += 1}
	slice.sort(out)
	return out
}

@(private)
fields :: proc(obj: json.Object, key: string, limit: int) -> (json.Object, string) {
	raw, exists := obj[key]
	if !exists {return nil, ""}
	value, ok := raw.(json.Object)
	if !ok {return nil, fmt.aprintf("%s must be a table with string keys", key)}
	if len(value) >
	   limit {return nil, fmt.aprintf("%s exceeds the limit of %d entries", key, limit)}
	return value, ""
}

@(private)
read_settings :: proc(cfg: ^Config, obj: json.Object) -> string {
	values, err := fields(obj, "settings", len(pref.SETTING_KEYS))
	if err != "" {return err}
	if len(values) == 0 {return ""}
	base := pref.settings_object(&cfg.settings)
	for key in ordered(values) {
		if key == "version" ||
		   key not_in base {return fmt.aprintf("unknown setting %q", brief(key))}
		// Validate via the existing setting rules, preserving strict Lua
		// number, boolean and string types. Never coerce numeric strings.
		v := values[key]
		text: string
		#partial switch x in v {
		case i64:
			if _, valid := base[key].(i64);
			   !valid {return fmt.aprintf("wrong type for settings.%s", key)}
			text = fmt.aprintf("%d", x)
		case bool:
			if _, valid := base[key].(bool);
			   !valid {return fmt.aprintf("wrong type for settings.%s", key)}
			text = "true" if x else "false"
		case string:
			if _, valid := base[key].(string);
			   !valid {return fmt.aprintf("wrong type for settings.%s", key)}
			text = x
		case:
			return fmt.aprintf("invalid value for settings.%s", key)
		}
		if why := pref.change_settings(&cfg.settings, []pref.Setting_Change{{key, text}});
		   why != "" {
			return fmt.aprintf("settings.%s — %s", key, why)
		}
	}
	return ""
}

@(private)
read_keys :: proc(cfg: ^Config, obj: json.Object) -> string {
	values, err := fields(obj, "keys", len(pref.Key_Command))
	if err != "" {return err}
	if len(values) == 0 {return ""}
	explicit: [pref.Key_Command]bool
	for name in ordered(values) {
		cmd, known := pref.key_find(name)
		if !known {return fmt.aprintf("unknown command %q in keys", brief(name))}
		v, ok := values[name].(string)
		if !ok {return fmt.aprintf("keys[%q] must be a chord string", name)}
		chord: pref.Chord
		if v != "" {
			chord, ok = pref.parse_chord(v)
			if !ok {return fmt.aprintf("invalid chord for keys[%q]", name)}
		}
		cfg.keys[cmd] = chord
		explicit[cmd] = true
	}
	pref.key_keep_assignments(&cfg.keys, explicit)
	// Validate the final set so the order of declarations never prevents swaps.
	for cmd in pref.Key_Command {
		if why := pref.key_set(&cfg.keys, cmd, cfg.keys[cmd]); why != "" {
			return fmt.aprintf("keys[%q] — %s", pref.key_info(cmd).id, why)
		}
	}
	return ""
}

@(private)
read_theme :: proc(cfg: ^Config, obj: json.Object) -> string {
	if "theme" not_in obj {return ""}
	values, err := fields(obj, "theme", 3 + pref.SCALAR_COLORS)
	if err != "" {return err}
	if "version" in values {return "theme.version belongs at the root of config.lua"}
	values["version"] = i64(pref.THEME_VERSION)
	data, issue := json.marshal(values, {sort_maps_by_key = true})
	if issue != nil {return "invalid theme"}
	cfg.theme, err = pref.theme_decode(data)
	if err != "" {return fmt.aprintf("theme — %s", err)}
	return ""
}

@(private)
read_panels :: proc(cfg: ^Config, obj: json.Object) -> string {
	panels, err := fields(obj, "panels", ws.CUSTOM_COUNT)
	if err != "" {return err}
	cfg.panels = make([]blocks.Panel, len(panels))
	for id, i in ordered(panels) {
		if !pref.valid_slug(id) {return fmt.aprintf("invalid custom panel ID %q", brief(id))}
		if _, reserved := ws.parse_panel(id);
		   reserved {return fmt.aprintf("reserved panel ID %q", id)}
		cfg.panels[i], err = blocks.decode(id, panels[id])
		if err != "" {return err}
	}
	return ""
}

@(private)
read_layouts :: proc(cfg: ^Config, obj: json.Object) -> string {
	presets, err := fields(obj, "workspaces", MAX_LAYOUTS)
	if err != "" {return err}
	cfg.workspaces = make([]Preset, len(presets))
	for name, i in ordered(presets) {
		_, builtin := pref.builtin(name)
		if !pref.valid_slug(name) ||
		   name == pref.CURRENT ||
		   builtin {return fmt.aprintf("invalid or reserved workspace ID %q", brief(name))}
		cfg.workspaces[i].name = strings.clone(name)
		cfg.workspaces[i].tree, err = layout(presets[name], cfg.panels, name)
		if err != "" {return err}
	}
	if v, exists := obj["workspace"]; exists {
		id, ok := v.(string)
		if !ok {return "workspace must name an existing layout"}
		if _, found := preset(cfg, id);
		   !found {return fmt.aprintf("unknown starting workspace %q", brief(id))}
		cfg.workspace = strings.clone(id)
	}
	return ""
}

preset :: proc(cfg: ^Config, name: string) -> (ws.Workspace, bool) {
	if cfg != nil {
		for &p in cfg.workspaces {if p.name == name {return p.tree, true}}
	}
	if p, ok := pref.builtin(name); ok {return ws.preset(p), true}
	return {}, false
}

compile :: proc(source: []byte, initial: ^Values = nil) -> (^Config, string) {
	value, why := luavm.evaluate(source, PRELUDE)
	if why != "" {return nil, why}
	obj, ok := value.(json.Object)
	if !ok {return nil, "return sig.config { ... } with named fields"}
	if len(obj) > len(FIELDS) {return nil, "unexpected fields in config.lua"}
	version, valid := obj["version"].(i64)
	if !valid || version != VERSION {return nil, "expected config version 1 or sig.config { ... }"}
	for key in ordered(obj) {
		known := false
		for field in FIELDS {if key == field {known = true; break}}
		if !known {return nil, fmt.aprintf("unknown configuration field %q", brief(key))}
	}
	cfg := new(Config)
	if initial != nil {cfg.base = initial^} else {cfg.base = defaults()}
	if err := read_settings(cfg, obj); err != "" {return nil, err}
	if err := read_keys(cfg, obj); err != "" {return nil, err}
	if err := read_theme(cfg, obj); err != "" {return nil, err}
	if err := read_panels(cfg, obj); err != "" {return nil, err}
	if err := read_layouts(cfg, obj); err != "" {return nil, err}
	return cfg, ""
}
