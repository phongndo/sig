package main

import pref "../../src/preferences"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

@(test)
launch_and_resume :: proc(t: ^testing.T) {
	home, err := os.mkdir_temp("", "sig-launch-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(home)
	defer os.remove_all(home)
	config := fmt.tprintf("%s/preferences", home)
	{
		e: Editor
		defer close_editor(&e)
		e.space.loader.home = strings.clone(config)
		if !testing.expect(t, launch_project(&e, "", home, "resume")) {return}
		testing.expect(
			t,
			e.current.project.name == "Sketchpad" &&
			len(e.current.project.samples) == 0 &&
			e.current.revision == 0,
		)
		dispatch(&e, {op = .SeedPitch, delta = 60, col = 0})
		if !testing.expect(t, e.current.revision == 1) {return}
		testing.expect(t, !os.exists(fmt.tprintf("%s/Music/Sig/Afterglow.sigproj", home)))
	}
	chosen := fmt.tprintf("%s/Session α.sigproj", home)
	{
		e: Editor
		defer close_editor(&e)
		e.space.loader.home = strings.clone(config)
		if !testing.expect(
			t,
			launch_project(&e, "", home, "sketchpad") && e.current.revision == 1,
		) {return}
		if !testing.expect(t, switch_project(&e, chosen, true)) {return}
		// Without a visible interactive window no recent file is touched.
		testing.expect(t, !os.exists(config))
		if !testing.expect_value(t, pref.change_recent(config, chosen), "") {return}
	}
	names := [3]string{"Session α", "Afterglow", "Sketchpad"}
	for mode, i in ([3]string{"resume", "example", "sketchpad"}) {
		e: Editor
		defer close_editor(&e)
		e.space.loader.home = strings.clone(config)
		if !testing.expect(t, launch_project(&e, "", home, mode)) {return}
		testing.expect_value(t, e.current.project.name, names[i])
		testing.expect(t, !transport_running(&e.rt))
	}
	// A stale recent points at an unavailable disk. Fall back without
	// constructing anything under the missing path.
	if !testing.expect(t, os.remove_all(chosen) == nil) {return}
	e: Editor
	defer close_editor(&e)
	e.space.loader.home = strings.clone(config)
	if !testing.expect(t, launch_project(&e, "", home, "resume")) {return}
	testing.expect(
		t,
		e.current.project.name == "Sketchpad" && !os.exists(chosen) && e.current.revision == 1,
	)
	testing.expect(t, e.error && strings.contains(string(e.hint[:e.hint_size]), "unavailable"))
}

@(test)
launch_recent_chooser :: proc(t: ^testing.T) {
	home, err := os.mkdir_temp("", "sig-recent-ui-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(home)
	defer os.remove_all(home)
	e: Editor
	if !init_composer(t, &e, home) {return}
	defer close_editor(&e)
	config := fmt.tprintf("%s/preferences", home)
	e.space.loader.home = strings.clone(config)
	for name in ([4]string{"Night shift", "Piano sketches", "Spring mix", "Missing"}) {
		if !testing.expect(t, switch_project(&e, fmt.tprintf("%s/%s", home, name), true)) {return}
		if !testing.expect_value(t, pref.change_recent(config, e.root), "") {return}
	}
	missing := strings.clone(e.root)
	defer delete(missing)
	if !testing.expect(t, switch_project(&e, fmt.tprintf("%s/Blank", home), true)) {return}
	os.remove_all(missing)
	e.space.loader.preview = true
	testing.expect(t, !command_item(&e, .FileRecent).enabled)
	e.space.loader.preview = false
	key_event(&e, {key = s.K_O, mod = TEST_PRIMARY | s.KMOD_LALT})
	st := &e.starter
	if !testing.expect(
		t,
		st.active && st.mode == .Recent && starter_poll(&e, true) && st.count == 4,
	) {return}
	key_event(&e, {key = s.K_RETURN})
	if !testing.expect(
		t,
		st.active && st.status.error && e.current.project.name == "Blank",
	) {return}
	key_event(&e, {key = s.K_BACKSPACE, mod = TEST_PRIMARY})
	if !testing.expect(t, starter_poll(&e, true) && st.count == 3 && !os.exists(missing)) {return}
	key_event(&e, {key = s.K_DOWN})
	testing.expect_value(t, st.row, 1)
	starter_text(st, "piano")
	if !testing.expect(t, st.count == 1 && st.row == 0) {return}
	key_event(&e, {key = s.K_RETURN})
	testing.expect(t, !st.active && e.current.project.name == "Piano sketches")
}

@(test)
recent_pixels :: proc(t: ^testing.T) {
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO})) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true) && configure_snapshot(&c, 1060, 680, 1)) {return}
	e: Editor
	r := pref.Recent_Projects {
		count = pref.RECENT_LIMIT,
	}
	job := Starter_Job {
		recent = &r,
	}
	indices: [pref.RECENT_LIMIT]int
	for &idx, i in indices {
		idx = i
		copy(
			r.paths[i][:],
			fmt.tprintf("/Music/Sig/Session %02d/Sketch %02d.sigproj", i + 1, i + 1),
		)
	}
	st := &e.starter
	st^ = {
		active  = true,
		mode    = .Recent,
		catalog = &job,
		count   = len(indices),
		matches = indices[:],
	}
	for scale in 1 ..= 2 {
		if scale > 1 && !testing.expect(t, configure_snapshot(&c, 1060, 680, scale)) {return}
		st.viewport = {}
		st.row, st.first = 0, 0
		b := starter_bounds(&c, st)
		rows := starter_pointer_rows(&c, st)
		c.mx, c.my = rows.view.x + 8, rows.view.y + 29
		panel_scroll(&c, &e, -1, -0.5)
		a: Action
		starter_draw(&c, &e, &a)
		testing.expect(t, st.row == 0 && a.op == .StarterAction && a.delta == 1)
		starter_move(st, st.count - 1)
		c.mx, c.my = b.x + 36, b.y + b.h - 26
		starter_draw(&c, &e, &a)
		testing.expect(t, a.op == .StarterAction && a.row == int(Starter_Op.Forget))
		if path := os.get_env("SIG_RECENT_SNAPSHOT", context.temp_allocator);
		   path != "" && scale == 1 {
			testing.expect(t, screenshot(&c, path))
		}
	}
}
