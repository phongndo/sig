package config

import "../blocks"
import ws "../workspace"
import "core:encoding/json"
import "core:fmt"
import "core:math"

@(private)
Composer :: struct {
	tree:   ws.Workspace,
	panels: []blocks.Panel,
	count:  int,
	seen:   [ws.Panel]bool,
}

@(private)
resolve_panel :: proc(panels: []blocks.Panel, name: string) -> (ws.Panel, bool) {
	if p, ok := ws.parse_panel(name); ok && int(p) < ws.BUILTIN_COUNT {return p, true}
	for panel, i in panels {if name == panel.id {return ws.custom_panel(i), true}}
	return {}, false
}

@(private)
add_tab :: proc(c: ^Composer, n: ^ws.Node, name, path: string) -> string {
	p, ok := resolve_panel(c.panels, name)
	if !ok {return fmt.aprintf("%s references an unknown panel %q", path, brief(name))}
	if c.seen[p] {return fmt.aprintf("%s repeats panel %q", path, name)}
	n.tabs[n.tab_count] = p
	n.tab_count += 1
	c.seen[p] = true
	return ""
}

@(private)
split_ratio :: proc(raw: json.Value) -> int {
	v, ok := raw.(f64)
	if !ok || !(v > 0 && v < 1) {return 0}
	return int(math.round(v * f64(ws.RATIO_SCALE)))
}

@(private)
compose :: proc(c: ^Composer, value: json.Value, path: string) -> (int, string) {
	if c.count == ws.MAX_NODES {return -1, fmt.aprintf("%s exceeds the split limit", path)}
	i := c.count
	c.count += 1
	n := &c.tree.nodes[i]
	if name, ok := value.(string); ok {
		n.kind = .Leaf
		if err := add_tab(c, n, name, path); err != "" {return -1, err}
		n.active = n.tabs[0]
		return i, ""
	}
	obj, ok := value.(json.Object)
	if !ok {return -1, fmt.aprintf("%s must be a panel ID, tabs or a split", path)}
	if "tabs" in obj {
		tabs, valid := obj["tabs"].(json.Array)
		if !valid ||
		   len(tabs) < 1 ||
		   len(tabs) > ws.PANEL_COUNT ||
		   len(obj) != 2 ||
		   "active" not_in obj {
			return -1, fmt.aprintf("%s requires a nonempty list of tabs and an active ID", path)
		}
		n.kind = .Leaf
		for tab, j in tabs {
			name, _ := tab.(string)
			if err := add_tab(c, n, name, fmt.aprintf("%s.tabs[%d]", path, j + 1));
			   err != "" {return -1, err}
		}
		active, _ := obj["active"].(string)
		selected, found := resolve_panel(c.panels, active)
		if found {
			for p in n.tabs[:n.tab_count] {if p == selected {n.active = p; return i, ""}}
		}
		return -1, fmt.aprintf("%s.active must name a tab in this group", path)
	}
	if len(obj) != 4 || "first" not_in obj || "second" not_in obj || "ratio" not_in obj {
		return -1, fmt.aprintf("%s requires axis, ratio, first and second", path)
	}
	n.kind = .Split
	axis, _ := obj["axis"].(string)
	switch axis {
	case "horizontal":
		n.axis = .Horizontal
	case "vertical":
		n.axis = .Vertical
	case:
		return -1, fmt.aprintf("%s.axis must be horizontal or vertical", path)
	}
	n.ratio = split_ratio(obj["ratio"])
	if n.ratio < ws.MIN_RATIO || n.ratio > ws.MAX_RATIO {
		return -1, fmt.aprintf("%s.ratio must be a fractional split between 0 and 1", path)
	}
	err: string
	n.first, err = compose(c, obj["first"], fmt.aprintf("%s.first", path))
	if err != "" {return -1, err}
	n.second, err = compose(c, obj["second"], fmt.aprintf("%s.second", path))
	return i, err
}

@(private)
layout :: proc(value: json.Value, panels: []blocks.Panel, name: string) -> (ws.Workspace, string) {
	c := Composer {
		panels = panels,
	}
	err: string
	c.tree.root, err = compose(&c, value, fmt.aprintf("workspaces.%s", name))
	if err != "" {return {}, err}
	if !ws.valid(&c.tree) {return {}, "invalid workspace"}
	return c.tree, ""
}

// Validate saved JSON trees against the local registry as well. A custom
// slot in another profile must never silently become a different panel.
bound :: proc(w: ^ws.Workspace, panels: []blocks.Panel) -> bool {
	if !ws.valid(w) {return false}
	for &node in w.nodes {
		if node.kind != .Leaf {continue}
		for p in node.tabs[:node.tab_count] {
			if index, custom := ws.custom_index(p); custom && index >= len(panels) {return false}
		}
	}
	return true
}
