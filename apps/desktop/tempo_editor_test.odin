package main

import "../../src/model"
import "core:fmt"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

@(test)
tempo_map_editor :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-map-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	root := fmt.tprintf("%s/Clock.sigproj", dir)
	e := Editor {
		root     = root,
		manifest = fmt.tprintf("%s/project.json", root),
	}
	defer close_editor(&e)
	if !testing.expect(t, request(&e, "new", `{"name":"Clock"}`) && refresh(&e, true)) {return}

	// A new point is pinned to the tick captured when the editor opened.
	e.tick = 960
	dispatch(&e, {op = .TempoMap})
	if !testing.expect(t, picker_open(&e) && e.tempo.tick == 960) {return}
	e.tick = 1920
	for key in ([3]s.Keycode{s.K_6, s.K_0, s.K_PERIOD}) {key_event(&e, {key = key})}
	key_event(&e, {key = s.K_RETURN})
	testing.expect(t, e.tempo.open && e.current.revision == 0)
	for key in ([3]s.Keycode{s.K_KP_1, s.K_KP_2, s.K_KP_5}) {key_event(&e, {key = key})}
	testing.expect_value(t, e.tempo.milli, 60125)
	key_event(&e, {key = s.K_KP_ENTER})
	if !testing.expect(
		t,
		!e.tempo.open && e.current.revision == 1 && len(e.current.project.tempo_points) == 1,
	) {return}
	testing.expect(t, model.tempo_at(model.clock(e.current.project), 959) == 120000)
	testing.expect_value(t, active_tempo(&e).tick, 960)
	testing.expect_value(t, tempo_display(&e), 60125)

	// Walk to the first tempo and back. No seek, stale write or history entry.
	dispatch(&e, {op = .TempoMap})
	key_event(&e, {key = s.K_LEFT})
	testing.expect(t, e.tempo.tick == 960 && e.tempo.milli == 60125)
	key_event(&e, {key = s.K_LEFT})
	testing.expect(t, e.tempo.tick == 0 && e.tempo.milli == 120000)
	key_event(&e, {key = s.K_DELETE, mod = s.KMOD_CTRL})
	testing.expect(t, e.tempo.open && e.current.revision == 1)
	key_event(&e, {key = s.K_RIGHT})
	key_event(&e, {key = s.K_RETURN})
	testing.expect(t, e.tick == 1920 && !e.tempo.open && e.current.revision == 1)

	// Drags and delayed wheel packets keep their original segment even
	// while playback crosses the change, just like custom Lua controls.
	c := Canvas {
		w  = 1100,
		h  = 740,
		mx = 525,
		my = 15,
	}
	press(&c, &e, {op = .Tempo}, false, s.KMOD_SHIFT)
	c.my -= 10
	e.tick = 0
	motion(&c, &e)
	testing.expect_value(t, tempo_display(&e), 60625)
	release(&e)
	testing.expect(t, e.current.revision == 2 && e.current.project.tempo_milli == 120000)
	e.tick = 961
	testing.expect_value(t, tempo_display(&e), 60625)
	if !testing.expect(
		t,
		defer_action(&e, {op = .Tempo, delta = -1}) && e.writes.count == 1,
	) {return}
	e.tick = 0
	resume_edits(&e)
	testing.expect_value(t, e.current.revision, 3)
	testing.expect_value(t, e.current.project.tempo_points[0].tempo_milli, 59625)
	testing.expect_value(t, e.current.project.tempo_milli, 120000)
	e.tick = 3388
	press(&c, &e, {op = .Tempo}, false)
	release(&e)
	testing.expect(t, e.tempo.open && e.tempo.tick == 960)
	key_event(&e, {key = s.K_UP})
	key_event(&e, {key = s.K_ESCAPE})
	testing.expect(t, !e.tempo.open && e.current.revision == 3)

	// Moving a marker is one undoable transaction. An occupied tick,
	// including the base, is never overwritten by a drop.
	c.mx = timeline_x(&c, &e, 960)
	c.my = LANES - 4
	marker := Action {
		op    = .TempoMap,
		row   = int(Tempo_Op.Marker),
		grip  = true,
		delta = 960,
	}
	press(&c, &e, marker, false)
	c.mx = timeline_x(&c, &e, 1920)
	motion(&c, &e)
	testing.expect(t, e.drag.value == 1920 && e.current.revision == 3)
	release(&e)
	if !testing.expect(
		t,
		e.current.revision == 4 && e.current.project.tempo_points[0].tick == 1920,
		fmt.tprintf(
			"revision %d, %v  %s",
			e.current.revision,
			e.current.project.tempo_points,
			string(e.hint[:e.hint_size]),
		),
	) {return}
	dispatch(&e, {op = .Undo})
	testing.expect(t, e.current.revision == 5 && e.current.project.tempo_points[0].tick == 960)
	c.mx = timeline_x(&c, &e, 960)
	press(&c, &e, marker, false)
	c.mx = LEFT
	motion(&c, &e)
	release(&e)
	testing.expect(
		t,
		e.error && e.current.revision == 5 && e.current.project.tempo_points[0].tick == 960,
	)
	// A deleted change cannot be resurrected by a waiting notch.
	intent := Edit_Intent {
		action = {op = .Tempo, row = 961, delta = 1},
	}
	tempo_open(&e, 960)
	key_event(&e, {key = s.K_BACKSPACE, mod = s.KMOD_GUI})
	testing.expect(t, e.current.revision == 6 && len(e.current.project.tempo_points) == 0)
	testing.expect(t, !resume_one(&e, intent))
	dispatch(&e, {op = .Undo})
	testing.expect_value(t, e.current.project.tempo_points[0].tempo_milli, 59625)
	tempo_open(&e, 960)
	key_event(&e, {key = s.K_DOWN, mod = s.KMOD_SHIFT})
	testing.expect_value(t, e.tempo.milli, 59525)
	dispatch(&e, {op = .Redo})
	key_event(&e, {key = s.K_RETURN})
	testing.expect(t, !e.tempo.open && e.error && len(e.current.project.tempo_points) == 0)
}

@(test)
tempo_tap_intervals :: proc(t: ^testing.T) {
	e := Editor {
		tempo = {open = true, milli = 90000},
	}
	tap := Action {
		op  = .TempoMap,
		row = int(Tempo_Op.Tap),
	}
	tempo_press(&e, tap, false, 1_000_000_000)
	tempo_press(&e, tap, false, 1_010_000_000)
	testing.expect(t, e.tempo.milli == 90000 && e.tempo.count == 1)
	for i in 1 ..= 8 {
		tempo_key(&e, {key = s.K_T, timestamp = 1_000_000_000 + u64(i) * 500_000_000})
		testing.expect_value(t, e.tempo.milli, 120000)
	}
	tempo_key(&e, {key = s.K_T, timestamp = 5_150_000_000, repeat = true})
	testing.expect_value(t, e.tempo.milli, 120000)
	tempo_press(&e, tap, false, 5_450_000_000)
	testing.expect_value(t, e.tempo.milli, 123077)
	tempo_press(&e, tap, false, 9_000_000_000)
	testing.expect_value(t, e.tempo.count, 1)
	tempo_press(&e, tap, false, 12_000_000_000)
	testing.expect_value(t, e.tempo.milli, 20000)
	tempo_key(&e, {key = s.K_2})
	testing.expect(t, e.tempo.count == 0 && e.tempo.typing)
}

tempo_hit_targets :: proc(t: ^testing.T, c: ^Canvas) {
	p := model.Project {
		name         = "Pulse",
		tempo_milli  = 128000,
		meter        = {7, 8},
		tempo_points = {{960, 135750, 0}, {3840, 110000, 0}, {6720, 96000, 0}},
		tracks       = {{id = "one", name = "Piano"}, {id = "two", name = "Bass"}},
	}
	if !testing.expect(t, model.index_tempos(model.clock(&p))) {return}
	e := Editor {
		current = &Snapshot{project = &p},
	}
	reindex(&e.grid, &p)
	defer delete(e.grid.rows)
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
		arrange_panels(c, &e)
		b := tempo_box()
		c.mx, c.my = b.x + b.w - 12, b.y + b.h / 2
		e.tick = 3850
		a: Action
		header(c, &e, &a)
		if !testing.expect(t, a.op == .TempoMap) {return}
		panel_press(c, &e, a, false, false, {})
		testing.expect(t, e.tempo.open && e.tempo.tick == 3850)
		f := tempo_box_edit(c)
		c.mx, c.my = f.x + 26, f.y + 50
		tempo_draw(c, &e, &a)
		panel_press(c, &e, a, false, false, {})
		testing.expect(t, e.tempo.tick == 3840 && e.tempo.milli == 110000)
		c.mx, c.my = f.x + 281, f.y + 98
		tempo_draw(c, &e, &a)
		panel_press(c, &e, a, false, false, {})
		testing.expect(t, e.tempo.milli == 111000 && e.current.revision == 0)
		c.mx, c.my = 8, HEADER + 1
		draw(c, &e)
		when #config(SIG_TEMPO_SNAPSHOT, "") != "" {
			testing.expect(
				t,
				screenshot(c, fmt.tprintf("%s-%d.png", #config(SIG_TEMPO_SNAPSHOT, ""), scale)),
			)
		}
		tempo_draw(c, &e, &a)
		panel_press(c, &e, a, false, false, {})
		testing.expect(t, !e.tempo.open)
		c.mx, c.my = timeline_x(c, &e, 960), LANES - 3
		a = {
			op = .Ruler,
		}
		conductor_marks(c, &e, 0, 6720, &a)
		testing.expect(t, a.op == .TempoMap && a.delta == 960)
		press(c, &e, a, false)
		release(&e)
		testing.expect(t, e.tempo.open && e.tempo.tick == 960)
		key_event(&e, {key = s.K_ESCAPE})
		c.my = LANES - 15
		a = {
			op = .Ruler,
		}
		conductor_marks(c, &e, 0, 6720, &a)
		testing.expect(t, a.op == .Ruler)
		press(c, &e, a, true, s.KMOD_SHIFT)
		testing.expect(t, e.tempo.open && e.tempo.tick == 960)
		key_event(&e, {key = s.K_ESCAPE})
	}
	testing.expect(t, configure_snapshot(c, 1060, 680, 1))
}
