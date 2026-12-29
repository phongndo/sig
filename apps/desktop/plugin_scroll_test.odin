package main

import "../../src/api"
import "../../src/audio"
import "../../src/model"
import bridge "../../src/monitor"
import "../../src/plugins"
import "core:os"
import "core:testing"
import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

@(test)
modal_lists :: proc(t: ^testing.T) {
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO}), string(s.GetError())) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true)) {return}
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(&c, 1060, 680, scale)) {return}
		modal_plugin_rows(t, &c)
		modal_template_rows(t, &c)
	}
}

@(private)
modal_plugin_rows :: proc(t: ^testing.T, c: ^Canvas) {
	// Stand-in for a live session. A wheel or thumb gesture must never
	// stop the child, select a file or send a plug-in parameter change.
	page := new(bridge.Page)
	defer free(page)
	monitor := Monitor_Job {
		region = {page = page},
	}
	items: [30]plugins.Descriptor
	params: [30]Plugin_Parameter
	values: [30]f64
	files, controls: [30]int
	for &item, i in items {
		item.name = "A very long instrument plug-in name for clipping"
		item.path = "other.clap"
		params[i] = {
			name     = "A long control title needing extra clipping",
			max      = 1,
			writable = true,
		}
		files[i], controls[i] = i, i
	}
	items[0].path = "one.clap"
	catalog := Plugin_Job {
		catalog = {items = items[:]},
	}
	inspected := Plugin_Job {
		path = items[0].path,
		reply = {parameters = params[:], has_note_input = true},
	}
	e := Editor {
		current = &Snapshot{project = &model.Project{}},
		plugin = {
			active = true,
			controls = true,
			catalog = &catalog,
			page = &inspected,
			files = {count = len(files), matches = files[:]},
			params = {count = len(controls), matches = controls[:]},
			values = values[:],
		},
		monitor = {job = &monitor, source = &inspected},
	}
	b := &e.plugin
	panel := plugin_panel(c)
	a: Action
	for side in ([]bool{false, true}) {
		r := plugin_rows(panel, b, side)
		wheel := s.MouseWheelEvent {
			mouse_x = f32(r.view.x + 24),
			mouse_y = f32(r.view.y - 1),
			y       = -0.5,
		}
		navigation_wheel(c, &e, wheel, {})
		testing.expect(t, r.v.offset == 0)
		wheel.mouse_y += 3
		navigation_wheel(c, &e, wheel, {})
		testing.expect(t, r.v.offset > 0 && r.v.offset < f64(r.step))
		plugin_draw(c, &e, &a)
		testing.expect(t, a == plugin_action(.Param if side else .Select, 0))
		testing.expect(t, !s.RenderViewportSet(c.renderer) && !s.RenderClipEnabled(c.renderer))
		bar := rows_bar(r)
		c.mx, c.my, c.pressed = bar.thumb.x + 2, bar.thumb.y + 2, true
		plugin_draw(c, &e, &a)
		testing.expect(t, a.op == .None)
		panel_press(c, &e, a, false, true, {})
		testing.expect(t, r.v.dragging)
		c.mx, c.my, c.pressed = 0, c.h, false
		panel_motion(c, &e)
		testing.expect(t, !r.v.dragging && r.v.offset == f64(rows_limit(r)))
		testing.expect(t, b.controls && b.files.row == 0 && b.params.row == 0 && plugin_ready(b))
		testing.expect(
			t,
			b.worker == nil && b.parameter_serial == 0 && !page.stop && page.note_epoch == 0,
		)
	}
	plugin_draw(c, &e, &a)
	plugin_key(&e, {key = s.K_DOWN})
	testing.expect(
		t,
		b.params.row == len(params) - PLUGIN_CONTROLS && b.parameter_serial == 0 && !page.stop,
	)
	// The visible thumb/value on a partial row must resolve to the same
	// parameter and stay put during a horizontal slider drag.
	plugin_key(&e, {key = s.K_HOME})
	plugin_draw(c, &e, &a)
	r := plugin_rows(panel, b, true)
	c.mx, c.my = plugin_track(c, 0).x, r.view.y + 2
	plugin_scroll(c, &e, -1, -0.25)
	c.my = r.view.y + r.step - 2
	c.mx += plugin_track(c, 0).w - 1
	// Pressing before the wheel packet is painted still addresses slider 0.
	c.pressed = true
	plugin_draw(c, &e, &a)
	testing.expect(t, a == plugin_action(.Slider, 0) && r.v.offset == 0)
	c.pressed = false
	plugin_scroll(c, &e, -1, -0.25)
	plugin_draw(c, &e, &a)
	c.pressed = true
	plugin_draw(c, &e, &a)
	if testing.expect(t, a == plugin_action(.Slider, 1)) {
		offset := r.v.offset
		panel_press(c, &e, a, false, false, {})
		testing.expect(t, b.dragging && values[0] == 0 && values[1] == 1 && b.params.row == 1)
		c.pressed = false
		panel_motion(c, &e)
		testing.expect(t, !b.dragging && r.v.offset == offset)
	}
	plugin_key(&e, {key = s.K_END})
	plugin_draw(c, &e, &a)
	testing.expect(t, b.params.row == 29 && b.params.first == 21 && !lists_animating(&e))
	b.number.active = true
	offset := r.v.offset
	plugin_scroll(c, &e, 1, 0.5)
	testing.expect(t, r.v.offset == offset && b.number.active && !page.stop)

	// The ninth visible parameter, long labels and maximum timing readouts
	// must leave fixed hit targets for an effect on a mixer channel.
	e.monitor = {}
	e.device = true
	e.current.project.tracks = []model.Track {
		{id = "bus", name = "Parallel drum return with an unusually long name and cymbals"},
	}
	e.current.plan = &audio.Plan{length = RATE}
	e.current.plan.source_audible[0] = true
	b.number = {}
	b.track, b.track_count = mix_id("bus"), 1
	inspected.reply.has_audio_input, inspected.reply.has_note_input = true, false
	inspected.reply.name = "Stereo dynamics"
	plugin_key(&e, {key = s.K_5, mod = s.KMOD_CTRL})
	testing.expect(t, b.input == .Track)
	b.staged = &Plugin_Job {
		reply = {
			rendered_frames = PLUGIN_SAMPLE_FRAMES,
			latency_frames = RATE * 10,
			tail_frames = RATE * 10,
			tail_capped = true,
		},
	}
	notice(
		&b.status,
		"4194293 clipped  ·  renders/parallel-drum-return-r2147483647-1893274589193876543.wav",
		true,
	)
	for expect, i in ([3]Plugin_Cmd{.Print, .Preview, .Add}) {
		c.mx = panel.x + (650 if i == 1 else 740)
		c.my = panel.y + (457 if i == 0 else 513)
		plugin_draw(c, &e, &a)
		testing.expect(t, a == plugin_action(expect) && b.params.first == 21)
	}
	if path := os.get_env("SIG_PLUGIN_TRACK_DENSE_SNAPSHOT", context.temp_allocator);
	   path != "" && c.scale == 1 {
		testing.expect(t, screenshot(c, path))
	}
	b.scope = .InMix
	notice(
		&b.status,
		"4194293 clipped  ·  renders/mix-parallel-drum-ret-r2147483647-1893274589193876543.wav",
		true,
	)
	b.staged.reply.in_mix = true
	b.staged.reply.mix_latency_frames = audio.MAX_COMPENSATION_FRAMES
	b.staged.reply.mix_tail_frames = 2_000_000
	c.mx, c.my = panel.x + 760, panel.y + 513
	plugin_draw(c, &e, &a)
	testing.expect(t, a == plugin_action(.Listen) && b.params.first == 21)
	if path := os.get_env("SIG_PLUGIN_MIX_DENSE_SNAPSHOT", context.temp_allocator);
	   path != "" && c.scale == 2 {
		testing.expect(t, screenshot(c, path))
	}
	b.staged = nil
	plugin_listen_controls(t, c, &e, page)
}

@(private)
modal_template_rows :: proc(t: ^testing.T, c: ^Canvas) {
	templates: [20]api.Template_Info
	matches: [20]int
	for &item, i in templates {
		item.name = "A very long template name that needs clipping"
		matches[i] = i
	}
	catalog := Starter_Job {
		items = templates[:],
	}
	e := Editor {
		current = &Snapshot{project = &model.Project{}},
		starter = {
			active = true,
			mode = .Browse,
			catalog = &catalog,
			count = len(matches),
			matches = matches[:],
		},
	}
	st := &e.starter
	r := starter_pointer_rows(c, st)
	c.mx, c.my = r.view.x + 18, r.view.y + 31
	panel_scroll(c, &e, -1, -0.5)
	a: Action
	starter_draw(c, &e, &a)
	testing.expect(t, st.row == 0 && a.op == .StarterAction && a.delta == 1)
	panel_press(c, &e, a, false, false, {})
	testing.expect(t, st.row == 1 && r.v.offset > 0)
	bar := rows_bar(r)
	c.mx, c.my, c.pressed = bar.thumb.x + 1, bar.thumb.y + 1, true
	starter_draw(c, &e, &a)
	testing.expect(t, a.op == .None)
	panel_press(c, &e, a, false, true, {})
	c.my, c.pressed = c.h, false
	panel_motion(c, &e)
	testing.expect(t, st.first == 12 && st.row == 1 && !st.choosing && st.job == nil)
	starter_draw(c, &e, &a)
	starter_key(&e, {key = s.K_DOWN})
	testing.expect(t, st.row == 12 && st.first == 12 && !st.choosing && st.job == nil)
	starter_key(&e, {key = s.K_HOME})
	starter_draw(c, &e, &a)
	testing.expect(t, st.first == 0 && st.row == 0 && !lists_animating(&e))
	st.choosing = true
	c.my = r.view.y + 1
	panel_scroll(c, &e, -1, -0.5)
	testing.expect(t, r.v.offset == 0)
}
