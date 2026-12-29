package main

import pref "../../src/preferences"
import "core:fmt"
import s "vendor:sdl3"

// Keep a reversible working palette. Only Save writes to the user's folder.
Color_Editor :: struct {
	current, saved: pref.Theme,
	active, loaded: bool,
	index:          int,
	hex:            [7]byte,
	n:              int,
}
Color_Cmd :: enum {
	Preset,
	Select,
	Channel,
	Cancel,
	Save,
	Restore,
}

color_action :: proc(e: ^Editor, a: Action) {
	u := &e.space.colors
	if a.op == .Colors {
		if !u.loaded {u.current = pref.theme_default(); u.loaded = true}
		browser_blur(e)
		end_typing(e)
		u.saved, u.active, u.n = u.current, true, 0
		for i in 0 ..< pref.COLOR_COUNT {if pref.color_name(i) == "playhead" {u.index = i; break}}
		if e.window != nil {_ = s.StartTextInput(e.window)}
		return
	}
	if !u.active {return}
	switch Color_Cmd(a.row) {
	case .Preset:
		u.current = pref.theme_preset(a.delta)
	case .Select:
		u.index = a.delta
	case .Channel:
		shift := u32(16 - a.col * 8)
		value := pref.color_at(&u.current, u.index)
		value^ = (value^ & ~(u32(255) << shift)) | (u32(clamp(a.delta, 0, 255)) << shift)
	case .Restore:
		pref.color_at(&u.current, u.index)^ = pref.color_at(&u.saved, u.index)^
	case .Cancel, .Save:
		if Color_Cmd(a.row) == .Cancel {
			u.current = u.saved
		} else {
			if u.n !=
			   0 {notice(e, "Enter all six hexadecimal digits or clear the field", true); return}
			if err := pref.save_theme_at(e.settings.dir, &u.current);
			   err != "" {notice(e, err, true); return}
			e.space.theme_stamp = stamp(e.space.theme_path)
			notice(e, "Saved user color scheme")
		}
		u.active = false
		if e.window != nil {_ = s.StopTextInput(e.window)}
	}
	u.n = 0
}

color_text :: proc(u: ^Color_Editor, text: string) {
	for c in transmute([]byte)text {
		if c == '#' {u.n = 0; continue}
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F') {continue}
		u.hex[0] = '#'
		u.n += 1
		u.hex[u.n] = c
		if u.n == 6 {
			if v, ok := pref.parse_color(string(u.hex[:]));
			   ok {pref.color_at(&u.current, u.index)^ = v}
			u.n = 0
			return
		}
	}
}

color_key :: proc(e: ^Editor, event: s.KeyboardEvent) {
	u := &e.space.colors
	if e.drag.action.op == .ColorsAction {
		if event.key == s.K_ESCAPE {cancel_drag(e)}
		return
	}
	switch event.key {
	case s.K_ESCAPE:
		if u.n >
		   0 {u.n = 0} else {color_action(e, {op = .ColorsAction, row = int(Color_Cmd.Cancel)})}
	case s.K_RETURN:
		color_action(e, {op = .ColorsAction, row = int(Color_Cmd.Save)})
	case s.K_BACKSPACE:
		u.n = max(0, u.n - 1)
	case s.K_UP, s.K_DOWN, s.K_TAB:
		u.n = 0
		u.index =
			(u.index +
				pref.COLOR_COUNT +
				(-1 if event.key == s.K_UP || event.mod & s.KMOD_SHIFT != {} else 1)) %
			pref.COLOR_COUNT
	case s.K_V:
		if event.mod & (s.KMOD_GUI | s.KMOD_CTRL) != {} {
			if clip := s.GetClipboardText(); clip != nil {
				defer s.free(clip)
				if len(cstring(clip)) <= 7 {u.n = 0; color_text(u, string(cstring(clip)))}
			}
		}
	}
}

SCHEME_W :: 658
SCHEME_H :: 468

color_slider :: proc(c: ^Canvas, i: int) -> Box {
	return {(c.w - SCHEME_W) / 2 + 441, (c.h - SCHEME_H) / 2 + 227 + 32 * i, 151, 22}
}

drag_color :: proc(c: ^Canvas, e: ^Editor, a: Action) {
	b := color_slider(c, a.col)
	color_action(
		e,
		{
			op = .ColorsAction,
			row = a.row,
			col = a.col,
			delta = clamp(((c.mx - b.x) * 255 + b.w / 2) / b.w, 0, 255),
		},
	)
}

color_menu :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	u := &e.space.colors
	x, y := (c.w - SCHEME_W) / 2, (c.h - SCHEME_H) / 2
	panel := Box{x, y, SCHEME_W, SCHEME_H}
	a^ = {
		op  = .ColorsAction,
		row = int(Color_Cmd.Cancel),
	}
	if over(c, panel) {a^ = {}}
	shade(c, {0, HEADER, c.w, c.h - HEADER - FOOT}, c.theme.line, 86)
	fill(c, panel, c.theme.strip)
	outline(c, panel, c.theme.keyline)
	label(c, {x + 17, y, 228, 42}, "Color scheme", c.theme.fg, .Title)
	label(c, {x + 422, y, 204, 42}, "All projects", c.theme.soft, .Caption)
	if tool(c, {x + 620, y + 7, 28, 28}, .Close) {a^ = {
			op  = .ColorsAction,
			row = int(Color_Cmd.Cancel),
		}}
	for i in 0 ..< pref.THEME_COUNT {
		p := pref.theme_preset(i)
		r := Box{x + 16 + i * 126, y + 43, 121, 34}
		fill(c, r, p.bg)
		fill(c, {r.x + 9, r.y + 10, 4, 14}, p.accent)
		fill(c, {r.x + 15, r.y + 10, 4, 14}, p.tracks[1])
		label(c, {r.x + 27, r.y, r.w - 28, r.h}, pref.theme_name(i), p.fg, .Bold)
		if u.current == p ||
		   over(c, r) {outline(c, r, c.theme.accent if u.current == p else c.theme.soft)}
		if over(c, r) {a^ = {
				op    = .ColorsAction,
				row   = int(Color_Cmd.Preset),
				delta = i,
			}}
	}
	for i in 0 ..< pref.COLOR_COUNT {
		r := Box{x + 16 + i / 12 * 129, y + 95 + (i % 12) * 26, 124, 25}
		hot := over(c, r)
		if hot || i == u.index {fill(c, r, c.theme.hover if hot else c.theme.focus)}
		if i == u.index {fill(c, {r.x, r.y, 2, r.h}, c.theme.accent)}
		fill(c, {r.x + 9, r.y + 6, 13, 13}, pref.color_at(&u.current, i)^)
		outline(c, {r.x + 8, r.y + 5, 15, 15}, c.theme.keyline)
		label(
			c,
			{r.x + 32, r.y, r.w - 32, r.h},
			pref.color_name(i),
			c.theme.fg if i == u.index else c.theme.dim,
			.Body,
		)
		if hot {a^ = {
				op    = .ColorsAction,
				row   = int(Color_Cmd.Select),
				delta = i,
			}}
	}
	value := pref.color_at(&u.current, u.index)^
	label(c, {x + 421, y + 92, 218, 30}, pref.color_name(u.index), c.theme.fg, .Bold)
	fill(c, {x + 421, y + 126, 218, 46}, value)
	fill(c, {x + 421, y + 176, 218, 33}, c.theme.bg)
	label(
		c,
		{x + 432, y + 176, 108, 33},
		fmt.tprintf("#%06x", value) if u.n == 0 else string(u.hex[:u.n + 1]),
		c.theme.fg,
		.Bold,
	)
	label(c, {x + 522, y + 176, 110, 33}, "Type or paste", c.theme.soft, .Small, true)
	for ch, i in ([3]string{"R", "G", "B"}) {
		b := color_slider(c, i)
		channel := int((value >> u32(16 - 8 * i)) & 255)
		label(c, {b.x - 20, b.y, 20, 22}, ch, c.theme.dim, .Small)
		fill(c, {b.x, b.y + 9, b.w, 4}, c.theme.rule)
		fill(c, {b.x, b.y + 9, b.w * channel / 255, 4}, c.theme.accent)
		fill(c, {b.x + b.w * channel / 255 - 2, b.y + 3, 4, 16}, c.theme.fg)
		figures(c, {b.x + b.w + 6, b.y, 34, 22}, fmt.tprint(channel), c.theme.fg)
		if over(c, b) {a^ = {
				op  = .ColorsAction,
				row = int(Color_Cmd.Channel),
				col = i,
			}}
	}
	if action_button(c, {x + 421, y + 332, 145, 28}, .Undo, "Restore color") {a^ = {
			op  = .ColorsAction,
			row = int(Color_Cmd.Restore),
		}}
	fill(c, {x + 16, y + 414, 626, 1}, c.theme.rule)
	label(
		c,
		{x + 17, y + 421, 330, 36},
		"↑  ↓   Select color      ·      Esc   Discard",
		c.theme.dim,
		.Caption,
	)
	if action_button(c, {x + 427, y + 425, 100, 30}, .Close, "Cancel") {a^ = {
			op  = .ColorsAction,
			row = int(Color_Cmd.Cancel),
		}}
	if action_button(c, {x + 534, y + 425, 106, 30}, .Check, "Save", true) {a^ = {
			op  = .ColorsAction,
			row = int(Color_Cmd.Save),
		}}
}

dark_background :: proc(rgb: u32) -> bool {
	return 299 * (rgb >> 16) + 587 * ((rgb >> 8) & 255) + 114 * (rgb & 255) < 128000
}
