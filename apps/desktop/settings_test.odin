package main

import "../../src/model"
import pref "../../src/preferences"
import "core:math"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"
import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

@(test)
settings_editor_scope :: proc(t: ^testing.T) {
	e: Editor
	root, err := os.mkdir_temp("", "sig-prefs-grid-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(root); delete(root)}
	if !init_held_editor(t, &e, root) {return}
	defer close_editor(&e)
	st := &e.settings
	cfg := pref.settings_default()
	install_preferences(&e, &cfg)
	rev := e.current.revision
	key_event(&e, {key = s.K_COMMA, mod = s.KMOD_CTRL})
	if !testing.expect(t, st.active && st.page == .Audio) {return}
	key_event(&e, {key = s.K_F, mod = s.KMOD_CTRL})
	settings_text(&e, "Ghost notes")
	testing.expect(t, st.page == .Editing)
	key_event(&e, {key = s.K_RETURN})
	settings_action(&e, settings_option(.Velocity, 37))
	settings_action(&e, settings_option(.Snap, 2))
	settings_action(&e, settings_option(.Guides))
	key_event(&e, {key = s.K_DELETE})
	testing.expect(t, rev == e.current.revision && e.grid.clip != nil && settings_dirty(&e))
	testing.expect(t, default_velocity(&e) == 108 && !e.hide_guides)
	ch: [len(pref.SETTING_KEYS)]pref.Setting_Change
	testing.expect_value(t, len(settings_diff(st, &ch)), 3)
	settings_action(&e, settings_option(.WheelGlide, 2))
	settings_action(&e, settings_option(.Reset))
	testing.expect(t, !settings_dirty(&e) && st.draft.wheel_glide == .Normal)
	settings_action(&e, settings_option(.Velocity, 37))
	settings_action(&e, settings_option(.Snap, 2))
	settings_action(&e, settings_option(.Guides))
	next := st.draft
	settings_action(&e, settings_option(.Theme, 4))
	key_event(&e, {key = s.K_ESCAPE})
	testing.expect(
		t,
		!st.active && !e.hide_guides && e.space.colors.current == pref.theme_default(),
	)
	testing.expect(t, st.current == cfg && e.current.revision == rev)
	install_preferences(&e, &next)
	testing.expect(t, clip_grid(&e) == STEP && e.hide_guides)
	dispatch(&e, {op = .Toggle, row = 0, col = 4})
	testing.expect_value(t, e.grid.pattern.notes[len(e.grid.pattern.notes) - 1].velocity, 37)
	dispatch(&e, {op = .View, delta = int(View.Roll)})
	e.roll.cursor = STEP
	e.roll.pitch = 63
	e.roll.focused = true
	key_event(&e, {key = s.K_RETURN})
	n := e.grid.pattern.notes[len(e.grid.pattern.notes) - 1]
	testing.expect(t, n.velocity == 37 && n.tick == STEP && n.key == 63)
}

@(test)
settings_preview_smoothing :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	root, ok := make_test_bundle(t, vm.arena_allocator(&a))
	if !ok {return}
	defer os.remove_all(root)
	whole, split: Playback
	for p in ([]^Playback{&whole, &split}) {
		if err := audition_sample(p, root, "kick", 60); !testing.expect(t, err == "", err) {return}
	}
	defer release_audition(&whole)
	defer release_audition(&split)
	a1, a2: [FADE * 3][2]f32
	process(&whole, a1[:FADE]); process(&split, a2[:FADE])
	set_audition_gain(&whole, -12)
	set_audition_gain(&split, -12)
	process(&whole, a1[FADE:])
	for at := FADE; at < len(a2); at += 11 {process(&split, a2[at:min(len(a2), at + 11)])}
	testing.expect(t, a1 == a2)
	testing.expect(
		t,
		math.abs(whole.preview_attenuation - (1 - f32(math.pow(10.0, -.6)))) < .000001,
	)
	testing.expect(t, whole.preview_ramp == 0 && split.preview_ramp == 0)
}

@(test)
settings_page_follow :: proc(t: ^testing.T) {
	e := Editor {
		bars = 4,
		tick = 6 * model.BAR,
	}
	transport_play(&e.rt)
	follow_position(&e)
	testing.expect_value(t, e.start, 0)
	e.settings.current.follow_playhead = true
	follow_position(&e)
	testing.expect_value(t, e.start, 4)
	e.start = 1
	follow_position(&e)
	testing.expect_value(t, e.start, 1)
	e.drag.action = {
		op = .Move,
	}
	e.tick = 10 * model.BAR
	follow_position(&e)
	testing.expect_value(t, e.start, 1)
	e.drag = {}
	e.tick = 11 * model.BAR
	follow_position(&e)
	testing.expect_value(t, e.start, 8)
	e.tick = 0
	follow_position(&e)
	testing.expect_value(t, e.start, 0)
}

// Called within the shared SDL lifetime. This checks actual click targets
// returned by draw(), not a second model of the rendered controls.
verify_settings :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor) {
	cfg := pref.settings_default()
	install_preferences(e, &cfg)
	settings_open(e)
	defer settings_close(e)
	panel, b := settings_bounds(c), settings_area(c)
	c.mx, c.my = b.x + 286, b.y + 195
	first := draw(c, e)
	testing.expect(t, first == settings_option(.Frames, 64))
	panel_press(c, e, first, false, false, {})
	testing.expect_value(t, e.settings.draft.buffer_frames, 64)
	for page in Settings_Page {
		c.mx = panel.x + 71
		c.my = panel.y + 118 + int(page) * 36
		before := draw(c, e)
		if testing.expect(t, before == settings_option(.Page, int(page))) {
			panel_press(c, e, before, false, false, {})
			testing.expect(t, e.settings.page == page)
			testing.expect(t, draw(c, e) == before)
		}
	}
	settings_page(e, .Recording)
	c.mx, c.my = b.x + b.w - 40, b.y + 12
	testing.expect_value(t, draw(c, e), settings_option(.Rescan))
	c.mx, c.my = b.x + 44, b.y + 48
	testing.expect_value(t, draw(c, e), settings_option(.CaptureDevice, 0))
	for channel in Capture_Channel {
		c.mx, c.my = b.x + 164 + (2 * int(channel) + 1) * (b.w - 164) / 6, b.y + 229
		testing.expect_value(t, draw(c, e), settings_option(.CaptureChannel, int(channel)))
	}
	testing.expect(t, e.settings.capture.scan == nil && !e.settings.capture.scanned)
	c.mx, c.my = 10, 10
	testing.expect(t, draw(c, e).op == .None)
	settings_action(e, settings_option(.Page, int(Settings_Page.Editing)))
	for mode in pref.Wheel_Glide {
		c.mx, c.my = b.x + 250 + (2 * int(mode) + 1) * (b.w - 250) / 6, b.y + 4 * EDITING_ROW + 14
		a := draw(c, e)
		testing.expect_value(t, a, settings_option(.WheelGlide, int(mode)))
		panel_press(c, e, a, false, false, {})
		testing.expect(t, e.settings.draft.wheel_glide == mode && e.settings.current == cfg)
	}
	slider := settings_slider(c, .Velocity)
	c.mx, c.my = slider.x, slider.y + 12
	panel_press(c, e, draw(c, e), false, false, {})
	testing.expect_value(t, e.settings.draft.new_velocity, 1)
	c.mx += slider.w + 30
	panel_motion(c, e)
	testing.expect_value(t, e.settings.draft.new_velocity, 127)
	key_event(e, {key = s.K_ESCAPE})
	testing.expect(t, e.settings.draft.new_velocity == 108 && e.settings.active)
	c.mx, c.my = b.x + b.w - 42, panel.y + panel.h - 26
	testing.expect(t, draw(c, e) == settings_option(.Apply))
}

@(test)
settings_count_in_targets :: proc(t: ^testing.T) {
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO}), string(s.GetError())) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true)) {return}
	e: Editor
	capture_settings(&e)
	defer settings_close(&e)
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(&c, 1060, 680, scale)) {return}
		b := settings_area(&c)
		for bars in ([3]int{1, 2, 0}) {
			c.mx, c.my = b.x + 164 + (2 * bars + 1) * (b.w - 164) / 6, b.y + 300
			a: Action
			draw_settings(&c, &e, &a)
			testing.expect_value(t, a, settings_option(.CaptureCountIn, bars))
			settings_press(&c, &e, a, false)
			draw_settings(&c, &e, &a)
			testing.expect_value(t, a, settings_option(.CaptureCountIn, bars))
			testing.expect_value(t, e.settings.draft.recording_count_in_bars, bars)
			testing.expect(t, e.settings.current.recording_count_in_bars == 0)
			when #config(SIG_COUNT_IN_SNAPSHOT, "") != "" {
				if bars == 1 &&
				   scale ==
					   1 {testing.expect(t, screenshot(&c, #config(SIG_COUNT_IN_SNAPSHOT, "")))}
			}
		}
		testing.expect(
			t,
			!settings_dirty(&e) && !e.settings.capture.scanned && e.settings.capture.scan == nil,
		)
	}
}

@(test)
settings_count_in_profile :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-count-in-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e: Editor
	st := &e.settings
	st.dir, st.path = dir, pref.settings_file(dir)
	defer delete(st.path)
	settings_open(&e)
	settings_key(&e, {key = s.K_F, mod = TEST_PRIMARY})
	settings_text(&e, "count-in")
	settings_key(&e, {key = s.K_RETURN})
	if !testing.expect(t, st.page == .Recording && st.focus.cmd == .CaptureCountIn) {return}
	settings_key(&e, {key = s.K_RIGHT})
	testing.expect_value(t, st.draft.recording_count_in_bars, 1)
	settings_key(&e, {key = s.K_END})
	settings_key(&e, {key = s.K_RIGHT})
	testing.expect_value(t, st.draft.recording_count_in_bars, 2)
	settings_key(&e, {key = s.K_DELETE})
	testing.expect(t, !settings_dirty(&e))
	settings_key(&e, {key = s.K_RIGHT})
	settings_action(&e, settings_option(.Cancel))
	testing.expect(t, !st.active && !os.exists(st.path))
	capture_settings(&e)
	settings_action(&e, settings_option(.CaptureCountIn, 2))
	settings_action(&e, settings_option(.Apply))
	saved, why := pref.load_settings_at(dir)
	if !testing.expect(
		t,
		why == "" && saved == st.current && saved.recording_count_in_bars == 2,
	) {return}
	capture_settings(&e)
	settings_action(&e, settings_option(.Reset))
	testing.expect_value(t, st.draft.recording_count_in_bars, 0)
	settings_action(&e, settings_option(.Apply))
	saved, why = pref.load_settings_at(dir)
	testing.expect(
		t,
		why == "" && !st.active && saved == pref.settings_default() && st.current == saved,
	)
}

@(test)
settings_keyboard_profile :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-settings-edit-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(dir)
	e, p := test_editor_commands()
	current := Snapshot {
		project = &p,
	}
	e.current = &current
	st := &e.settings
	st.dir = dir
	st.path = pref.settings_file(dir)
	defer {delete(st.path); delete(dir)}
	key_event(&e, {key = s.K_COMMA, mod = TEST_PRIMARY})
	if !testing.expect(t, st.active && st.page == .Audio) {return}
	key_event(&e, {key = s.K_DOWN})
	key_event(&e, {key = s.K_DOWN})
	key_event(&e, {key = s.K_DOWN})
	testing.expect(t, st.focus.cmd == .Frames)
	key_event(&e, {key = s.K_LEFT})
	testing.expect_value(t, st.draft.buffer_frames, 128)
	key_event(&e, {key = s.K_RIGHT})
	key_event(&e, {key = s.K_DOWN})
	key_event(&e, {key = s.K_LEFT, mod = s.KMOD_SHIFT})
	testing.expect_value(t, st.draft.preview_gain_db, -16)
	key_event(&e, {key = s.K_F, mod = TEST_PRIMARY})
	settings_text(&e, "New   VeLoCity")
	testing.expect(t, st.page == .Editing && st.focus.cmd == .Page && st.search_focus)
	key_event(&e, {key = s.K_RETURN})
	testing.expect(t, st.focus.cmd == .Velocity)
	key_event(&e, {key = s.K_UP})
	key_event(&e, {key = s.K_RIGHT})
	testing.expect_value(t, pref.get(&st.draft, "clip_snap"), "step")
	key_event(&e, {key = s.K_DOWN})
	key_event(&e, {key = s.K_HOME})
	testing.expect_value(t, st.draft.new_velocity, 1)
	key_event(&e, {key = s.K_END})
	key_event(&e, {key = s.K_LEFT, mod = s.KMOD_SHIFT})
	testing.expect_value(t, st.draft.new_velocity, 117)
	key_event(&e, {key = s.K_DOWN})
	key_event(&e, {key = s.K_SPACE})
	key_event(&e, {key = s.K_SPACE, repeat = true})
	testing.expect(t, !st.draft.show_guides && !e.hide_guides && !os.exists(st.path))
	key_event(&e, {key = s.K_F, mod = TEST_PRIMARY})
	settings_text(&e, "mouse wheel")
	key_event(&e, {key = s.K_RETURN})
	testing.expect(t, st.focus.cmd == .WheelGlide)
	key_event(&e, {key = s.K_END})
	testing.expect(t, st.draft.wheel_glide == .Off && st.current.wheel_glide == .Normal)
	key_event(&e, {key = s.K_LEFT})
	key_event(&e, {key = s.K_RETURN, mod = TEST_PRIMARY})
	if !testing.expect(
		t,
		!st.active && e.hide_guides && os.exists(st.path),
		string(st.report[:st.report_n]),
	) {return}
	seen, why := pref.load_settings_at(dir)
	testing.expect(t, why == "" && seen == st.current && seen.new_velocity == 117)
	testing.expect_value(t, seen.wheel_glide, .Short)
	testing.expect(
		t,
		seen.preview_gain_db == -16 && seen.buffer_frames == 256 && e.current == &current,
	)
	// A concurrent writer changed the field the editor is modifying.
	settings_open(&e)
	settings_action(&e, settings_option(.Velocity, 118))
	_, why = pref.patch_settings_at(dir, []pref.Setting_Change{{"new_velocity", "42"}})
	testing.expect(t, why == "")
	key_event(&e, {key = s.K_RETURN, mod = TEST_PRIMARY})
	testing.expect(
		t,
		st.active && st.failed && st.current.new_velocity == 117 && st.draft.new_velocity == 118,
	)
	key_event(&e, {key = s.K_ESCAPE})
	testing.expect(t, settings_reload(&e) && default_velocity(&e) == 42)
	// Disjoint changes survive and become visible on the next settings poll.
	settings_open(&e)
	settings_action(&e, settings_option(.Follow))
	_, why = pref.patch_settings_at(dir, []pref.Setting_Change{{"new_velocity", "80"}})
	testing.expect(t, why == "")
	key_event(&e, {key = s.K_RETURN, mod = TEST_PRIMARY})
	testing.expect(t, !st.active && settings_reload(&e))
	testing.expect(t, default_velocity(&e) == 80 && st.current.follow_playhead)
}

@(test)
settings_focus_and_search :: proc(t: ^testing.T) {
	e: Editor
	settings_open(&e)
	st := &e.settings
	for page in Settings_Page {
		if page == .Shortcuts {continue}
		settings_page(&e, page)
		testing.expect(t, st.focus.cmd == .Page)
		settings_key(&e, {key = s.K_UP})
		testing.expect(t, st.focus.cmd == .Reset)
		settings_key(&e, {key = s.K_DOWN})
		testing.expect(t, settings_field_enabled(&e, st.focus))
	}
	st.locations[0].override = true
	st.locations[1].override = false
	settings_page(&e, .Locations)
	settings_focus_step(&e, 1)
	testing.expect(t, st.focus.cmd == .Folder && st.focus.slot == 1)
	settings_key(&e, {key = s.K_F, mod = s.KMOD_CTRL})
	settings_text(&e, "nowhere")
	settings_key(&e, {key = s.K_RETURN})
	testing.expect(t, st.active && st.search_focus)
	settings_key(&e, {key = s.K_ESCAPE})
	testing.expect(t, !st.search_focus && st.query_n == 0)
	settings_key(&e, {key = s.K_TAB})
	testing.expect(t, st.page == .Audio)
	settings_key(&e, {key = s.K_TAB, mod = s.KMOD_SHIFT})
	testing.expect(t, st.page == .Locations)
	settings_close(&e)
}
