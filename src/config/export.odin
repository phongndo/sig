// Read the native edits for one profile, then emit a standalone Lua snapshot.
// The caller owns the snapshot, compiler state and output in a request arena.
package config

import "../blocks"
import pref "../preferences"
import ws "../workspace"
import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

@(private = "file")
same_layout :: proc(a, b: ^ws.Workspace) -> bool {
	// Node indices can differ after dragging splitters and closing tabs.
	x, xe := ws.encode(a)
	y, ye := ws.encode(b)
	return xe == "" && ye == "" && string(x) == string(y)
}

// Capture the active dock even if it no longer matches the launch preset.
// Named layouts are retained, including any added in the native editor.
effective :: proc(p: ^Profile) -> (^Config, string) {
	c := new(Config)
	c.panels = p.panels
	err: string
	c.settings, err = pref.load_settings_at(p.dir, &p.settings)
	if err != "" {return nil, err}
	c.theme, err = pref.load_theme_at(p.dir, &p.theme)
	if err != "" {return nil, err}
	c.keys, err = pref.load_keys(p.dir, &p.keys)
	if err != "" {return nil, err}
	active, why := resolve(p, pref.CURRENT)
	if why != "" {return nil, why}
	layouts, issue := names(p)
	if issue != "" {return nil, issue}
	slice.sort(layouts)
	items := make([dynamic]Preset, 0, len(layouts) + 1)
	if start, found := preset(p.spec, p.workspace); found && same_layout(&start, &active) {
		c.workspace = p.workspace
	}
	for name, i in layouts {
		if name == pref.CURRENT || i > 0 && layouts[i - 1] == name {continue}
		if _, reserved := pref.builtin(name); reserved {continue}
		tree, problem := resolve(p, name)
		if problem != "" {return nil, fmt.aprintf("workspace %s: %s", name, problem)}
		append(&items, Preset{name, tree})
		if c.workspace == "" && same_layout(&tree, &active) {c.workspace = name}
	}
	if c.workspace == "" {
		for id in ws.Preset {
			tree := ws.preset(id)
			if same_layout(&tree, &active) {c.workspace = ws.preset_name(id); break}
		}
	}
	if c.workspace == "" {
		// Avoid hiding a user preset with the generated name.
		name := "editor"
		for i := 1;; i += 1 {
			found := false
			for &item in items {if item.name == name {found = true; break}}
			if !found {break}
			name = fmt.aprintf("editor-%d", i)
		}
		c.workspace = name
		append(&items, Preset{name, active})
		slice.sort_by(items[:], proc(a, b: Preset) -> bool {return a.name < b.name})
	}
	c.workspaces = items[:]
	return c, ""
}

theme_object :: proc(t: ^pref.Theme) -> (json.Object, string) {
	data, err := pref.theme_encode(t)
	if err != "" {return nil, err}
	raw, issue := json.parse(data, .JSON, true)
	if issue != nil {return nil, "cannot read theme colors"}
	o := raw.(json.Object)
	delete_key(&o, "version")
	return o, ""
}

keys_object :: proc(keys: ^pref.Keymap) -> json.Object {
	o := make(json.Object)
	for cmd in pref.Key_Command {
		buffer: pref.Key_Label
		o[pref.key_info(cmd).id] = strings.clone(pref.key_text(keys[cmd], &buffer, true))
	}
	return o
}

// All string fields are single-line UTF-8. Escape quotes and backslashes
// explicitly so paths, panel text and device names remain data in Lua.
@(private = "file")
quote :: proc(text: string) -> string {
	b: strings.Builder
	strings.write_byte(&b, '"')
	for byte in transmute([]byte)text {
		if byte == '"' || byte == '\\' {strings.write_byte(&b, '\\')}
		strings.write_byte(&b, byte)
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

@(private = "file")
write_fields :: proc(b: ^strings.Builder, section: string, fields: json.Object) {
	fmt.sbprintf(b, "  %s = {{\n", section)
	for key in ordered(fields) {
		field := key
		if section == "keys" {field = fmt.aprintf("[%s]", quote(key))}
		fmt.sbprintf(b, "    %s = ", field)
		#partial switch value in fields[key] {
		case i64:
			fmt.sbprintf(b, "%d", value)
		case bool:
			fmt.sbprintf(b, "%t", value)
		case string:
			strings.write_string(b, quote(value))
		case json.Array:
			strings.write_string(b, "{ ")
			for item, i in value {
				if i > 0 {strings.write_string(b, ", ")}
				strings.write_string(b, quote(item.(string)))
			}
			strings.write_string(b, " }")
		}
		strings.write_string(b, ",\n")
	}
	strings.write_string(b, "  },\n")
}

@(private = "file")
write_block :: proc(b: ^strings.Builder, node: ^blocks.Block, pad: string) {
	k := node.kind
	kinds, sources, tones := blocks.KIND_NAMES, blocks.SOURCE_NAMES, blocks.TONE_NAMES
	fmt.sbprintf(b, "ui.%s(", kinds[k])
	switch k {
	case .Column, .Row:
		strings.write_string(b, "{\n")
		next := fmt.aprintf("%s  ", pad)
		for &child in node.children {
			strings.write_string(b, next)
			write_block(b, &child, next)
			strings.write_string(b, ",\n")
		}
		fmt.sbprintf(b, "%s}}", pad)
	case .Label, .Heading:
		strings.write_string(b, quote(node.text))
	case .Button:
		strings.write_string(b, quote(pref.key_info(node.command).id))
	case .Readout, .Meter, .Control:
		strings.write_string(b, quote(sources[node.source]))
	case .Space:
		if node.height >
		   0 {fmt.sbprintf(b, "%d", node.height)} else {strings.write_string(b, "nil")}
	case .Divider:
	}
	options := make([dynamic]string, 0, 4)
	if node.weight != 1 {append(&options, fmt.aprintf("weight = %d", node.weight))}
	if (k == .Column || k == .Row) &&
	   node.gap != 4 {append(&options, fmt.aprintf("gap = %d", node.gap))}
	if node.height != 0 && k != .Space {append(&options, fmt.aprintf("height = %d", node.height))}
	if node.text != "" &&
	   k != .Label &&
	   k != .Heading {append(&options, fmt.aprintf("text = %s", quote(node.text)))}
	if node.tone != .Normal {append(&options, fmt.aprintf("tone = %s", quote(tones[node.tone])))}
	if len(options) > 0 {
		if k != .Divider {strings.write_string(b, ", ")}
		fmt.sbprintf(b, "{{ %s }}", strings.join(options[:], ", "))
	}
	strings.write_byte(b, ')')
}

@(private = "file")
export_tab :: proc(panels: []blocks.Panel, id: ws.Panel) -> string {
	if slot, custom := ws.custom_index(id); custom {return quote(panels[slot].id)}
	return quote(ws.panel_name(id))
}

@(private = "file")
write_layout :: proc(
	b: ^strings.Builder,
	panels: []blocks.Panel,
	tree: ^ws.Workspace,
	i: int,
	pad: string,
) {
	n := &tree.nodes[i]
	if n.kind == .Split {
		#assert(ws.RATIO_SCALE == 10000)
		axis := "horizontal" if n.axis == .Horizontal else "vertical"
		next := fmt.aprintf("%s  ", pad)
		fmt.sbprintf(b, "dock.%s(0.%04d,\n%s", axis, n.ratio, next)
		write_layout(b, panels, tree, n.first, next)
		fmt.sbprintf(b, ",\n%s", next)
		write_layout(b, panels, tree, n.second, next)
		fmt.sbprintf(b, "\n%s)", pad)
	} else if n.tab_count == 1 {
		strings.write_string(b, export_tab(panels, n.active))
	} else {
		strings.write_string(b, "dock.tabs({ ")
		for tab, j in n.tabs[:n.tab_count] {
			if j != 0 {strings.write_string(b, ", ")}
			strings.write_string(b, export_tab(panels, tab))
		}
		fmt.sbprintf(b, " }}, %s)", export_tab(panels, n.active))
	}
}

@(private = "file")
lua_text :: proc(c: ^Config) -> (string, string) {
	if len(c.workspaces) >
	   MAX_LAYOUTS {return "", fmt.aprintf("export supports %d workspaces including the active layout", MAX_LAYOUTS)}
	theme, err := theme_object(&c.theme)
	if err != "" {return "", err}
	settings := pref.settings_object(&c.settings)
	delete_key(&settings, "version")
	b: strings.Builder
	strings.write_string(&b, "local ui, dock = sig.ui, sig.layout\n\nreturn sig.config({\n")
	write_fields(&b, "settings", settings)
	write_fields(&b, "keys", keys_object(&c.keys))
	write_fields(&b, "theme", theme)
	if len(c.panels) > 0 {
		strings.write_string(&b, "  panels = {\n")
		for &panel in c.panels {
			fmt.sbprintf(&b, "    [%s] = ui.panel(%s, ", quote(panel.id), quote(panel.title))
			write_block(&b, &panel.root, "    ")
			fmt.sbprintf(&b, ", {{ padding = %d }}),\n", panel.padding)
		}
		strings.write_string(&b, "  },\n")
	}
	if len(c.workspaces) > 0 {
		strings.write_string(&b, "  workspaces = {\n")
		for &item in c.workspaces {
			if !bound(&item.tree, c.panels) {return "", "unbound panel in exported layout"}
			fmt.sbprintf(&b, "    [%s] = ", quote(item.name))
			write_layout(&b, c.panels, &item.tree, item.tree.root, "    ")
			strings.write_string(&b, ",\n")
		}
		strings.write_string(&b, "  },\n")
	}
	fmt.sbprintf(&b, "  workspace = %s,\n}})\n", quote(c.workspace))
	if len(strings.to_string(b)) >
	   MAX_BYTES {return "", "expanded Lua source exceeds the configuration size limit"}
	return strings.to_string(b), ""
}

// Verify that a fresh reader with factory defaults sees identical values.
// No live profile, user files or VM state take part in this second pass.
export_lua :: proc(c: ^Config) -> (string, string) {
	text, err := lua_text(c)
	if err != "" {return "", err}
	checked, why := compile(transmute([]byte)text)
	if why != "" {return "", fmt.aprintf("cannot verify exported Lua: %s", why)}
	again, problem := lua_text(checked)
	if problem != "" ||
	   checked.base != c.base ||
	   text != again {return "", "exported Lua did not round-trip"}
	return text, ""
}
