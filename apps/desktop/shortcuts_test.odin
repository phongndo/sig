package main

import pref "../../src/preferences"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

TEST_PRIMARY :: s.KMOD_GUI when ODIN_OS == .Darwin else s.KMOD_CTRL

@(test)
platform_modifiers :: proc(t: ^testing.T) {
	testing.expect(
		t,
		shortcut_chord({key = s.K_A, mod = TEST_PRIMARY}) == pref.Chord{'A', {.Primary}},
	)
	when ODIN_OS != .Darwin {
		// Preserve Super and AltGr for the OS and keyboard input.
		testing.expect(t, shortcut_chord({key = s.K_A, mod = s.KMOD_GUI}) == {})
		testing.expect(t, shortcut_chord({key = s.K_A, mod = s.KMOD_RALT | s.KMOD_CTRL}) == {})
	}
}

@(test)
shortcut_assignment :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-binding-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	e, project := test_editor_commands()
	snap := Snapshot {
		project = &project,
	}
	e.current = &snap
	reindex(&e.grid, &project)
	defer delete(e.grid.rows)
	e.shortcuts.dir = dir
	e.shortcuts.path = pref.key_path(dir)
	defer {os.remove_all(e.shortcuts.dir); shortcuts_close(&e)}
	shortcuts_reload(&e)
	for id in pref.Key_Command {
		item := command_item(&e, id)
		testing.expect(t, item.action.op != .None && item.title != "")
	}
	key_event(&e, {key = s.K_K, mod = TEST_PRIMARY})
	palette_input(&e.palette, "toggle looping")
	key_event(&e, {key = s.K_RETURN, mod = TEST_PRIMARY})
	testing.expect(t, e.palette.binding && e.palette.target == int(pref.Key_Command.TransportLoop))
	key_event(&e, {key = s.K_O, mod = TEST_PRIMARY})
	testing.expect(t, e.palette.binding && e.palette.problem && !e.rt.once)
	key_event(&e, {key = s.K_F6})
	testing.expect(t, !e.palette.binding && e.palette.active && !e.palette.problem)
	testing.expect_value(t, command_item(&e, .TransportLoop).shortcut, "F6")
	key_event(&e, {key = s.K_ESCAPE})
	key_event(&e, {key = s.K_L})
	testing.expect(t, !e.rt.once)
	key_event(&e, {key = s.K_F6})
	key_event(&e, {key = s.K_F6, repeat = true})
	testing.expect(t, e.rt.once)
	e.rename.active = true
	key_event(&e, {key = s.K_F6})
	e.rename.active = false
	testing.expect(t, e.rt.once)

	// The settings panel also edits commands disabled in the current view.
	shortcut_panel_reset(&e)
	shortcut_panel_text(&e, "view.ghost_notes")
	shortcut_panel_key(&e, {key = s.K_RETURN})
	testing.expect(t, e.shortcuts.panel.binding)
	shortcut_panel_key(&e, {key = s.K_F8})
	testing.expect_value(t, command_item(&e, .ViewGhostNotes).shortcut, "F8")
	e.hide_guides = true
	key_event(&e, {key = s.K_F8})
	testing.expect(t, e.hide_guides)
	e.view = .Roll
	e.space.ready = true
	key_event(&e, {key = s.K_F8})
	testing.expect(t, e.hide_guides)
	e.space.geometry.visible[.Roll] = true
	key_event(&e, {key = s.K_F8})
	testing.expect(t, !e.hide_guides && e.settings.current.guide_mode == .Pattern)
	shortcut_panel_key(&e, {key = s.K_RETURN})
	shortcut_panel_key(&e, {key = s.K_ESCAPE})
	testing.expect_value(t, command_item(&e, .ViewGhostNotes).shortcut, "F8")
	shortcut_panel_key(&e, {key = s.K_RETURN})
	shortcut_panel_key(&e, {key = s.K_DELETE})
	testing.expect_value(t, command_item(&e, .ViewGhostNotes).shortcut, "")
	_, why := pref.update_keys(dir, {}, {}, reset_all = true)
	testing.expect(t, why == "" && shortcuts_reload(&e))
	testing.expect_value(t, command_item(&e, .TransportLoop).shortcut, "L")
	testing.expect_value(t, command_item(&e, .ViewGhostNotes).shortcut, "G")
	testing.expect(t, !shortcuts_reload(&e))
	testing.expect(t, e.current == &snap && e.current.revision == 0)
}

@(test)
shortcut_panel_focus :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-key-focus-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	e: Editor
	e.shortcuts.dir = dir
	e.shortcuts.path = pref.key_path(dir)
	defer {os.remove_all(dir); shortcuts_close(&e)}
	shortcuts_reload(&e)
	shortcut_panel_reset(&e)
	p := &e.shortcuts.panel
	shortcut_panel_text(&e, "transport")
	matches, n := shortcut_matches(&e)
	target := int(pref.Key_Command.TransportLoop)
	rank := -1
	for match, i in matches[:n] {if match.index == target {rank = i}}
	if !testing.expect(t, rank > 0 && p.selected == 0) {return}

	// A click on a shortcut cell carries the command index, not its rank.
	bind := Action {
		op    = .ShortcutAction,
		delta = int(Key_Edit.Bind),
		row   = target,
	}
	shortcut_panel_action(&e, bind)
	testing.expect(t, p.binding && p.selected == rank && p.target == target)
	shortcut_panel_blur(&e)
	testing.expect(t, !p.binding && palette_query(p) == "transport" && p.selected == rank)
	shortcut_panel_key(&e, {key = s.K_DELETE})
	testing.expect(t, !os.exists(e.shortcuts.path) && e.shortcuts.keys == pref.key_defaults())

	shortcut_panel_action(&e, bind)
	shortcut_panel_key(&e, {key = s.K_F8})
	matches, n = shortcut_matches(&e)
	testing.expect(t, !p.binding && p.selected < n && matches[p.selected].index == target)
	testing.expect_value(t, palette_query(p), "transport")

	// Searching by the old chord would otherwise leave a different action
	// under the Clear/Reset buttons, or hide the row and all feedback.
	shortcut_panel_reset(&e)
	shortcut_panel_text(&e, "F8")
	shortcut_panel_key(&e, {key = s.K_RETURN})
	testing.expect(t, p.binding && p.target == target)
	shortcut_panel_key(&e, {key = s.K_F9})
	testing.expect(t, !p.binding && p.feedback_n > 0 && p.selected == target && p.query_len == 0)
	matches, n = shortcut_matches(&e)
	shortcut_panel_action(
		&e,
		{op = .ShortcutAction, delta = int(Key_Edit.Clear), row = matches[p.selected].index},
	)
	expected := pref.key_defaults()
	expected[.TransportLoop] = {}
	saved, why := pref.load_keys(dir)
	testing.expect(t, why == "" && saved == expected)
}
