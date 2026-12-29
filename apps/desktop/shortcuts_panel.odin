package main

import pref "../../src/preferences"
import "core:fmt"
import s "vendor:sdl3"

@(private)
Key_Edit :: enum {
	Select,
	Bind,
	Clear,
	Reset,
	Cancel,
	Clear_Search,
}

shortcut_panel_reset :: proc(e: ^Editor) {palette_open(&e.shortcuts.panel)}

// A pending key belongs only to this focused panel. Keep the user's query
// and selection when the window or sidebar takes focus.
shortcut_panel_blur :: proc(e: ^Editor) {
	p := &e.shortcuts.panel
	if !p.binding {return}
	p.binding = false
	p.target = -1
	p.feedback_n = 0
	p.problem = false
}

shortcut_panel_text :: proc(e: ^Editor, text: string) {
	p := &e.shortcuts.panel
	if !p.binding {p.feedback_n = 0; palette_input(p, text)}
}

@(private)
shortcut_matches :: proc(e: ^Editor) -> ([PALETTE_MAX_ITEMS]Palette_Match, int) {
	st := &e.shortcuts
	if !st.ready {shortcuts_apply(st, pref.key_defaults())}
	items: [len(pref.Key_Command)]Palette_Item
	for cmd in pref.Key_Command {
		info := pref.key_info(cmd)
		items[int(cmd)] = {
			title    = info.title,
			group    = info.group,
			keywords = info.id,
			shortcut = string(st.labels[cmd][:st.sizes[cmd]]),
			enabled  = true,
		}
	}
	return palette_search(&st.panel, items[:])
}

// A cell identifies a command, whereas selected is a rank in the current
// search. A search for the old chord can lose its match after saving.
@(private)
shortcut_panel_select :: proc(e: ^Editor, index: int) {
	if index < 0 || index >= len(pref.Key_Command) {return}
	p := &e.shortcuts.panel
	if p.query_len != 0 {
		matches, n := shortcut_matches(e)
		for match, rank in matches[:n] {
			if match.index == index {p.selected = rank; return}
		}
		p.query_len, p.scroll, p.count_pending = 0, 0, true
	}
	p.selected = index
}

shortcut_panel_move :: proc(e: ^Editor, direction: int) {
	p := &e.shortcuts.panel
	if p.binding {return}
	_, n := shortcut_matches(e)
	p.feedback_n = 0
	next := p.selected - direction
	if p.browsing && p.visible > 0 {
		r := List_Rows {
			view = {h = p.visible * 26},
			step = 26,
			v = &p.viewport,
		}
		next = rows_key_target(r, p.selected, -direction)
	}
	p.browsing = false
	p.selected = clamp(next, 0, max(0, n - 1))
}

shortcut_panel_action :: proc(e: ^Editor, a: Action) {
	p := &e.shortcuts.panel
	op := Key_Edit(a.delta)
	if op == .Cancel {shortcut_panel_blur(e); return}
	if p.binding {return}
	p.feedback_n = 0
	p.browsing = op == .Select
	switch op {
	case .Select:
		p.selected = a.row
	case .Bind:
		shortcut_panel_select(e, a.row)
		start_binding(p, a.row)
	case .Clear, .Reset:
		if a.row < 0 || a.row >= len(pref.Key_Command) {return}
		cmd := pref.Key_Command(a.row)
		if pref.key_fixed(cmd) {return}
		p.target = a.row
		save_binding(e, p, pref.key_info(cmd).default if op == .Reset else {})
	case .Clear_Search:
		shortcut_panel_reset(e)
	case .Cancel:
	}
}

shortcut_panel_key :: proc(e: ^Editor, event: s.KeyboardEvent) -> bool {
	p := &e.shortcuts.panel
	if p.binding {record_shortcut(e, p, event); return true}
	p.feedback_n = 0
	switch event.key {
	case s.K_ESCAPE:
		if p.query_len == 0 {return false}
		shortcut_panel_reset(e)
	case s.K_UP, s.K_DOWN, s.K_PAGEUP, s.K_PAGEDOWN:
		d := 1 if event.key == s.K_UP || event.key == s.K_PAGEUP else -1
		if event.key == s.K_PAGEUP || event.key == s.K_PAGEDOWN {d *= max(1, p.visible - 1)}
		shortcut_panel_move(e, d)
	case s.K_HOME, s.K_END:
		shortcut_panel_move(e, PALETTE_MAX_ITEMS if event.key == s.K_HOME else -PALETTE_MAX_ITEMS)
	case s.K_BACKSPACE:
		palette_backspace(p)
	case s.K_RETURN, s.K_KP_ENTER:
		matches, n := shortcut_matches(e)
		if !event.repeat && n > 0 {
			p.browsing = false
			start_binding(p, matches[clamp(p.selected, 0, n - 1)].index)
		}
	}
	return true
}

draw_shortcuts :: proc(c: ^Canvas, e: ^Editor, b: Box, a: ^Action) {
	st := &e.shortcuts
	p := &st.panel
	if !p.active {shortcut_panel_reset(e)}
	matches, n := shortcut_matches(e)
	p.count, p.count_pending = n, false
	r := settings_list(e, b, .Shortcuts)
	p.visible = r.view.h / r.step
	p.selected = clamp(p.selected, 0, max(0, n - 1))
	if !p.browsing {rows_reveal(r, p.selected)}
	x, w := b.x, b.w
	right := x + w
	top := b.y
	foot := top + b.h - 56
	search := Box{x, top, w, 30}
	fill(c, search, c.theme.panel)
	outline(c, search, c.theme.rule)
	icon(c, {x + 4, top, 24, 30}, .Search, c.theme.soft)
	query := palette_query(p)
	if query ==
	   "" {label(c, {x + 31, top, w - 140, 30}, "Search commands, IDs and shortcuts", c.theme.soft, .Body)} else {
		label(c, {x + 31, top, w - 140, 30}, query, c.theme.fg, .Body)
		if tool(c, {right - 28, top, 24, 30}, .Close, false, !p.binding) {a^ = {
				op    = .ShortcutAction,
				delta = int(Key_Edit.Clear_Search),
			}}
	}
	label(
		c,
		{right - 108, top, 76, 30},
		fmt.tprintf("%d / %d", n, len(pref.Key_Command)),
		c.theme.dim,
		.Small,
		true,
	)
	y := top + 32
	label(c, {x + 10, y, 81, 24}, "Section", c.theme.soft, .Small)
	label(c, {x + 100, y, w - 295, 24}, "Command", c.theme.soft, .Small)
	label(c, {right - 174, y, 160, 24}, "Shortcut", c.theme.soft, .Small)
	y += 24
	fill(c, {x, y, w, 1}, c.theme.rule)
	y += 1
	d := rows_begin(c, r)
	for rank in d.first ..< d.end {
		id := pref.Key_Command(matches[rank].index)
		info := pref.key_info(id)
		row := Box{x, d.y + (rank - d.first) * 26, d.w, 26}
		selected, hot := rank == p.selected, !p.binding && over(c, row)
		if selected || hot {
			fill(c, row, c.theme.focus if selected else c.theme.hover)
			if selected {fill(c, {x, row.y, 2, 26}, c.theme.accent)}
		}
		label(c, {x + 10, row.y, 84, 26}, info.group, c.theme.dim, .Small)
		label(
			c,
			{x + 100, row.y, w - 289, 26},
			info.title,
			c.theme.fg,
			.Bold if selected else .Body,
		)
		name := string(st.labels[id][:st.sizes[id]])
		col := c.theme.accent if st.keys[id] != info.default else c.theme.dim
		if p.binding && p.target == int(id) {name = "Press shortcut…"; col = c.theme.accent}
		if name == "" {name = "—"; col = c.theme.soft}
		label(c, {right - 174, row.y, 158, 26}, name, col, .Caption)
		if hot {
			a^ = {
				op    = .ShortcutAction,
				delta = int(Key_Edit.Select),
				row   = rank,
			}
			if c.mx >= right - 180 && !pref.key_fixed(id) {a^ = {
					op    = .ShortcutAction,
					delta = int(Key_Edit.Bind),
					row   = int(id),
				}}
		}
	}
	rows_end(c, r, d)
	if n == 0 {label(c, {x, y, w, 64}, "No matching commands", c.theme.soft, .Body, true); return}
	cmd := pref.Key_Command(matches[p.selected].index)
	if p.binding {cmd = pref.Key_Command(p.target)}
	meta := pref.key_info(cmd)
	fill(c, {x, foot - 3, w, 1}, c.theme.rule)
	fixed := pref.key_fixed(cmd)
	buf: pref.Key_Label
	def := pref.key_text(meta.default, &buf)
	if def == "" {def = "None"}
	hint := fmt.tprintf("%s    ·    Default   %s", meta.id, def)
	col := c.theme.soft
	if fixed {hint = "This shortcut is always available"}
	if p.binding {hint = "Press " + PRIMARY + "and a letter or digit, or F2–F12"; col = c.theme.accent}
	if p.feedback_n >
	   0 {hint = string(p.feedback[:p.feedback_n]); col = c.theme.warn if p.problem else c.theme.positive}
	label(c, {x, foot, w, 24}, hint, col, .Small)
	foot += 26
	if p.binding {
		label(
			c,
			{x, foot, w - 105, 28},
			"Delete   Clear     Enter   Default     Esc   Cancel",
			c.theme.dim,
			.Small,
		)
		if sound_button(c, {right - 92, foot, 92, 28}, .Close, "Cancel", true) {a^ = {
				op    = .ShortcutAction,
				delta = int(Key_Edit.Cancel),
			}}
		return
	}
	label(c, {x, foot, w - 285, 28}, "↑ ↓   Select      Enter   Assign", c.theme.dim, .Small)
	if sound_button(
		c,
		{right - 266, foot, 82, 28},
		.Undo,
		"Reset",
		!fixed && st.keys[cmd] != meta.default,
	) {a^ = {
			op    = .ShortcutAction,
			delta = int(Key_Edit.Reset),
			row   = int(cmd),
		}}
	if sound_button(
		c,
		{right - 178, foot, 82, 28},
		.Trash,
		"Clear",
		!fixed && st.keys[cmd].key != 0,
	) {a^ = {
			op    = .ShortcutAction,
			delta = int(Key_Edit.Clear),
			row   = int(cmd),
		}}
	if sound_button(c, {right - 90, foot, 90, 28}, .Command, "Assign", !fixed, true) {a^ = {
			op    = .ShortcutAction,
			delta = int(Key_Edit.Bind),
			row   = int(cmd),
		}}
}
