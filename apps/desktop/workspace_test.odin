package main

import pref "../../src/preferences"
import ws "../../src/workspace"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

@(test)
drag_panels_restore_and_persist_layout :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-layout-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(dir)
	e: Editor
	defer close_workspace(&e)
	e.space.dir = dir
	e.space.path = pref.workspace_path(dir)
	c := Canvas {
		w = 1440,
		h = 900,
	}
	arrange_panels(&c, &e)
	st := &e.space
	original := st.tree
	sp := st.geometry.splitters[0]
	c.mx, c.my = sp.rect.x, sp.rect.y
	panel_press(&c, &e, {op = .Split, row = sp.node, col = int(sp.axis)}, false, false, {})
	c.mx += 96
	c.my += 68
	panel_motion(&c, &e)
	testing.expect(t, st.tree != original)
	cancel_drag(&e)
	testing.expect_value(t, st.tree, original)

	// Move an inactive tab into its own group, then use the same drop
	// data that was used to paint the preview to check the actual split.
	node, index, found := ws.find(&st.tree, .Roll)
	if !testing.expect(t, found) {return}
	r := st.geometry.panel_rects[.Sequencer]
	c.mx, c.my = r.x + 134, r.y + 15
	panel_press(
		&c,
		&e,
		{op = .DockTab, row = node, col = index, delta = int(ws.Panel.Roll)},
		false,
		false,
		{},
	)
	c.mx, c.my = r.x + r.w - 8, r.y + r.h / 2
	panel_motion(&c, &e)
	if !testing.expect(t, st.can_drop && st.edge == .Right) {return}
	preview := st.preview
	release(&e)
	arrange_panels(&c, &e)
	testing.expect_value(t, st.geometry.panel_rects[.Roll], preview)
	testing.expect(t, st.geometry.visible[.Roll] && st.geometry.visible[.Sequencer])
	testing.expect(t, e.view == .Roll && st.focus == .Roll)
	saved, msg := pref.load(dir, pref.CURRENT)
	testing.expect_value(t, msg, "")
	testing.expect(t, ws.equivalent(&saved, &st.tree))

	workspace_action(&e, {op = .Workspace})
	workspace_action(&e, {op = .WorkspaceAction, row = int(Workspace_Cmd.Name)})
	workspace_name(st, "Bass Mix")
	save_named_layout(&e)
	testing.expect(t, !st.menu && !e.error)
	workspace_action(
		&e,
		{op = .WorkspaceAction, row = int(Workspace_Cmd.Preset), delta = int(ws.Preset.Mix)},
	)
	workspace_action(&e, {op = .Workspace})
	workspace_action(&e, {op = .WorkspaceAction, row = int(Workspace_Cmd.Name)})
	workspace_name(st, "bass-mix")
	save_named_layout(&e)
	testing.expect(t, st.replace_pending)
	copy_, why := pref.load(dir, "bass-mix")
	testing.expect_value(t, why, "")
	testing.expect_value(t, copy_, saved)
	workspace_key(&e, {key = s.K_ESCAPE})
	for name, i in st.names {
		if name ==
		   "bass-mix" {workspace_action(&e, {op = .WorkspaceAction, row = int(Workspace_Cmd.Restore), delta = i}); break}
	}
	testing.expect_value(t, st.tree, saved)
}

@(test)
tab_and_pointer_geometry_do_not_drift :: proc(t: ^testing.T) {
	g := ws.Group_Rect {
		rect = {88, 65, 567, 200},
		tab_count = 4,
		tabs = {0 = .Spectrum, 1 = .Sounds, 2 = .Arrangement, 3 = .Sequencer},
	}
	anchor := panel_tab(&g, 2)
	for p in g.tabs[:g.tab_count] {
		g.active = p
		testing.expect_value(t, panel_tab(&g, 2), anchor)
		c := Canvas {
			w  = 1400,
			h  = 814,
			mx = 232,
			my = 163,
		}
		r := panel_bounds(p, g.rect)
		v := enter_panel(&c, p, r, false)
		testing.expect_value(t, c.mx - c.ox, 232 - r.x)
		testing.expect_value(t, c.my - c.oy, 163 - r.y)
		testing.expect_value(t, c.w - c.ox, r.w)
		testing.expect_value(t, c.h - c.oy, r.h)
		leave_panel(&c, v, false)
		testing.expect(
			t,
			!c.local &&
			c.ox == 0 &&
			c.oy == 0 &&
			c.mx == 232 &&
			c.my == 163 &&
			c.w == 1400 &&
			c.h == 814,
		)
	}
}

@(test)
appearance_drag_cancel_and_restore :: proc(t: ^testing.T) {
	e: Editor
	c := Canvas {
		w = 1280,
		h = 820,
	}
	u := &e.space.colors
	workspace_action(&e, {op = .Colors})
	color_text(u, "#fa6c12")
	testing.expect_value(t, u.current.playhead, u32(0xfa6c12))
	b := color_slider(&c, 1)
	c.mx, c.my = b.x + b.w - 1, b.y + 8
	panel_press(
		&c,
		&e,
		{op = .ColorsAction, row = int(Color_Cmd.Channel), col = 1},
		false,
		false,
		{},
	)
	testing.expect(t, u.current.playhead != 0xfa6c12)
	key_event(&e, {key = s.K_ESCAPE})
	testing.expect(t, e.drag.action.op == .None && u.active && u.current.playhead == 0xfa6c12)
	key_event(&e, {key = s.K_ESCAPE})
	testing.expect(t, !u.active && u.current == pref.theme_default())
}
