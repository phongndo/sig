package main

import "../../src/api"
import pref "../../src/preferences"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import s "vendor:sdl3"

@(test)
studio_from_template :: proc(t: ^testing.T) {
	root, err := os.mkdir_temp("", "sig-start-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(root); delete(root)}
	e: Editor
	if !init_held_editor(t, &e, root) {return}
	defer close_editor(&e)
	e.space.loader.home = strings.clone(root)
	st := &e.starter
	rev := e.current.revision
	key_event(&e, {key = s.K_S, mod = TEST_PRIMARY | s.KMOD_SHIFT})
	if !testing.expect(t, st.active && st.mode == .Save && st.entry.selected) {return}
	starter_text(st, "../illegal")
	key_event(&e, {key = s.K_RETURN})
	testing.expect(t, !starter_ready(st) && st.worker == nil)
	key_event(&e, {key = s.K_A, mod = TEST_PRIMARY})
	starter_text(st, "Keys 🎹")
	key_event(&e, {key = s.K_TAB})
	testing.expect(t, st.setup_only && starter_ready(st))
	key_event(&e, {key = s.K_RETURN})
	if !testing.expect(t, starter_poll(&e, true) && !st.active && !e.error) {return}
	testing.expect(t, rev == e.current.revision && e.current.project.name == "Held")
	// Naming a second capture identically never silently replaces the first.
	dispatch(&e, {op = .SaveTemplate})
	starter_text(st, "Keys 🎹")
	starter_action(&e, .Submit)
	testing.expect(t, starter_poll(&e, true) && st.active && st.status.error)
	starter_action(&e, .Cancel)
	// Close an in-flight scan immediately. Only its worker still owns the
	// manifest data. A later poll retires it without taking text focus.
	key_event(&e, {key = s.K_N, mod = TEST_PRIMARY | s.KMOD_SHIFT})
	if !testing.expect(t, st.active && st.worker != nil) {return}
	key_event(&e, {key = s.K_ESCAPE})
	testing.expect(t, !st.active && starter_poll(&e, true) && st.worker == nil && st.job == nil)
	key_event(&e, {key = s.K_N, mod = TEST_PRIMARY | s.KMOD_SHIFT})
	if !testing.expect(t, starter_poll(&e, true) && st.count == 1 && st.mode == .Browse) {return}
	starter_text(st, "missing")
	testing.expect(t, st.count == 0 && !starter_ready(st))
	key_event(&e, {key = s.K_A, mod = TEST_PRIMARY})
	starter_text(st, "key")
	testing.expect(t, st.count == 1 && starter_ready(st))
	// Simulate the single-use native save dialog's return.
	st.selected_name = st.catalog.items[st.matches[0]].name
	st.choosing = true
	starter_destination(&e, "")
	testing.expect(t, !st.choosing && starter_ready(st))
	st.choosing = true
	starter_destination(&e, fmt.tprintf("%s/New take", root))
	if !testing.expect(t, starter_poll(&e, true) && !st.active) {return}
	p := e.current.project
	testing.expect(t, e.current.revision == 0 && p.name == "New take" && len(p.samples) == 1)
	testing.expect(t, len(p.clips) == 1 && len(p.patterns[0].notes) == 0)
	testing.expect(t, os.exists(fmt.tprintf("%s/Held.sigproj/project.json", root)))
	testing.expect(
		t,
		os.exists(fmt.tprintf("%s/templates/Keys 🎹.sigtemplate/project.json", root)),
	)
	dispatch(&e, {op = .SaveTemplate})
	st.revision += 1
	starter_action(&e, .Submit)
	testing.expect(t, starter_poll(&e, true) && st.active && st.status.error)
	testing.expect(t, !os.exists(fmt.tprintf("%s/templates/New take.sigtemplate", root)))
	starter_action(&e, .Cancel)
	// A recording uses a separate source callback and never changes the
	// current project if decoding fails.
	starter_open(&e, .Recording, fmt.tprintf("%s/no.wav", root))
	st.choosing = true
	starter_destination(&e, fmt.tprintf("%s/Listen", root))
	testing.expect(t, starter_poll(&e, true) && st.active && st.status.error)
	testing.expect(
		t,
		e.current.project.name == "New take" && !os.exists(fmt.tprintf("%s/Listen.sigproj", root)),
	)
	starter_action(&e, .Cancel)
	testing.expect(
		t,
		drop_recording("take.FLAC") && drop_recording("stem.mp3") && !drop_recording("notes.mid"),
	)
	starter_open(&e, .Recording, fmt.tprintf("%s/tone.wav", root))
	st.choosing = true
	starter_destination(&e, fmt.tprintf("%s/Listen", root))
	if !testing.expect(t, starter_poll(&e, true) && !st.active && !e.error) {return}
	testing.expect(
		t,
		e.current.project.name == "Listen" && len(e.current.project.audio_clips) == 1,
	)
	testing.expect(t, !command_item(&e, .FileExportMidi).enabled)
}

verify_starter :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor) {
	defer starter_close(e)
	mx, my := c.mx, c.my
	defer {c.mx, c.my = mx, my}
	dispatch(e, command_item(e, .FileSaveTemplate).action)
	st := &e.starter
	if !testing.expect(t, st.active) {return}
	b := starter_bounds(c, st)
	c.mx, c.my = b.x + b.w - 60, b.y + 120
	a := draw(c, e)
	if !testing.expect(t, a.op == .StarterAction && a.row == int(Starter_Op.Setup)) {return}
	panel_press(c, e, a, false, false, {})
	testing.expect(t, st.setup_only && st.active)
	c.mx, c.my = b.x + b.w - 51, b.y + b.h - 27
	a = draw(c, e)
	testing.expect(t, a.op == .StarterAction && a.row == int(Starter_Op.Submit))
	if #config(SIG_STARTER_PROBE, false) {_ = screenshot(c, "build/starter-save.png")}
	items := [3]api.Template_Info {
		{
			name = "Keyboard session",
			tempo_milli = 112_000,
			tracks = 4,
			samples = 3,
			effects = 3,
			routes = 2,
			clips = 3,
		},
		{
			name = "Live room",
			tempo_milli = 125_000,
			tracks = 7,
			samples = 5,
			effects = 4,
			routes = 6,
			clips = 6,
		},
		{
			name = "Print returns",
			tempo_milli = 108_000,
			tracks = 6,
			samples = 4,
			effects = 2,
			routes = 2,
			clips = 4,
		},
	}
	st.catalog = new(Starter_Job)
	st.catalog.items = make(
		[]api.Template_Info,
		len(items),
		vm.arena_allocator(&st.catalog.memory),
	)
	copy(st.catalog.items, items[:])
	st.matches = make([]int, len(items))
	starter_page(e, .Browse)
	b = starter_bounds(c, st)
	c.mx, c.my = b.x + 36, b.y + 163
	a = draw(c, e)
	testing.expect(t, a.op == .StarterAction && a.row == int(Starter_Op.Select) && a.delta == 1)
	panel_press(c, e, a, false, false, {})
	testing.expect(t, st.row == 1)
	if #config(
		SIG_STARTER_PROBE,
		false,
	) {_ = draw(c, e); _ = screenshot(c, "build/starter-browse.png")}
	key_event(e, {key = s.K_ESCAPE})
	testing.expect(t, !st.active)
	testing.expect(t, pref.key_info(.FileTemplate).id == "file.new_from_template")
}
