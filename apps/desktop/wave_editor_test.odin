package main

import "../../src/audio"
import "../../src/model"
import ws "../../src/workspace"
import le "core:encoding/endian"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import s "vendor:sdl3"
import "vendor:sdl3/ttf"

@(test)
wave_editor_gestures :: proc(t: ^testing.T) {
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO}), string(s.GetError())) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true)) {return}
	for scale in 1 ..= 2 {wave_desk(t, &c, scale)}
}

@(private = "file")
wave_desk :: proc(t: ^testing.T, c: ^Canvas, scale: int) {
	if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
	dir, err := os.mkdir_temp("", "sig-wave-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e := new(Editor)
	defer free(e)
	e.root = fmt.tprintf("%s/Harbor.sigproj", dir)
	e.manifest = fmt.tprintf("%s/project.json", e.root)
	defer close_editor(e)
	if !testing.expect(t, request(e, "new", `{"name":"Harbor"}`)) {return}
	// Distinct synthetic channels. The 44.1 kHz clock forces non-integer transport conversion.
	RATE_IN :: 44100
	N :: RATE_IN * 8
	buf := make([]byte, 44 + N * 4)
	defer delete(buf)
	h := audio.header(RATE_IN, 2, N)
	copy(buf, h[:])
	for i in 0 ..< N {
		for k in 0 ..< 2 {
			at := i + k * 1991
			j := at / 11025
			v := abs((at * (317 + 103 * k)) % 32000 - 16000) - 8000
			amp := (10 + j * 43 % 21) * (12100 - at % 11025)
			le.unchecked_put_u16le(buf[44 + i * 4 + k * 2:], u16(v * amp / 123000))
		}
	}
	path := fmt.tprintf("%s/drift.wav", dir)
	if !testing.expect(t, os.write_entire_file(path, buf) == nil) {return}
	args := encode(struct {
		path, id, name:    string,
		expected_revision: int,
	}{path, "drift", "The breakwater", 0})
	if !testing.expect(t, request(e, "audio_import", args) && refresh(e, true)) {return}
	initial_timeline(e)
	use_layout(e, ws.preset(.Studio))
	c.mx, c.my, c.wheel = -1, -1, {}
	draw(c, e)
	if !testing.expect(t, wave_active(e) && e.nav.wave.window.span == N) {return}
	r := e.space.geometry.panel_rects[.Sequencer]
	x, y := r.x + WAVE_LEFT, r.y + TABS + 26
	width := r.w - WAVE_LEFT - WAVE_RIGHT
	rev := e.current.revision
	e.writes.enabled = true
	key_event(e, {key = s.K_RETURN})
	testing.expect(t, !edit_busy(e))
	// A pinch keeps its original source frame while the pointer moves.
	c.mx, c.my = x + width / 4, y + 33
	navigation_pinch(c, e, {type = .PINCH_BEGIN})
	c.mx += 100
	navigation_pinch(c, e, {type = .PINCH_UPDATE, scale = 4})
	navigation_pinch(c, e, {type = .PINCH_END})
	if !testing.expect(
		t,
		abs(time_at(e.nav.wave.window, width / 4, width) - f64(N * (width / 4)) / f64(width)) <
		0.00001,
	) {return}
	draw(c, e)
	// Native coast stays in this panel. New touch takes the painted
	// window back before an unpainted momentum packet can move it.
	ev := s.MouseWheelEvent {
		mouse_x   = f32(c.mx),
		mouse_y   = f32(c.my),
		x         = 0.125,
		integer_y = SCROLL_BEGAN,
	}
	start := e.nav.wave.window
	navigation_wheel(c, e, ev, {}, .Contact)
	moved := e.nav.wave.window
	testing.expect(t, moved.first > start.first)
	draw(c, e)
	song := timeline_window(e)
	tail := ev
	tail.mouse_y = 140
	tail.y = 0.9 // momentum remains horizontal despite diagonal jitter
	navigation_wheel(c, e, tail, {}, .Momentum)
	testing.expect(t, e.nav.wave.window.first > moved.first && timeline_window(e) == song)
	ev.x = 0
	navigation_wheel(c, e, ev, {}, .Contact)
	testing.expect_value(t, e.nav.wave.window, moved)
	c.wheel = {}
	// A press before the next draw discards an unpresented pan.
	ev.x = 0.5
	navigation_wheel(c, e, ev, {}, .Contact)
	c.pressed = true
	draw(c, e)
	c.pressed = false
	c.wheel = {}
	testing.expect_value(t, e.nav.wave.window, moved)
	wave_action(e, .Fit)
	c.mx, c.my = x + width / 2, y + 44
	hit := draw(c, e)
	if !testing.expect(t, hit.op == .Seek && hit.seek == .Waveform) {return}
	panel_press(c, e, hit, false, false, {})
	testing.expect_value(t, e.drag.scrub.frame, 4 * RATE)
	key_event(e, {key = s.K_ESCAPE})
	testing.expect_value(t, e.current.revision, rev)
	drag :: proc(
		t: ^testing.T,
		c: ^Canvas,
		e: ^Editor,
		x, y, dx: int,
		edge: Audio_Edge,
		mod: s.Keymod,
	) {
		c.mx, c.my = x, y
		a := draw(c, e)
		if !testing.expectf(t, a.op == .WaveEditor && a.audio_edge == edge, "got %v", a) {return}
		panel_press(c, e, a, false, false, mod)
		c.mx += dx
		panel_motion(c, e)
		testing.expect(t, !edit_busy(e) && e.drag.moved)
	}
	drag(t, c, e, x, y + 48, 1, .TrimStart, TEST_PRIMARY)
	testing.expect_value(t, e.drag.clip.audio.value, 1)
	key_event(e, {key = s.K_ESCAPE})
	release(e)
	testing.expect(t, !edit_busy(e) && e.current.revision == rev)
	drag(t, c, e, x, y + 48, width / 4, .TrimStart, {})
	cut := e.drag.clip.audio.value
	release(e)
	if !testing.expect(
		t,
		wait_edits(e) && e.current.revision == rev + 1 && selected_audio(e).start_frame == cut,
	) {return}
	testing.expect_value(t, e.nav.wave.window.span, f64(N))
	testing.expect_value(t, recording_ms(N - cut, RATE_IN), 6005)
	drag(t, c, e, x + width / 4, y + 5, width / 8, .FadeIn, {})
	fade := e.drag.clip.audio.value
	release(e)
	if !testing.expect(
		t,
		wait_edits(e) && e.current.revision == rev + 2 && selected_audio(e).fade_in == fade,
	) {return}
	c.mx, c.my = -1, -1
	draw(c, e)
	when #config(SIG_WAVE_QA, false) {
		testing.expect(t, screenshot(c, fmt.tprintf("build/source-%d.png", scale)))
		wave_navigate(e, 0.5, 8192, 0)
		draw(c, e)
		testing.expect(t, screenshot(c, fmt.tprintf("build/samples-%d.png", scale)))
		wave_action(e, .Fit)
	}
	wave_narrow(t, c, e, scale)
	if #config(SIG_FRAME_BENCH, false) {wave_bench(c, e, scale)}
	key_event(e, {key = s.K_Z, mod = TEST_PRIMARY})
	if !testing.expect(
		t,
		wait_edits(e) && selected_audio(e).fade_in == 0 && selected_audio(e).start_frame == cut,
	) {return}
	// Explicit Step mode survives other tabs, project revisions and selection.
	key_event(e, {key = s.K_1})
	testing.expect(t, !wave_active(e))
	if !testing.expect(t, refresh(e, true) && !wave_active(e)) {return}
	key_event(e, {key = s.K_3})
	testing.expect_value(t, e.view, View.Mixer)
	key_event(e, {key = s.K_2})
	testing.expect_value(t, e.view, View.Roll)
	key_event(e, {key = s.K_1})
	select_clip(e, 0)
	c.mx, c.my = r.x + 32, r.y + TABS + 14
	button := draw(c, e)
	if !testing.expect(t, button.op == .WaveEditor && button.delta == int(Wave_Op.Wave)) {return}
	panel_press(c, e, button, false, false, {})
	release(e)
	testing.expect(t, wave_active(e))
	wave_action(e, .Fit)
	draw(c, e)
	drag(t, c, e, x + width, y + 33, -1, .TrimEnd, TEST_PRIMARY)
	testing.expect_value(t, e.drag.clip.audio.value, N - 1)
	if !testing.expect(t, refresh(e, true)) {return}
	release(e)
	testing.expect(
		t,
		e.drag.action.op == .None && !edit_busy(e) && selected_audio(e).end_frame == N,
	)
}

@(private = "file")
wave_narrow :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor, scale: int) {
	g := ws.Group_Rect {
		active    = .Sequencer,
		rect      = {0, 0, 430, 225},
		tab_count = 3,
	}
	g.tabs[0], g.tabs[1], g.tabs[2] = .Sequencer, .Roll, .Mixer
	// Retain both zoom controls, Fit and a route back to the step grid.
	for op, i in ([4]Wave_Op{.Out, .In, .Fit, .Steps}) {
		wave_action(e, .Fit)
		c.mx, c.my = g.rect.w - 168 + i * 30, g.rect.h - 18
		if op == .Steps {c.mx = g.rect.w - 41}
		v := enter_panel(c, .Sequencer, g.rect, true)
		c.tab_end = 3 * panel_tab(&g, 0).w
		hit: Action
		fill(c, {SIDE, 0, g.rect.w, g.rect.h}, c.theme.panel)
		detail(c, e, layout(c, e), &hit)
		leave_panel(c, v, true)
		draw_tabs(c, e, &g, &hit)
		testing.expectf(t, hit.op == .WaveEditor && hit.delta == int(op), "%v -> %v", op, hit)
	}
	if #config(SIG_WAVE_QA, false) {
		crop := s.Rect{0, 0, i32(g.rect.w * scale), i32(g.rect.h * scale)}
		pixels := s.RenderReadPixels(c.renderer, &crop)
		if !testing.expect(t, pixels != nil) {return}
		defer s.DestroySurface(pixels)
		path := fmt.tprintf("build/narrow-%d.png", scale)
		if _, err := os.lstat(path, context.temp_allocator);
		   err !=
		   nil {testing.expect(t, s.SavePNG(pixels, strings.clone_to_cstring(path, context.temp_allocator)))}
	}
	c.mx, c.my = -1, -1
}

@(private = "file")
wave_bench :: proc(c: ^Canvas, e: ^Editor, scale: int) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.temp_allocator = vm.arena_allocator(&scratch)
	r := e.space.geometry.panel_rects[.Sequencer]
	for zoom in ([3]int{2, 16, 8192}) {
		wave_action(e, .Fit)
		wave_navigate(e, 0.5, f64(zoom), 0)
		samples: [120]i64
		ev := s.MouseWheelEvent {
			mouse_x = f32(r.x + 140),
			mouse_y = f32(r.y + 109),
		}
		for i in -20 ..< len(samples) {
			free_all(context.temp_allocator)
			j := (i + 20) % 60
			ev.x = 0.45 if j < 30 else -0.45
			ev.integer_y = SCROLL_BEGAN if j % 30 == 0 else SCROLL_CHANGED
			started := time.tick_now()
			navigation_wheel(c, e, ev, {}, .Contact)
			draw(c, e)
			s.FlushRenderer(c.renderer)
			if i >= 0 {samples[i] = time.duration_nanoseconds(time.tick_since(started))}
		}
		percentiles(fmt.tprintf("Wave scroll 1060x680 @%dx zoom %d", scale, zoom), samples[:])
	}
	c.wheel = {}
}

@(test)
wave_editor_step_boundary :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	p := model.Project {
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "channel"}},
		clips       = []model.Clip{{"c", "channel", "p", 0, false}},
		patterns    = []model.Pattern {
			{id = "p", length = model.BAR, notes = []model.Note{{"n", "loop", 0, 60, 127, 0, ""}}},
		},
		samples     = []model.Sample{{id = "loop"}},
	}
	slot := Snapshot {
		project = &p,
	}
	e.current = &slot
	w := Clip_Wave {
		frames = RATE * 2,
		rate   = RATE,
	}
	e.clip_waves[0] = &w
	reindex(&e.grid, &p)
	defer delete(e.grid.rows)
	testing.expect(t, selected_audio(e).rate > 0 && !wave_active(e))
	e.recording_view = true
	testing.expect(t, wave_active(e))
	e.wave_steps = true
	testing.expect(t, !wave_active(e))
}
