package main

import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import ma "vendor:miniaudio"
import s "vendor:sdl3"
import "vendor:sdl3/ttf"

import "../../src/audio"
import "../../src/model"

@(test)
snapshot_lifetime :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	// The first load can run in a short-lived import request.
	{
		scratch: vm.Arena
		defer vm.arena_destroy(&scratch)
		context.allocator = vm.arena_allocator(&scratch)
		e.current = snapshot_slot(e)
		e.current.revision = 17
	}
	bank := e.slots
	held := snapshot_slot(e)
	held.borrows = 1
	held.revision = 18
	for i in 0 ..< 2 * len(bank) {
		slot := snapshot_slot(e)
		testing.expect(t, slot != held && slot != e.current && e.slots == bank)
		slot.revision = 19 + i
	}
	testing.expect(t, e.current.revision == 17 && held.revision == 18)
	held.borrows = 0
	close_editor(e)
	testing.expect(t, e.slots == nil && e.current == nil)
}

@(test)
handoff :: proc(t: ^testing.T) {
	rt: Playback
	a := audio.Plan {
		rate        = RATE,
		length      = 48000,
		frames      = 48000,
		tempo_milli = 120000,
	}
	b := audio.Plan {
		rate        = RATE,
		length      = 96000,
		frames      = 96000,
		tempo_milli = 60000,
	}
	old := Snapshot {
		plan = &a,
	}
	stale := Snapshot {
		plan = &a,
	}
	newer := Snapshot {
		plan = &b,
	}
	buf: [128][2]f32
	publish(&rt, &old)
	transport_play(&rt)
	process(&rt, buf[:])
	testing.expect(t, rt.cursor.frame == 128 && old.borrows == 1)
	publish(&rt, &stale)
	publish(&rt, &newer)
	testing.expect(t, stale.borrows == 0 && old.borrows == 1 && newer.borrows == 1)
	process(&rt, buf[:17])
	testing.expect(t, old.borrows == 0 && newer.borrows == 1 && rt.cursor.frame == 273)
	transport_stop(&rt)
	process(&rt, buf[:])
	testing.expect(t, rt.frame == 0 && !rt.playing)
}

// The null backend exercises the real callback ABI without accessing hardware.
@(test)
null_device :: proc(t: ^testing.T) {
	rt: Playback
	device: ma.device
	slots: [4]Snapshot
	p := audio.Plan {
		length      = 48000,
		frames      = 48000,
		tempo_milli = 120000,
	}
	transport_play(&rt)
	if !testing.expect(t, start_device(&device, &rt, true) == .SUCCESS) {return}
	defer ma.device_uninit(&device)
	for _ in 0 ..< 10_000 {
		s := vacant(&slots)
		s.plan = &p
		publish(&rt, s)
	}
	for _ in 0 ..< 100 {
		if sync.atomic_load(&rt.frame) > 0 {return}
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, false, "null audio device did not advance")
}

@(test)
grid :: proc(t: ^testing.T) {
	testing.expect_value(
		t,
		fresh_id(
			[]model.Sample{{id = "sample-7"}, {id = "sample-7-1", name = "tone"}},
			"sample",
			6,
		),
		"sample-7-2",
	)
	p := model.Project {
		samples  = []model.Sample{{id = "wood"}},
		patterns = []model.Pattern {
			{
				id = "a",
				length = 2 * model.BAR,
				notes = []model.Note {
					{id = "n", sample = "wood", tick = model.BAR + STEP, key = 54, velocity = 98},
					{
						id = "late",
						sample = "wood",
						tick = model.BAR + STEP + 1,
						key = 55,
						velocity = 92,
					},
				},
			},
		},
		clips    = []model.Clip{{id = "ac", pattern = "a"}},
	}
	g := Grid {
		page   = 1,
		column = 1,
	}
	reindex(&g, &p)
	defer delete(g.rows)
	s := Snapshot {
		project  = &p,
		revision = 17,
	}
	testing.expect(t, note_edit(&g, &s, 0) == `{"op":"note.remove","id":"late","pattern":"a"}`)
	testing.expect(
		t,
		note_edit(&g, &s, 50) ==
		`{"op":"note.update","id":"late","pattern":"a","sample":"wood","tick":4081,"key":55,"velocity":50}`,
	)
	g.column = 2
	testing.expect(
		t,
		note_edit(&g, &s, 0) ==
		`{"op":"note.insert","id":"step-18","pattern":"a","sample":"wood","tick":4320,"key":60,"velocity":108}`,
	)
	for w in 900 ..< 1024 {
		for i in 0 ..< STEPS {
			b := cell(w, i, 0, 38)
			testing.expect(t, inside(b, b.x, b.y) && !inside(b, b.x + b.w, b.y))
			if i + 1 < STEPS {testing.expect(t, b.x + b.w < cell(w, i + 1, 0, 38).x)}
		}
	}
}

@(test)
software_canvas :: proc(t: ^testing.T) {
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO}), string(s.GetError())) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	paint_text_cache_keyed_and_lru(t)
	paint_square_edges_and_hidpi(t)
	density_check(t)
	automation_canvas(t)
	spectrum_draw_sidebar_and_mixer_software(t)
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true), string(s.GetError())) {return}

	paint_font_hinting_and_weights(t, &c)
	p := model.Project {
		name        = "Signal test",
		tempo_milli = 124500,
		samples     = []model.Sample {
			{id = "test", name = "Impulse.wav"},
			{id = "tone", name = "Triangle.wav"},
			{id = "sine", name = "Sine.wav"},
			{id = "noise", name = "Noise.wav"},
		},
		patterns    = []model.Pattern {
			{
				id = "p",
				name = "Test sequence",
				length = model.BAR,
				notes = []model.Note {
					{id = "a", sample = "test", tick = 0, key = 60, velocity = 100},
					{id = "b", sample = "test", tick = STEP * 5 - 13, key = 60, velocity = 86},
					{id = "late", sample = "test", tick = STEP * 5 + 9, key = 64, velocity = 104},
					{id = "c", sample = "test", tick = STEP * 8 - 5, key = 60, velocity = 104},
					{id = "d", sample = "test", tick = STEP * 14, key = 60, velocity = 50},
					{id = "e", sample = "tone", tick = STEP * 3, key = 60, velocity = 60},
					{id = "f", sample = "tone", tick = STEP * 9, key = 60, velocity = 127},
					{id = "g", sample = "noise", tick = STEP * 15, key = 60, velocity = 43},
				},
			},
		},
		tracks      = []model.Track{{id = "ch", name = "Channel A", gain_db = -3}},
		clips       = []model.Clip{{id = "clip", track = "ch", pattern = "p"}},
	}
	e := Editor {
		device  = true,
		current = &Snapshot{project = &p, revision = 24},
	}
	reindex(&e.grid, &p)
	defer delete(e.grid.rows)
	arrange_panels(&c, &e)
	r := e.space.geometry.panel_rects[.Sequencer]
	v := enter_panel(&c, .Sequencer, r, false)
	b := cell(c.w, 5, layout(&c, &e).pad_top + 4, 20)
	leave_panel(&c, v, false)
	c.mx, c.my = r.x + b.x - SIDE + 5, r.y + b.y + 5
	for _ in 0 ..< 2 {
		testing.expect(t, resize_canvas(&c))
		a := draw(&c, &e)
		testing.expect(t, a.op == .Toggle && a.row == 0 && a.col == 5)
		testing.expect_value(t, step_view(&e, 0, 5).count, 2)
		testing.expect_value(t, step_view(&e, 0, 5).offset, 9)
		testing.expect_value(t, step_timing(9), "+9 ticks")
		testing.expect(t, c.text[0] != nil)
	}
	pixels := s.RenderReadPixels(c.renderer, nil)
	if !testing.expect(t, pixels != nil) {return}
	defer s.DestroySurface(pixels)
	testing.expect(t, pixels.w == 1440 && pixels.h == 900)
	if #config(SIG_FRAME_BENCH, false) {
		// Time the software renderer with a moving playhead. Exclude event
		// wait, real audio device, window compositor, and initial glyph cache.
		samples: [1000]i64
		transport_play(&e.rt)
		for i in -20 ..< len(samples) {
			sync.atomic_store(&e.rt.frame, ((i + 20) * 400) % 92000)
			start := time.tick_now()
			free_all(context.temp_allocator)
			if !resize_canvas(&c) {panic("cannot resize benchmark canvas")}
			draw(&c, &e)
			if !s.RenderPresent(c.renderer) {panic("cannot present benchmark frame")}
			if i >= 0 {samples[i] = time.duration_nanoseconds(time.tick_since(start))}
		}
		slice.sort(samples[:])
		fmt.printfln(
			"software 1440x900, 1000 frames (ns) p50 %d p95 %d p99 %d max %d",
			samples[499],
			samples[949],
			samples[989],
			samples[999],
		)
	}
	// Present benchmarks need the window target before the density fixtures.
	verify_measurement(t, &c)
	verify_count_footer(t, &c)
	verify_palette_scroll(t, &c, &e)
	verify_settings(t, &c, &e)
	verify_icons(t, &c)
	click_control_and_record_hit_boxes(t, &c)
	signature_hit_targets(t, &c)
	signature_marks_at_scale(t, &c)
	tempo_hit_targets(t, &c)
	verify_starter(t, &c, &e)
	verify_mixer_outputs(t, &c)
	verify_mixer_scroll(t)
	verify_blocks(t, &c)
	verify_navigation(t, &c)
	verify_clip_wave(t, &c)
	verify_recording_lane(t, &c)
	verify_arrangement_marks(t, &c)
	verify_arrangement_gestures(t, &c)
	if #config(SIG_MARK_BENCH, false) {benchmark_arrangement(t, &c)}
	if #config(SIG_DRAW_PROBE, false) {benchmark_workspace(t, &c)}
}

@(test)
real_session :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	dir, err := os.mkdir_temp("", "sig editor-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(dir)
	file := fmt.aprintf("%s/test input.wav", dir)
	testing.expect(t, os.write_entire_file(file, audio.fixture()) == nil)
	e := Editor {
		root   = fmt.aprintf("%s/session.sigproj", dir),
		device = true,
	}
	e.manifest = fmt.aprintf("%s/project.json", e.root)
	defer close_editor(&e)
	if !testing.expect(
		t,
		request(&e, "new", `{"name":"Editor integration"}`) && refresh(&e, true),
	) {return}
	dispatch(&e, {op = .First})
	if !testing.expect(
		t,
		e.current.revision == 1 && e.grid.track != nil,
		string(e.hint[:e.hint_size]),
	) {return}
	drop(&e, file)
	if !testing.expect(t, len(e.grid.rows) == 1, string(e.hint[:e.hint_size])) {return}
	dispatch(&e, keyboard(&e.grid, {key = s.K_RETURN}))
	if !testing.expect(
		t,
		e.grid.rows[0][0].top != nil && e.current.plan != nil,
		string(e.hint[:e.hint_size]),
	) {return}
	dispatch(&e, {op = .Velocity, delta = 127})
	testing.expect(t, e.grid.rows[0][0].top.velocity == 127)
	dispatch(&e, {op = .Play})
	buffer: [256][2]f32
	process(&e.rt, buffer[:])
	testing.expect(t, buffer[0].x == 0.5 && e.rt.frame == 256)
	dispatch(&e, {op = .Gain, delta = -3})
	process(&e.rt, buffer[:])
	testing.expect(t, e.grid.track.gain_db == -3 && e.rt.frame == 512)
	dispatch(&e, {op = .Tempo, delta = -1})
	testing.expect(t, e.current.project.tempo_milli == 119000)
	dispatch(&e, {op = .Undo})
	testing.expect(t, e.current.project.tempo_milli == 120000)
	dispatch(&e, {op = .Redo})
	testing.expect(t, e.current.project.tempo_milli == 119000)
	old_revision := e.current.revision
	testing.expect(
		t,
		request(
			&e,
			"apply",
			`{"version":1,"commands":[{"op":"project.tempo","tempo_milli":133000}]}`,
		),
	)
	dispatch(&e, {op = .Tempo, delta = 1})
	testing.expect(t, e.error && e.current.revision == old_revision)
	testing.expect(t, refresh(&e, false) && e.current.project.tempo_milli == 133000)
	dispatch(&e, {op = .Export})
	finish_export(&e, true)
	testing.expect(
		t,
		!e.error && strings.contains(string(e.hint[:e.hint_size]), "renders/"),
		string(e.hint[:e.hint_size]),
	)
}
