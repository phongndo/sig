package main

import "../../src/blocks"
import "../../src/config"
import pref "../../src/preferences"
import ws "../../src/workspace"
import "core:fmt"
import "core:os"
import "core:time"
import s "vendor:sdl3"

// Layout, focus, user presets and drag handles never enter the musical document.
// A panel exists once, even when it is on an inactive tab. The tree and a
// drag backup are both bounded, pointer-free values.
TABS :: 32
DIVIDER :: 2
Studio :: struct {
	loader:                        Profile_Loader,
	profile:                       ^config.Profile,
	panels:                        [ws.CUSTOM_COUNT]^blocks.Panel,
	block_scroll, block_limit:     [ws.CUSTOM_COUNT]int,
	title:                         [pref.MAX_SLUG]byte,
	title_len:                     int,
	ready:                         bool,
	tree, backup:                  ws.Workspace,
	geometry:                      ws.Layout,
	view:                          View,
	focus:                         ws.Panel,
	maximized:                     bool,
	capture:                       ws.Panel,
	resizing:                      ws.Splitter,
	preview:                       ws.Rect,
	target:                        ws.Panel,
	edge:                          ws.Edge,
	reorder:                       int,
	can_drop:                      bool,
	menu, naming, replace_pending: bool,
	names:                         []string,
	scroll:                        int,
	name:                          [pref.MAX_SLUG]byte,
	n:                             int,
	dir, path, theme_path:         string,
	layout_stamp, theme_stamp:     File_Stamp,
	colors:                        Color_Editor,
}

File_Stamp :: struct {
	modified: time.Time,
	inode:    u128,
}

Workspace_Cmd :: enum {
	Preset,
	Toggle,
	Save,
	Restore,
	Maximize,
	Name,
}

PANEL_NAMES :: [ws.Panel]string {
	.Custom1 ..= .Custom8             = "",
	.Arrangement = "Arrangement",
	.Sequencer   = "Sequencer",
	.Roll        = "Piano roll",
	.Mixer       = "Mixer",
	.Sounds      = "Sounds",
	.Spectrum    = "Spectrum",
	.Inspector   = "Source",
	.Keyboard    = "Keys",
}
PANEL_ICONS :: [ws.Panel]Icon {
	.Custom1 ..= .Custom8             = .Workspace,
	.Arrangement = .Arrange,
	.Sequencer   = .Grid,
	.Roll        = .Piano,
	.Mixer       = .Mix,
	.Sounds      = .Folder,
	.Spectrum    = .Sample,
	.Inspector   = .Sample,
	.Keyboard    = .Piano,
}
PANEL_MIN :: [ws.Panel]ws.Size {
	.Custom1 ..= .Custom8             = {148, 86},
	.Arrangement = {410, 136},
	.Sequencer   = {430, 225},
	.Roll        = {485, 265},
	.Mixer       = {495, 294},
	.Sounds      = {190, 140},
	.Spectrum    = {190, 105},
	.Inspector   = {190, 155},
	.Keyboard    = {190, 100},
}

panel_names :: proc(st: ^Studio) -> [ws.Panel]string {
	names := PANEL_NAMES
	for panel, i in st.panels {
		if panel != nil {names[ws.custom_panel(i)] = panel.title}
	}
	return names
}

stamp :: proc(path: string) -> File_Stamp {
	if path != "" {
		if info, err := os.lstat(path, context.temp_allocator);
		   err == nil {return {info.modification_time, info.inode}}
	}
	return {}
}

view_panel :: proc(v: View) -> ws.Panel {
	panels := [View]ws.Panel {
		.Steps = .Sequencer,
		.Roll  = .Roll,
		.Mixer = .Mixer,
	}
	return panels[v]
}
panel_view :: proc(p: ws.Panel) -> (View, bool) {
	#partial switch p {
	case .Sequencer:
		return .Steps, true
	case .Roll:
		return .Roll, true
	case .Mixer:
		return .Mixer, true
	}
	return {}, false
}

choose_view :: proc(e: ^Editor, p: ws.Panel) {
	e.space.focus = p
	if view, ok := panel_view(p); ok {
		e.space.view, e.view = view, view
		if view == .Roll {limit_page(e); if e.visible_keys == 0 {e.roll.center = true}}
	}
}

layout_title :: proc(st: ^Studio) -> string {
	if st.title_len == 0 {return "Custom"}
	return string(st.title[:st.title_len])
}

use_layout :: proc(e: ^Editor, layout_: ws.Workspace) {
	w := layout_
	e.space.title_len = 0
	for preset in ws.Preset {
		candidate := ws.preset(preset)
		for &n in candidate.nodes {
			if n.kind != .Leaf {continue}
			if idx, _, ok := ws.find(&w, n.active); ok {n.active = w.nodes[idx].active}
		}
		if ws.equivalent(
			&w,
			&candidate,
		) {e.space.title_len = copy(e.space.title[:], ws.preset_name(preset)); break}
	}
	st := &e.space
	if st.profile != nil {
		for &preset in st.profile.workspaces {
			if ws.equivalent(
				&w,
				&preset.tree,
			) {st.title_len = copy(st.title[:], preset.name); break}
		}
	}
	st.ready, st.tree = true, w
	st.maximized = false
	e.roll.expanded = false
	e.roll.menu = .Closed
	for p in ([4]ws.Panel{.Sequencer, .Roll, .Mixer, .Arrangement}) {
		if i, _, ok := ws.find(&st.tree, p);
		   ok && st.tree.nodes[i].active == p {choose_view(e, p); return}
	}
	i := w.root
	for w.nodes[i].kind == .Split {i = w.nodes[i].first}
	choose_view(e, w.nodes[i].active)
}

sync_settings :: proc(c: ^Canvas, e: ^Editor) -> bool {
	st := &e.space
	if e.settings.active || st.colors.active || st.menu || e.drag.action.op != .None {return false}
	if e.starter.active ||
	   e.palette.active ||
	   e.rename.active ||
	   e.typing ||
	   e.menu ||
	   e.plugin.active ||
	   e.swap.active ||
	   e.browser.searching ||
	   picker_open(e) {return false}
	if poll_profile(c, e) {return true}
	dirty := shortcuts_reload(e)
	dirty = settings_reload(e) || dirty
	if t := stamp(st.theme_path); st.theme_stamp != t {
		st.theme_stamp = t
		base: ^pref.Theme
		if st.profile != nil {base = &st.profile.theme}
		scheme, err := pref.load_theme_at(e.settings.dir, base)
		if err ==
		   "" {c.theme = scheme; st.colors.current = scheme; st.colors.loaded = true; dirty = true} else {notice(e, err, true)}
	}
	if t := stamp(st.path); st.layout_stamp != t {
		st.layout_stamp = t
		w, err := profile_layout(st, pref.CURRENT)
		if err == "" {use_layout(e, w); dirty = true} else {
			notice(e, err, true)
		}
	}
	return dirty
}

save_layout :: proc(e: ^Editor) {
	st := &e.space
	if st.dir == "" {return}
	if err := pref.save(st.dir, pref.CURRENT, &st.tree); err != "" {notice(e, err, true); return}
	st.layout_stamp = stamp(st.path)
}

close_workspace :: proc(e: ^Editor) {
	st := &e.space
	for name in st.names {delete(name)}
	delete(st.names)
	delete(st.dir)
	delete(st.path)
	delete(st.theme_path)
	close_profile(&st.loader)
}

reveal_panel :: proc(e: ^Editor, p: ws.Panel) {
	st := &e.space
	if !st.ready {return}
	if st.focus != p {st.maximized, e.roll.expanded = false, false}
	if i, _, ok := ws.find(&st.tree, p); ok && st.tree.nodes[i].active == p {
		choose_view(e, p)
		return
	}
	if ws.show(&st.tree, p) && ws.activate(&st.tree, p) {choose_view(e, p); save_layout(e)}
}

arrange_panels :: proc(c: ^Canvas, e: ^Editor) {
	st := &e.space
	if !st.ready {
		v, expanded := e.view, e.roll.expanded
		use_layout(e, ws.preset(.Studio))
		reveal_panel(e, view_panel(v))
		e.roll.expanded = expanded
	}
	if e.view != st.view {reveal_panel(e, view_panel(e.view))}
	bounds := ws.Rect{0, HEADER, c.w, max(1, c.h - HEADER - FOOT)}
	if st.maximized || e.roll.expanded {
		only := ws.single(.Roll if e.roll.expanded else st.focus)
		st.geometry = ws.arrange(&only, bounds)
	} else {st.geometry = ws.arrange(&st.tree, bounds, PANEL_MIN, DIVIDER)}
}

// Reserve the same space for a group's tools regardless of which tab is live.
// This also keeps a stationary pointer over the same target after switching.
panel_tab :: proc(g: ^ws.Group_Rect, i: int) -> Box {
	reserved := 56
	for p in g.tabs[:g.tab_count] {
		#partial switch p {
		case .Sounds:
			reserved = max(reserved, 108)
		case .Keyboard:
			reserved = max(reserved, 82)
		case .Spectrum:
			if g.tab_count == 1 {reserved = 138}
		case .Arrangement:
			reserved = max(reserved, 244)
		}
	}
	n := max(1, g.tab_count)
	usable := min(max(n * 22, g.rect.w - reserved), max(n, g.rect.w - 56))
	width := min(119, usable / n)
	return {g.rect.x + i * width, g.rect.y, width, TABS}
}

box_from_rect :: proc(r: ws.Rect) -> Box {return {r.x, r.y, r.w, r.h}}

// Sub-viewports use local coordinates. The arrangement and note editors
// share a 184-point track gutter, regardless of where either pane is docked.
Viewport :: struct {
	w, h, mx, my: int,
}
enter_panel :: proc(c: ^Canvas, p: ws.Panel, r: ws.Rect, drawing: bool) -> Viewport {
	v := Viewport{c.w, c.h, c.mx, c.my}
	c.ox, c.oy = 0, 0
	if p == .Arrangement {c.ox, c.oy = SIDE, HEADER}
	if _, editor := panel_view(p); editor {c.ox = SIDE}
	c.w, c.h = r.w + c.ox, r.h + c.oy
	c.mx, c.my = c.mx - r.x + c.ox, c.my - r.y + c.oy
	c.local = true
	if drawing {
		if !inside(box_from_rect(r), v.mx, v.my) {c.mx, c.my = -1000, -1000}
		x, w := px_span(r.x, r.w, c.scale)
		y, h := px_span(r.y, r.h, c.scale)
		clip := s.Rect{i32(x), i32(y), i32(w), i32(h)}
		s.SetRenderViewport(c.renderer, &clip)
	}
	return v
}
leave_panel :: proc(c: ^Canvas, v: Viewport, drawing: bool) {
	c.w, c.h, c.mx, c.my = v.w, v.h, v.mx, v.my
	c.ox, c.oy, c.tab_end = 0, 0, 0
	c.local = false
	if drawing {s.SetRenderViewport(c.renderer, nil)}
}

panel_bounds :: proc(p: ws.Panel, r: ws.Rect) -> ws.Rect {
	#partial switch p {
	case .Keyboard, .Inspector, .Sounds, .Spectrum, .Custom1 ..= .Custom8:
		return {r.x, r.y + TABS, r.w, max(1, r.h - TABS)}
	}
	return r
}

draw_panels :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	arrange_panels(c, e)
	st := &e.space
	l := &st.geometry
	// Splitters and leaves partition the workspace. Fill each region once
	// in window coordinates so fractional scales share the same boundaries.
	if l.group_count == 0 {
		fill(c, {0, HEADER, c.w, c.h - HEADER - FOOT}, c.theme.bg)
		return
	}
	for &sp in l.splitters[:l.splitter_count] {fill(c, box_from_rect(sp.rect), c.theme.line)}
	for &g in l.groups[:l.group_count] {
		p := g.active
		if g.rect.w < 8 || g.rect.h <= TABS {
			fill(c, box_from_rect(g.rect), c.theme.line)
			continue
		}
		hot := inside(box_from_rect(g.rect), c.mx, c.my)
		tmp: Action
		r := panel_bounds(p, g.rect)
		fill(c, box_from_rect(r), c.theme.panel)
		v := enter_panel(c, p, r, true)
		last := panel_tab(&g, g.tab_count - 1)
		c.tab_end = last.x + last.w - g.rect.x
		old := e.view
		switch p {
		case .Custom1 ..= .Custom8:
			i, _ := ws.custom_index(p)
			st.block_limit[i] = draw_blocks(c, e, &tmp, st.panels[i], &st.block_scroll[i])
		case .Arrangement:
			arrangement(c, e, layout(c, e), &tmp)
		case .Sequencer, .Roll, .Mixer:
			e.view, _ = panel_view(p)
			panel := layout(c, e)
			detail(c, e, panel, &tmp)
			if p == .Roll && e.roll.menu != .Closed {roll_popup(c, e, panel, &tmp)}
		case .Sounds:
			draw_sounds(c, e, &tmp)
		case .Inspector:
			sample_inspector(c, e, &tmp)
		case .Keyboard:
			typing_controls(c, e, &tmp, max(0, (c.h - 76) / 2))
		case .Spectrum:
			spectrum_draw(c, e.rt.scope, {0, 0, c.w, c.h}, RATE, g.tab_count > 1)
		}
		e.view = old
		leave_panel(c, v, true)
		if hot {a^ = tmp}
		draw_tabs(c, e, &g, a)
	}
	if i, ax, ok := ws.hit_split(l, c.mx, c.my, 2); ok && !e.swap.active {
		a^ = {
			op  = .Split,
			row = i,
			col = int(ax),
		}
	}
	for &sp in l.splitters[:l.splitter_count] {
		if (e.drag.action.op == .Split && st.resizing.node == sp.node) ||
		   (a.op == .Split && a.row == sp.node) {
			fill(c, box_from_rect(sp.rect), c.theme.accent)
		}
	}
	if e.drag.action.op == .DockTab && st.can_drop {
		b := box_from_rect(st.preview)
		shade(c, b, c.theme.accent, 35)
		outline(c, inset(b, 1), c.theme.accent)
	}
}

draw_tabs :: proc(c: ^Canvas, e: ^Editor, g: ^ws.Group_Rect, a: ^Action) {
	names, icons := panel_names(&e.space), PANEL_ICONS
	r, p := g.rect, g.active
	sidebar :=
		int(p) >= ws.BUILTIN_COUNT ||
		p == .Keyboard ||
		p == .Spectrum ||
		p == .Sounds ||
		p == .Inspector
	if sidebar {fill(c, {r.x, r.y, r.w, TABS}, c.theme.bg)}
	for panel, i in g.tabs[:g.tab_count] {
		if panel == .Sequencer && wave_active(e) {names[panel], icons[panel] = "Waveform", .Sample}
		b := panel_tab(g, i)
		on, hot := panel == p, over(c, b)
		fill(c, b, c.theme.focus if hot else c.theme.bg)
		ink := c.theme.fg if on || hot else c.theme.dim
		x := b.x + 10
		// A compact tab uses a centered icon or a whole label. Preserve
		// the same geometry for every sibling when focus changes.
		if (b.w < 70 || b.w >= 96 && (g.tab_count > 1 || panel == .Arrangement)) && b.w >= 22 {
			icon(
				c,
				b if b.w < 70 else Box{b.x + 3, b.y, 26, b.h},
				icons[panel],
				c.theme.accent if on && g.tab_count > 1 else ink,
			)
			x += 22
		}
		if b.w >= 70 {fitted_label(c, {x, b.y, b.x + b.w - x - 3, b.h}, names[panel], ink, .Bold)}
		if on && g.tab_count > 1 {fill(c, {b.x + 4, b.y + b.h - 2, b.w - 8, 2}, c.theme.accent)}
		if hot {a^ = {
				op    = .DockTab,
				delta = int(panel),
				row   = g.node,
				col   = i,
			}}
	}
	end := r.x + r.w
	if p == .Spectrum && g.tab_count == 1 {
		if tap := e.rt.scope;
		   tap !=
		   nil {spectrum_readout(c, {r.x, r.y, r.w, TABS}, tap.reading_hz, tap.reading_db, false)}
		return
	}
	if p == .Keyboard && tool(c, {end - 80, r.y + 2, 26, 28}, .Piano, e.midi.input.active) {a^ = {
			op = .MidiDevice,
		}}
	if p == .Sounds &&
	   !e.swap.active &&
	   r.w >= 108 + 22 * g.tab_count &&
	   len(e.current.project.samples) > 0 &&
	   tool(c, {end - 106, r.y + 2, 26, 28}, .Plus, e.browser.adding) {a^ = {
			op = .SourceMenu,
		}}
	if p == .Sounds && tool(c, {end - 80, r.y + 2, 26, 28}, .Folder, e.browser.library) {a^ = {
			op = .OpenLibrary,
		}}
	if !e.swap.active && (over(c, {r.x, r.y, r.w, TABS}) || e.space.maximized || e.roll.expanded) {
		zoom := e.space.maximized || e.roll.expanded
		if tool(c, {end - 54, r.y + 2, 25, 28}, .Collapse if zoom else .Expand, zoom) {
			a^ = {
				op    = .WorkspaceAction,
				row   = int(Workspace_Cmd.Maximize),
				delta = int(p),
			}
		}
		if tool(
			c,
			{end - 29, r.y + 2, 25, 28},
			.Close,
			false,
			!zoom && e.space.tree.nodes[e.space.tree.root].kind == .Split ||
			g.tab_count > 1 && !zoom,
		) {
			a^ = {
				op    = .ClosePanel,
				delta = int(p),
			}
		}
	}
}

shade :: proc(c: ^Canvas, b: Box, rgb: u32, alpha: u8) {
	s.SetRenderDrawBlendMode(c.renderer, s.BLENDMODE_BLEND)
	x, w := px_span(b.x, b.w, c.scale)
	y, h := px_span(b.y, b.h, c.scale)
	r := s.FRect{x, y, w, h}
	s.SetRenderDrawColor(c.renderer, u8(rgb >> 16), u8(rgb >> 8), u8(rgb), alpha)
	s.RenderFillRect(c.renderer, &r)
	s.SetRenderDrawBlendMode(c.renderer, s.BLENDMODE_NONE)
}

dismiss_layouts :: proc(e: ^Editor) {
	st := &e.space
	if st.naming && e.window != nil {_ = s.StopTextInput(e.window)}
	st.menu, st.naming, st.replace_pending, st.n = false, false, false, 0
}

list_layouts :: proc(e: ^Editor) {
	st := &e.space
	for title in st.names {delete(title)}
	delete(st.names)
	st.names = nil
	st.scroll = 0
	if st.dir != "" || st.profile != nil {
		names: []string
		err: string
		if st.profile !=
		   nil {names, err = config.names(st.profile)} else {names, err = pref.list(st.dir)}
		if err != "" {notice(e, err, true); return}
		st.names = names
	}
}

workspace_name :: proc(st: ^Studio, text: string) {
	st.replace_pending = false
	for ch in transmute([]byte)text {
		if st.n >= len(st.name) {break}
		letter := ch
		if letter >= 'A' && letter <= 'Z' {letter += 32}
		if letter == ' ' {letter = '-'}
		if !(letter >= 'a' && letter <= 'z' ||
			   letter >= '0' && letter <= '9' ||
			   letter == '-' ||
			   letter == '_') {continue}
		st.name[st.n] = letter
		st.n += 1
	}
}

save_named_layout :: proc(e: ^Editor) {
	st := &e.space
	name := string(st.name[:st.n])
	cfg: ^config.Config
	if st.profile != nil {cfg = st.profile.spec}
	if _, built := config.preset(cfg, name); built || name == pref.CURRENT {
		notice(e, "Choose a name other than a preset or current", true)
		return
	}
	if !st.replace_pending {
		for saved in st.names {
			if saved == name {
				st.replace_pending = true
				notice(e, fmt.tprintf("Press Enter again to replace workspace %s", name))
				return
			}
		}
	}
	if err := pref.save(st.dir, name, &st.tree); err != "" {notice(e, err, true); return}
	st.title_len = copy(st.title[:], name)
	notice(e, fmt.tprintf("Saved workspace    %s", name))
	dismiss_layouts(e)
}

workspace_action :: proc(e: ^Editor, a: Action) {
	st := &e.space
	#partial switch a.op {
	case .Workspace:
		if st.menu {dismiss_layouts(e); return}
		close_commands(e)
		end_typing(e)
		browser_blur(e)
		list_layouts(e)
		st.menu = true
	case .ClosePanel:
		p := ws.Panel(a.delta)
		if ws.hide(&st.tree, p) {
			if p == .Sounds {browser_blur(e)}
			if p == st.focus {use_layout(e, st.tree)}
			save_layout(e)
		}
	case .DockTab:
		reveal_panel(e, ws.Panel(a.delta))
	case .WorkspaceAction:
		switch Workspace_Cmd(a.row) {
		case .Preset:
			use_layout(e, ws.preset(ws.Preset(a.delta)))
			save_layout(e)
		case .Toggle:
			p := ws.Panel(a.delta)
			if _, _, ok := ws.find(&st.tree, p); ok {
				workspace_action(e, {op = .ClosePanel, delta = a.delta})
			} else {reveal_panel(e, p)}
			return
		case .Restore:
			if a.delta < 0 || a.delta >= len(st.names) {return}
			layout, issue := profile_layout(st, st.names[a.delta])
			if issue != "" {notice(e, issue, true); return}
			use_layout(e, layout)
			st.title_len = copy(st.title[:], st.names[a.delta])
			save_layout(e)
		case .Maximize:
			unzoom := st.maximized || e.roll.expanded
			p := ws.Panel(a.delta)
			if !unzoom {reveal_panel(e, p)}
			st.maximized = !unzoom && p != .Roll
			e.roll.expanded = !unzoom && p == .Roll
			e.roll.center = true
		case .Name:
			st.naming, st.replace_pending, st.n = true, false, 0
			if e.window != nil {_ = s.StartTextInput(e.window)}
			return
		case .Save:
			save_named_layout(e); return
		}
		dismiss_layouts(e)
	case .Colors, .ColorsAction:
		dismiss_layouts(e)
		color_action(e, a)
	case:
	}
}

workspace_key :: proc(e: ^Editor, event: s.KeyboardEvent) -> bool {
	st := &e.space
	if st.colors.active {color_key(e, event); return true}
	if !st.menu {
		if st.maximized &&
		   event.key == s.K_ESCAPE &&
		   !e.palette.active &&
		   !e.rename.active &&
		   e.drag.action.op == .None {
			st.maximized = false; return true
		}
		return false
	}
	if st.naming {
		switch event.key {
		case s.K_ESCAPE:
			st.naming = false; st.n = 0; if e.window != nil {_ = s.StopTextInput(e.window)}
		case s.K_BACKSPACE:
			st.replace_pending = false; st.n = max(0, st.n - 1)
		case s.K_RETURN:
			save_named_layout(e)
		}
		return true
	}
	switch event.key {
	case s.K_ESCAPE:
		dismiss_layouts(e)
	case s.K_1, s.K_2, s.K_3, s.K_4:
		workspace_action(
			e,
			{
				op = .WorkspaceAction,
				row = int(Workspace_Cmd.Preset),
				delta = int(event.key) - int(s.K_1),
			},
		)
	case s.K_N:
		workspace_action(e, {op = .WorkspaceAction, row = int(Workspace_Cmd.Name)})
	case s.K_COMMA:
		settings_open(e)
	}
	return true
}

menu_item :: proc(
	c: ^Canvas,
	a: ^Action,
	b: Box,
	title, shortcut: string,
	action: Action,
	checked := false,
) {
	hot := over(c, b)
	if hot {fill(c, b, c.theme.focus); a^ = action}
	if checked {icon(c, {b.x + 2, b.y, 24, b.h}, .Check, c.theme.accent)}
	label(
		c,
		{b.x + 27, b.y, b.w - 88, b.h},
		title,
		c.theme.fg if checked || hot else c.theme.dim,
		.Body,
	)
	label(c, {b.x + b.w - 60, b.y, 54, b.h}, shortcut, c.theme.soft, .Small, true)
}

workspace_page_size :: proc(st: ^Studio) -> int {
	n := ws.BUILTIN_COUNT
	for item in st.panels {if item != nil {n += 1}}
	return max(5, (max(298, 40 + n * 26) - 20 - 149) / 26)
}

workspace_menu :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	st := &e.space
	if st.colors.active {color_menu(c, e, a); return}
	if !st.menu {return}
	a^ = {
		op = .Workspace,
	}
	x := 82 if c.unified else SIDE - 34
	y := HEADER
	// Reserve one full row for each available panel, even with all eight Lua panels.
	panel_count := ws.BUILTIN_COUNT
	for item in st.panels {if item != nil {panel_count += 1}}
	footer := max(298, 40 + panel_count * 26)
	panel := Box{x, y, 448, footer + 40}
	shade(c, {0, HEADER, c.w, c.h - HEADER - FOOT}, c.theme.line, 92)
	fill(c, panel, c.theme.strip)
	outline(c, panel, c.theme.keyline)
	if over(c, panel) {a^ = {}}
	fill(c, {x + 232, y, 1, panel.h}, c.theme.rule)
	label(c, {x + 12, y + 3, 190, 27}, "Workspaces", c.theme.fg, .Bold)
	label(c, {x + 246, y + 3, 196, 27}, "Panels", c.theme.fg, .Bold)
	for p in ws.Preset {
		w := ws.preset(p)
		menu_item(
			c,
			a,
			{x + 1, y + 32 + int(p) * 26, 230, 26},
			ws.preset_name(p),
			fmt.tprint(int(p) + 1),
			{op = .WorkspaceAction, row = int(Workspace_Cmd.Preset), delta = int(p)},
			ws.equivalent(&st.tree, &w),
		)
	}
	fill(c, {x + 10, y + 141, 210, 1}, c.theme.rule)
	names := panel_names(st)
	for p in ws.Panel {
		if names[p] == "" {continue}
		_, _, shown := ws.find(&st.tree, p)
		menu_item(
			c,
			a,
			{x + 233, y + 32 + int(p) * 26, 214, 26},
			names[p],
			"",
			{op = .WorkspaceAction, row = int(Workspace_Cmd.Toggle), delta = int(p)},
			shown,
		)
	}
	menu_item(
		c,
		a,
		{x + 233, y + footer, 214, 29},
		"Settings…",
		"⌘ ," when ODIN_OS == .Darwin else "Ctrl ,",
		{op = .Settings},
	)
	count := 0
	for name, i in st.names {
		if name == pref.CURRENT {continue}
		row := count - st.scroll
		count += 1
		if row < 0 || row >= workspace_page_size(st) {continue}
		menu_item(
			c,
			a,
			{x + 1, y + 149 + row * 26, 230, 26},
			name,
			"",
			{op = .WorkspaceAction, row = int(Workspace_Cmd.Restore), delta = i},
		)
	}
	if count == 0 {label(c, {x + 14, y + 149, 206, 27}, "No saved layouts", c.theme.soft, .Small)}
	page := workspace_page_size(st)
	if count >
	   page {label(c, {x + 14, y + footer - 20, 206, 18}, fmt.tprintf("%d–%d of %d", st.scroll + 1, st.scroll + page, count), c.theme.soft, .Small)}
	if st.naming {
		fill(c, {x + 9, y + footer, 176, 29}, c.theme.bg)
		label(
			c,
			{x + 14, y + footer, 162, 29},
			string(st.name[:st.n]) if st.n > 0 else "layout-name",
			c.theme.fg if st.n > 0 else c.theme.soft,
		)
		if tool(c, {x + 191, y + footer, 28, 29}, .Check, true) {a^ = {
				op  = .WorkspaceAction,
				row = int(Workspace_Cmd.Save),
			}}
	} else {menu_item(
			c,
			a,
			{x + 1, y + footer, 230, 29},
			"Save layout as…",
			"N",
			{op = .WorkspaceAction, row = int(Workspace_Cmd.Name)},
		)}
}

begin_dock :: proc(c: ^Canvas, e: ^Editor, a: Action, right: bool) {
	st := &e.space
	if right {
		if a.op == .DockTab {workspace_action(e, {op = .ClosePanel, delta = a.delta})}
		return
	}
	st.backup = st.tree
	st.can_drop = false
	d := Drag {
		action = a,
		x      = c.mx,
		y      = c.my,
	}
	if a.op == .Split {
		for split in st.geometry.splitters[:st.geometry.splitter_count] {
			if split.node == a.row {st.resizing = split; break}
		}
	}
	e.drag = d
}

move_dock :: proc(c: ^Canvas, e: ^Editor) {
	st, d := &e.space, &e.drag
	if d.action.op == .Split {
		sp := st.resizing
		ratio := ws.ratio_for_position(sp, c.mx, c.my)
		ws.resize_split(&st.tree, sp.node, clamp(ratio, 200, 9800))
		return
	}
	st.can_drop = false
	st.reorder = -1
	l := &st.geometry
	idx, hit := ws.group_at(l, c.mx, c.my)
	if !hit || st.maximized || e.roll.expanded {return}
	g := &l.groups[idx]
	source := ws.Panel(d.action.delta)
	target, edge, _, ok := ws.drop_target(l, c.mx, c.my)
	if !ok {return}
	if c.my < g.rect.y + TABS {
		edge = .Center
		if g.node == d.action.row {
			for i in 0 ..< g.tab_count {
				b := panel_tab(g, i)
				if over(c, b) && i != d.action.col {
					st.reorder = i
					st.preview = {b.x, b.y, b.w, b.h}
					st.can_drop = true
					return
				}
			}
			return
		}
	}
	if target == source && g.tab_count > 1 {
		for tab in g.tabs[:g.tab_count] {if tab != source {target = tab; break}}
	}
	if source == target {return}
	st.target, st.edge = target, edge
	st.preview, st.can_drop = ws.preview(
		&st.tree,
		source,
		target,
		edge,
		l.bounds,
		PANEL_MIN,
		DIVIDER,
	)
}

end_dock :: proc(e: ^Editor, d: Drag, cancel: bool) {
	st := &e.space
	if cancel {st.tree = st.backup} else if d.action.op == .Split {
		if st.tree != st.backup {save_layout(e)}
	} else if !d.moved {
		reveal_panel(e, ws.Panel(d.action.delta))
	} else if st.can_drop {
		p := ws.Panel(d.action.delta)
		ok := false
		if st.reorder >=
		   0 {ok = ws.reorder_tab(&st.tree, p, st.reorder)} else {ok = ws.dock(&st.tree, p, st.target, st.edge)}
		if ok {ws.activate(&st.tree, p); choose_view(e, p); save_layout(e)}
	}
	st.can_drop = false
}

// Keep a captured coordinate space through mouse-up, even beyond its pane.
// Coordinates are restored immediately so keyboard/menu and render logic stay global.
panel_press :: proc(
	c: ^Canvas,
	e: ^Editor,
	a: Action,
	right, double: bool,
	mod: s.Keymod,
	stamp: u64 = 0,
) {
	st := &e.space
	if e.starter.active {
		if !right && starter_scroll_press(c, e) {return}
		if !right && a.op == .StarterAction {
			op := Starter_Op(a.row)
			starter_action(e, op, a.delta)
			if double && op == .Select {starter_action(e, .Submit)}
		}
		return
	}
	if e.settings.active {settings_press(c, e, a, right); return}
	if e.plugin.active {plugin_press(c, e, a, right, double); return}
	if e.roll.form.active {point_editor_press(e, a, right); return}
	if e.channel.track.n > 0 {channel_press(e, a, right); return}
	if e.roll.menu != .Closed && (right || a.op != .RollMenu && a.op != .RollOption) {
		e.roll.menu = .Closed
		return
	}
	if e.signature.open {signature_press(e, a, right); return}
	if e.tempo.open {tempo_press(e, a, right, stamp); return}
	if e.midi.menu {if !right && a.op == .MidiDevice {midi_action(e, a)}; return}
	if st.colors.active && !right {
		if a.op == .ColorsAction && a.row == int(Color_Cmd.Channel) {
			e.drag = {
				action  = a,
				x       = c.mx,
				y       = c.my,
				initial = int(pref.color_at(&st.colors.current, st.colors.index)^),
			}
			drag_color(c, e, a)
		} else if a.op != .None {workspace_action(e, a)}
		return
	}
	if st.menu || e.menu || e.palette.active || st.colors.active {
		press(c, e, a, right, mod)
		return
	}
	if !right && browser_scroll_press(c, e) {return}
	if a.op != .BrowserAction && a.op != .OpenLibrary && a.op != .SourceMenu {browser_blur(e)}
	if e.swap.active && !swap_action(a.op) {return}
	if a.op == .DockTab || a.op == .Split {
		if double &&
		   a.op ==
			   .DockTab {workspace_action(e, {op = .WorkspaceAction, row = int(Workspace_Cmd.Maximize), delta = a.delta}); return}
		begin_dock(c, e, a, right)
		return
	}
	if idx, ok := ws.group_at(&st.geometry, c.mx, c.my); ok {
		g := &st.geometry.groups[idx]
		st.capture = g.active
		if a.op != .Automation {e.automation.focus = false}
		// A clip gesture takes keyboard focus together with its selection on
		// release. Escape must preserve the prior target of Delete.
		defer_focus :=
			g.active == .Arrangement &&
			!right &&
			(a.op == .Move || a.op == .Seek && (double || mod & s.KMOD_SHIFT != {}))
		if st.focus != g.active && !defer_focus {choose_view(e, g.active)}
		if g.active == .Mixer && !right && rows_press(c, mixer_list(&e.mix)) {return}
		if g.active == .Sequencer && !right && rows_press(c, sequencer_dock_rows(e), PAD) {return}
		v := enter_panel(c, g.active, panel_bounds(g.active, g.rect), false)
		defer leave_panel(c, v, false)
		press(c, e, a, right, mod, double)
		return
	}
	press(c, e, a, right, mod)
}
panel_motion :: proc(c: ^Canvas, e: ^Editor) {
	if e.starter.active {starter_scroll_motion(c, e); return}
	if e.palette.active {palette_motion(c, &e.palette); return}
	if e.settings.active {settings_motion(c, e); return}
	if e.plugin.active {plugin_motion(c, e); return}
	if browser_scroll_motion(c, e) {return}
	if e.nav.step_motion.dragging {
		if !rows_motion(c, sequencer_dock_rows(e)) {e.nav.step_motion.dragging = false}
		return
	}
	if e.mix.list.dragging {
		if !e.space.geometry.visible[.Mixer] ||
		   !rows_motion(c, mixer_list(&e.mix)) {e.mix.list.dragging = false}
		return
	}
	st, d := &e.space, &e.drag
	#partial switch d.action.op {
	case .None:
		return
	case .ColorsAction:
		drag_color(c, e, d.action); return
	case .DockTab, .Split:
		if !d.moved && abs(c.mx - d.x) + abs(c.my - d.y) < 3 {return}
		d.moved = true
		move_dock(c, e)
		return
	case .Tempo:
		if !d.action.grip {motion(c, e); return}
	case .Click:
		motion(c, e); return
	}
	p := st.capture
	if st.geometry.visible[p] {
		v := enter_panel(c, p, panel_bounds(p, st.geometry.panel_rects[p]), false)
		defer leave_panel(c, v, false)
		if block_motion(c, e, d) {return}
		motion(c, e)
	}
}

panel_scroll :: proc(c: ^Canvas, e: ^Editor, direction: int, dy: f64 = 0, dx: f64 = 0) {
	dir := direction
	if e.starter.active {starter_scroll(c, e, dir, dy); return}
	if e.settings.active {
		if dy == 0 {settings_scroll(e, dir)} else {settings_wheel(c, e, dy, s.GetTicks())}
		return
	}
	if e.plugin.active {plugin_scroll(c, e, dir, dy); return}
	st := &e.space
	if st.colors.active || picker_open(e) {return}
	precise := c.wheel.phase != .Wheel || c.wheel.last != 0
	if st.menu {
		n := 0
		for name in st.names {if name != pref.CURRENT {n += 1}}
		limit := max(0, n - workspace_page_size(st))
		if precise {dir = surface_steps(&c.wheel, &st.scroll, dy, 26, limit)}
		st.scroll = clamp(st.scroll - dir, 0, limit)
		return
	}
	if e.palette.active || e.menu || c.my < HEADER {
		// A precise packet can be a fraction of a point. Never translate a
		// brush or momentum across the toolbar into a saved tempo edit.
		if !precise && dy == f64(int(dy)) {wheel(c, e, dir)}
		return
	}
	if idx, ok := ws.group_at(&st.geometry, c.mx, c.my); ok {
		group := &st.geometry.groups[idx]
		if precise && c.my < group.rect.y + TABS {return}
		#partial switch group.active {
		case .Custom1 ..= .Custom8:
			i, _ := ws.custom_index(group.active)
			delta := 24 * dir
			if precise {delta = surface_steps(&c.wheel, &st.block_scroll[i], dy, 1, st.block_limit[i], detent = 24)}
			st.block_scroll[i] = clamp(st.block_scroll[i] - delta, 0, st.block_limit[i])
		case .Arrangement:
			if !precise {dispatch(e, {op = .TrackPage, delta = -dir})}
		case .Mixer:
			mixer_scroll(c, e, dx, dy, s.GetTicks())
		case .Sounds:
			if dy == 0 {browser_wheel(e, dir)} else {browser_scroll(c, e, dy, s.GetTicks())}
		case .Roll:
			if !precise {dispatch(e, {op = .Octave, delta = dir})}
		case .Sequencer:
			sequencer_scroll(c, e, dy if dy != 0 else f64(dir), s.GetTicks())
		}
	}
}

set_pointer :: proc(c: ^Canvas, e: ^Editor, a: Action) {
	act := e.drag.action if e.drag.action.op != .None else a
	cursor := s.SystemCursor.DEFAULT
	#partial switch act.op {
	case .Signature:
		if act.grip {cursor = .EW_RESIZE} else if !e.signature.open || Signature_Op(act.row) != .Idle && Signature_Op(act.row) != .Close {cursor = .POINTER}
	case .TempoMap:
		if act.grip {cursor = .EW_RESIZE} else if !e.tempo.open || Tempo_Op(act.row) != .Idle && Tempo_Op(act.row) != .Outside {cursor = .POINTER}
	case .WaveEditor:
		cursor = .EW_RESIZE if Wave_Op(act.delta) == .Edge else .POINTER
	case .Automation:
		cursor = .POINTER
		if Automation_Op(act.delta) == .Point {cursor = .MOVE if act.col >= 0 else .CROSSHAIR}
	case .Ruler, .Seek, .Pan, .ResizeNote:
		cursor = .EW_RESIZE
	case .Split:
		cursor = .EW_RESIZE if ws.Axis(act.col) == .Horizontal else .NS_RESIZE
	case .Fader, .NoteLevel, .ControlPoint, .Tempo, .Click, .Velocity, .MixDrag:
		cursor = .NS_RESIZE
	case .Move:
		cursor = .EW_RESIZE if act.grip || act.seek == .Line else .MOVE
		if e.drag.clip.mode == .Draw || e.drag.clip.mode == .Bar {cursor = .CROSSHAIR}
	case .DockTab:
		cursor = .MOVE if e.drag.moved else .POINTER
	case .WaveLoop, .Toggle, .Pitch:
		cursor = .CROSSHAIR
	}
	if cursor == c.cursor {return}
	if cursor == .DEFAULT {_ = s.SetCursor(s.GetDefaultCursor())} else {
		if c.cursors[cursor] == nil {c.cursors[cursor] = s.CreateSystemCursor(cursor)}
		if c.cursors[cursor] != nil {_ = s.SetCursor(c.cursors[cursor])}
	}
	c.cursor = cursor
}
