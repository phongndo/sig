package main

import "../../src/model"
import "core:fmt"
import "core:os"
import "core:testing"
import s "vendor:sdl3"
import "vendor:sdl3/ttf"

@(private = "file")
row_fixture :: proc(e: ^Editor) {
	p := new(model.Project, context.temp_allocator)
	p.tempo_milli = 120000
	p.tracks = make([]model.Track, 6, context.temp_allocator)
	for &track, i in p.tracks {track.id = fmt.tprint(i)}
	p.tracks[0].name = "A very long first channel to test nested clipping"
	p.samples = make([]model.Sample, 1, context.temp_allocator)
	p.samples[0].id = "hat"
	p.patterns = make([]model.Pattern, 1, context.temp_allocator)
	p.patterns[0] = {
		id     = "p",
		name   = "A pattern with a long caption",
		length = model.BAR,
		notes  = make([]model.Note, 2, context.temp_allocator),
	}
	p.patterns[0].notes[0] = {
		sample   = "hat",
		key      = 68,
		velocity = 100,
	}
	p.patterns[0].notes[1] = {
		sample   = "hat",
		key      = 52,
		velocity = 80,
	}
	p.clips = make([]model.Clip, 2, context.temp_allocator)
	p.clips[0] = {
		id      = "start",
		pattern = "p",
		track   = "0",
	}
	p.clips[1] = {
		id      = "end",
		pattern = "p",
		track   = "3",
	}
	e.current = &e.slots[0]
	e.current.project, e.current.revision = p, 17
	e.base, e.bars, e.view = 53, 8, .Roll
	reindex(&e.grid, p)
	g := &e.space.geometry
	g.group_count = 2
	g.groups[0].active, g.groups[0].rect = .Arrangement, {20, 40, 790, 199}
	g.groups[1].active, g.groups[1].rect = .Roll, {20, 244, 790, 396}
	for group in g.groups[:2] {
		g.visible[group.active] = true
		g.panel_rects[group.active] = group.rect
	}
}

@(test)
navigation_row_motion :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	row_fixture(e)
	defer delete(e.grid.rows)
	c := Canvas {
		w = 1060,
		h = 680,
	}
	ev := s.MouseWheelEvent {
		mouse_x   = 440,
		mouse_y   = 180,
		y         = -0.125,
		integer_y = SCROLL_BEGAN,
	}
	navigation_wheel(&c, e, ev, {}, .Contact)
	axis := &e.nav.tracks
	testing.expect_value(t, axis.motion.offset, 1.25)
	ev.integer_y, ev.mouse_y = SCROLL_CHANGED, 410
	for _ in 0 ..< 7 {navigation_wheel(&c, e, ev, {}, .Momentum)}
	testing.expect(t, axis.motion.offset == 10 && !lists_animating(e) && e.nav.keys.step == 0)
	dispatch(e, {op = .TrackPage, delta = 1})
	testing.expect_value(t, axis.motion.offset, 54.0)
	dispatch(e, {op = .TrackPage, delta = -1})
	testing.expect_value(t, axis.motion.offset, 10.0)
	// Row three is partially visible. Reveal only the remaining 27 points.
	dispatch(e, {op = .Clip, delta = 1})
	testing.expect_value(t, axis.motion.offset, 37.0)
	dispatch(e, {op = .Clip, delta = -1})
	testing.expect_value(t, axis.motion.offset, 0.0)
	// A detent uses the same eased motion as lists. A press after a
	// second packet freezes the frame the user saw, before hit testing.
	wheel_rows(e, .Arrangement, -1, 100, false)
	testing.expect(t, axis.motion.goal == 44 && lists_animating(e))
	advance_rows(&c, e, axis, 130)
	painted := axis.motion.offset
	wheel_rows(e, .Arrangement, -1, 142, false)
	testing.expect(t, axis.motion.goal == 88 && axis.motion.offset > painted)
	c.pressed = true
	advance_rows(&c, e, axis)
	testing.expect(t, axis.motion.offset == painted && !lists_animating(e))
	// A precise packet coalesced with a press must not shift the hit either.
	c.pressed = false
	wheel_rows(e, .Arrangement, -0.65, 146, true)
	c.pressed = true
	advance_rows(&c, e, axis, 147)
	testing.expect_value(t, axis.motion.offset, painted)
	c.pressed = false
	wheel_rows(e, .Arrangement, -2, 150, false)
	advance_rows(&c, e, axis, 400)
	testing.expect(t, axis.motion.offset == painted + 88 && !lists_animating(e))
	// Crossing a row threshold while resizing should expose more content
	// at the bottom without a change of lane height or a jump at the top.
	for h in 128 ..= 145 {
		track_rows(e, arrangement_layout(e, LANES + h))
		testing.expect(t, axis.step == 44 && axis.motion.offset == painted + 88)
	}
	wheel_rows(e, .Arrangement, -500, 401, true)
	testing.expect_value(t, axis.motion.offset, f64(axis.limit))
	wheel_rows(e, .Arrangement, 0.025, 402, true)
	testing.expect_value(t, axis.motion.offset, f64(axis.limit) - 0.25)
	testing.expect(t, e.current.revision == 17 && !transport_running(&e.rt))
}

@(test)
navigation_pitch_motion :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	row_fixture(e)
	defer delete(e.grid.rows)
	l := detail_layout(e, 396, .Roll)
	axis := pitch_rows(e, l)
	before := axis.motion.offset
	wheel_rows(e, .Roll, -0.75, 5, true)
	testing.expect_value(t, axis.motion.offset, before + 7.5)
	dispatch(e, {op = .Octave, delta = 12})
	testing.expect_value(t, axis.motion.offset, before + 7.5 - f64(12 * axis.step))
	dispatch(e, {op = .Octave, delta = -12})
	position := axis.motion.offset / f64(axis.step)
	for h in 330 ..= 465 {
		pitch_rows(e, detail_layout(e, h, .Roll))
		testing.expect(t, abs(axis.motion.offset / f64(axis.step) - position) < 1e-8)
	}
	pitch_rows(e, l)
	// Keyboard motion should reveal the entire partially clipped pitch.
	show_cursor(e, 0, 67)
	testing.expect(t, abs(axis.motion.offset - before - 7.5) < 1e-8)
	roll_key(e, {key = s.K_UP})
	testing.expect(t, e.roll.pitch == 68 && axis.motion.offset == before)
	show_cursor(e, 0, 52)
	testing.expect_value(t, axis.motion.offset, f64((128 - 52) * axis.step - axis.span))
	for key in ([4]int{0, 127, 1, 126}) {
		show_cursor(e, 0, key)
		rows := row_window(axis, l.pad_top, 128)
		y := row_y(rows, 127 - key)
		testing.expect(t, y >= l.pad_top && y + axis.step <= l.velocity)
	}
	testing.expect(t, e.current.revision == 17 && e.first_track == 0)
}

@(test)
navigation_row_handoff :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-rows-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e := new(Editor)
	defer free(e)
	row_fixture(e)
	defer delete(e.grid.rows)
	e.root = dir
	e.manifest = fmt.tprintf("%s/project.json", dir)
	if !testing.expect(
		t,
		os.write_entire_file(e.manifest, "{}") == nil &&
		os.write_entire_file(fmt.tprintf("%s/reload", dir), "go") == nil,
	) {return}
	info, why := os.lstat(e.manifest, context.temp_allocator)
	if !testing.expect(t, why == nil) {return}
	e.inode, e.modified = info.inode, info.modification_time
	wheel_rows(e, .Arrangement, -5.125, 1, true)
	wheel_rows(e, .Roll, 1.25, 2, true)
	a, k := e.nav.tracks.motion.offset, e.nav.keys.motion.offset
	if !testing.expect(t, watch_save(e, dir, "2")) {return}
	e.nav, e.base, e.first_track = {}, 0, 0
	if !testing.expect(t, watch_read(e, dir)) {return}
	track_rows(e, arrangement_layout(e, HEADER + 199))
	pitch_rows(e, detail_layout(e, 396, .Roll))
	testing.expect(
		t,
		abs(e.nav.tracks.motion.offset - a) < 1e-6 &&
		abs(e.nav.keys.motion.offset - k) < 1e-6 &&
		!lists_animating(e),
	)
}

@(test)
navigation_clipped_rows :: proc(t: ^testing.T) {
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO}), string(s.GetError())) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true)) {return}
	e := new(Editor)
	defer free(e)
	row_fixture(e)
	defer delete(e.grid.rows)
	wheel_rows(e, .Arrangement, -1.2, 1, true)
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(&c, 1060, 680, scale)) {return}
		// Partial rows sit directly against the ruler. Hit-testing at
		// either boundary must identify the same row as the clipped image.
		a: Action
		r := e.space.geometry.panel_rects[.Arrangement]
		saved := enter_panel(&c, .Arrangement, r, true)
		l := layout(&c, e)
		c.mx, c.my = LEFT + 20, LANES - 3
		arrangement(&c, e, l, &a)
		testing.expect(t, a.op == .Ruler && c.oy == HEADER)
		c.my = LANES + 1
		arrangement(&c, e, l, &a)
		testing.expect(t, a.op == .Move && a.row == 0)
		press(&c, e, a, false)
		c.my = l.split - 2
		motion(&c, e)
		testing.expect(t, e.drag.row == 3)
		arrangement(&c, e, l, &a)
		testing.expect(t, a.op == .Move && a.row == 3)
		cancel_drag(e)
		c.mx += 220
		press(&c, e, {op = .Seek}, false, s.KMOD_SHIFT)
		testing.expect(t, e.drag.clip.mode == .Draw && e.drag.row == 3)
		cancel_drag(e)
		leave_panel(&c, saved, true)
		if surf := s.RenderReadPixels(c.renderer, nil); testing.expect(t, surf != nil) {
			defer s.DestroySurface(surf)
			y := i32((r.y + LANES - HEADER) * scale)
			x := i32((r.x + GUTTER + 9) * scale)
			testing.expect(t, pixel_matches(surf, x, y - 1, c.theme.panel))
			testing.expect(t, !pixel_matches(surf, x, y, c.theme.panel))
			testing.expect(t, pixel_matches(surf, x, i32((r.y + r.h) * scale), 0))
		}

		if scale == 1 {wheel_rows(e, .Roll, -0.7, 2, true)}
		r = e.space.geometry.panel_rects[.Roll]
		saved = enter_panel(&c, .Roll, r, true)
		l = layout(&c, e)
		c.mx, c.my = LEFT + 6, l.pad_top - 3
		detail(&c, e, l, &a)
		testing.expect(t, a.op == .Seek && a.seek == .Piano && c.oy == 0)
		c.my = l.pad_top + 1
		detail(&c, e, l, &a)
		testing.expect(t, a.op == .Pitch && a.row == 68 && a.delta == 0)
		press(&c, e, a, false)
		c.my = l.velocity - 2
		motion(&c, e)
		testing.expect_value(t, e.drag.roll.dk, -16)
		cancel_drag(e)
		detail(&c, e, l, &a)
		testing.expect(t, a.op == .Pitch && a.row == 52 && a.delta == 1)
		c.mx = SIDE + 27
		detail(&c, e, l, &a)
		testing.expect(t, a.op == .Key && a.delta == 52)
		c.my = l.velocity + 1
		a = {}
		detail(&c, e, l, &a)
		testing.expect(t, a.op == .None)
		leave_panel(&c, saved, true)
		if surf := s.RenderReadPixels(c.renderer, nil); testing.expect(t, surf != nil) {
			defer s.DestroySurface(surf)
			x := i32((r.x + GUTTER + 2) * scale)
			top, bottom := i32((r.y + l.pad_top) * scale), i32((r.y + l.velocity) * scale)
			testing.expect(t, pixel_matches(surf, x, top - 1, c.theme.bg))
			testing.expect(t, !pixel_matches(surf, x, top, c.theme.bg))
			testing.expect(t, !pixel_matches(surf, x, bottom - 1, c.theme.rule))
			testing.expect(t, pixel_matches(surf, x, bottom, c.theme.rule))
		}
	}
	when #config(SIG_FRAME_BENCH, false) {benchmark_row_motion(t, &c, e)}
}

@(test)
navigation_mixed_detent_samples :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	row_fixture(e)
	defer delete(e.grid.rows)
	tracks := track_rows(e, arrangement_layout(e, 199 + HEADER))
	keys := pitch_rows(e, detail_layout(e, 396, .Roll))
	from := keys.motion.offset
	// One high-resolution burst before the next paint. The middle sample
	// carries a whole unit but belongs to the same device and gesture.
	for dy, i in ([3]f64{-0.25, -1, -0.75}) {
		wheel_rows(e, .Arrangement, dy, 100 + 5 * u64(i), false)
		wheel_rows(e, .Roll, dy, 100 + 5 * u64(i), false)
	}
	testing.expect_value(t, tracks.motion.offset, 2 * f64(tracks.step))
	testing.expect_value(t, keys.motion.offset, from + 2 * f64(keys.step))
	testing.expect(t, !lists_animating(e))
	// A lone detent after a pause must still ease.
	wheel_rows(e, .Arrangement, 1, 400, false)
	testing.expect_value(t, tracks.motion.offset, 2 * f64(tracks.step))
	testing.expect_value(t, tracks.motion.goal, f64(tracks.step))
}
