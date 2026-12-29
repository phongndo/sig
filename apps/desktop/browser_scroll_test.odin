package main

import lib "../../src/library"
import "../../src/midiin"
import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:testing"
import "core:time"
import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

@(test)
thumb_pointer_anchor :: proc(t: ^testing.T) {
	// In a large catalog one pixel of thumb travel can span several rows.
	// Clicking the thumb or coming back to the grab point must not move it.
	v: List_Scroll
	first: int
	r := List_Rows{{25, 50, 225, 180}, 24, 1000, &first, &v}
	at := 7175.75
	scroll_direct(&v, at, rows_limit(r))
	first = 299
	bar := rows_bar(r)
	c := Canvas {
		mx      = bar.thumb.x + 1,
		my      = bar.thumb.y + 5,
		pressed = true,
	}
	grab := c.my
	if !testing.expect(t, rows_press(&c, r)) {return}
	rows_motion(&c, r)
	testing.expect_value(t, v.offset, at)
	c.my += 1
	rows_motion(&c, r)
	testing.expect_value(t, v.offset, at + f64(bar.limit) / f64(bar.track.h - bar.thumb.h))
	c.my, c.pressed = grab, false
	rows_motion(&c, r)
	testing.expect_value(t, v.offset, at)
	testing.expect(t, !v.dragging && first == 299)
}

@(test)
list_offsets :: proc(t: ^testing.T) {
	e: Editor
	st := &e.settings
	c := Canvas {
		w = 1060,
		h = 680,
	}
	st.active = true
	e.outputs.count = 20
	b := settings_area(&c)
	r := settings_rows(&e, b)
	c.mx, c.my = b.x + 15, r.view.y - 1
	settings_wheel(&c, &e, -2, 100)
	testing.expect(t, !lists_animating(&e))
	c.my += 2
	settings_wheel(&c, &e, -2, 101)
	testing.expect(t, lists_animating(&e) && r.v.goal == 56 && r.v.offset == 0)
	settings_scroll(&e, -1)
	testing.expect(t, !lists_animating(&e) && r.first^ == 1)
	settings_wheel(&c, &e, -0.125, 104)
	testing.expect(t, r.v.offset > 28 && r.v.offset < 32 && r.v.offset == r.v.goal)
	// Pressing a thumb captures motion outside the list until release.
	bar := rows_bar(r)
	c.mx, c.my, c.pressed = bar.thumb.x, bar.thumb.y, true
	settings_press(&c, &e, {}, false)
	testing.expect(t, r.v.dragging)
	c.my = c.h
	settings_motion(&c, &e)
	testing.expect(t, r.first^ == 17)
	c.pressed = false
	settings_motion(&c, &e)
	testing.expect(t, !r.v.dragging)
	e.outputs.count = 2
	rows_sync(settings_rows(&e, b))
	testing.expect(t, r.first^ == 0 && r.v.offset == 0)
	settings_page(&e, .Editing)
	settings_wheel(&c, &e, -10, 108)
	testing.expect(t, !lists_animating(&e))
}

@(test)
list_viewports :: proc(t: ^testing.T) {
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO}), string(s.GetError())) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true)) {return}
	for scale in ([3]f32{1, 1.25, 2}) {
		if !testing.expect(t, configure_snapshot(&c, 1060, 680, 1 if scale == 1 else 2)) {return}
		// A 2x target also has room for fractional display geometry.
		if scale != c.scale {
			c.scale = scale
			sizes := SIZES
			for font, i in c.fonts {
				if font != nil {testing.expect(t, ttf.SetFontSize(font, f32(sizes[i]) * scale))}
			}
		}
		list_pixel_edges(t, &c)
		palette_text_origin(t, &c)
		samples: [30]model.Sample
		entries: [30]lib.Entry
		matches: [30]int
		for &sample, i in samples {
			sample.name = "A particularly long filename that needs clipping.wav"
			entries[i].path = sample.name
			matches[i] = i
		}
		list := Sound_List {
			catalog = {entries = entries[:]},
			matches = matches[:],
			count = len(matches),
		}
		p := model.Project {
			samples = samples[:],
		}
		e := Editor {
			current = &Snapshot{project = &p},
			browser = {list = &list},
		}
		g := &e.space.geometry
		g.visible[.Sounds] = true
		g.panel_rects[.Sounds] = {89, 120, 187, 205}
		g.group_count = 1
		g.groups[0].active, g.groups[0].rect = .Sounds, g.panel_rects[.Sounds]
		dock := panel_bounds(.Sounds, g.panel_rects[.Sounds])
		for shared in ([]bool{false, true}) {
			e.browser.library = shared
			r := browser_dock_rows(&e)
			wheel := s.MouseWheelEvent {
				mouse_x = f32(r.view.x + 12),
				mouse_y = f32(r.view.y - 1),
				y       = -0.5,
			}
			navigation_wheel(&c, &e, wheel, {})
			wheel.mouse_y = f32(r.view.y + r.view.h)
			navigation_wheel(&c, &e, wheel, {})
			testing.expect(t, r.v.offset == 0 && r.v.goal == 0)
			wheel.mouse_y = f32(r.view.y + 1)
			navigation_wheel(&c, &e, wheel, {})
			testing.expect(t, r.v.offset > 0 && r.v.offset < 24)
			a: Action
			v := enter_panel(&c, .Sounds, dock, true)
			draw_sounds(&c, &e, &a)
			testing.expect(t, c.ox == 0 && c.oy == 0 && s.RenderViewportSet(c.renderer))
			leave_panel(&c, v, true)
			testing.expect(t, a.row == 0 && a.op == (.BrowserAction if shared else .Preview))
			testing.expect(t, !s.RenderViewportSet(c.renderer) && !s.RenderClipEnabled(c.renderer))
			if surf := s.RenderReadPixels(c.renderer, nil); testing.expect(t, surf != nil) {
				defer s.DestroySurface(surf)
				px, _ := px_span(dock.x, 1, scale)
				py, _ := px_span(dock.y, 1, scale)
				line, height := px_span(dock.h - 32, 1, scale)
				x, footer := i32(px) + 1, i32(py + line)
				testing.expect(t, pixel_matches(surf, x, footer, c.theme.line))
				testing.expect(t, pixel_matches(surf, x, footer + i32(height), c.theme.bg))
			}
			// The queue may contain a coast event immediately followed by a
			// button press. The user saw row zero at this pointer position.
			at := r.v.offset
			wheel.integer_y, wheel.y = SCROLL_BEGAN, -0.25
			navigation_wheel(&c, &e, wheel, {}, .Contact)
			wheel.y = -2.4
			navigation_wheel(&c, &e, wheel, {}, .Momentum)
			testing.expect(t, r.v.offset > at + SOUND_HEIGHT && r.v.goal == r.v.offset)
			c.wheel, c.pressed, a = {}, true, {}
			v = enter_panel(&c, .Sounds, dock, true)
			draw_sounds(&c, &e, &a)
			leave_panel(&c, v, true)
			testing.expect(t, a.row == 0 && a.op == (.BrowserAction if shared else .Preview))
			testing.expect(t, r.v.offset == at && r.v.goal == at)
			if shared {
				// A click on a visible fragment keeps it under the pointer.
				// A keyboard return to the same row reveals it completely.
				e.browser.dir = "synthetic"
				browser_action(&e, a)
				testing.expect(t, e.browser.focused && r.v.offset == at)
				browser_key(&e, {key = s.K_DOWN})
				testing.expect(t, e.browser.row == 1 && r.v.offset == at)
				browser_key(&e, {key = s.K_UP})
				testing.expect(t, e.browser.row == 0 && r.v.offset == 0)
			}
			bar := rows_bar(r)
			c.mx, c.my = bar.thumb.x + 1, bar.thumb.y + 1
			a = {}
			v = enter_panel(&c, .Sounds, dock, true)
			draw_sounds(&c, &e, &a)
			leave_panel(&c, v, true)
			testing.expect(t, a.op == .None && browser_scroll_press(&c, &e))
			c.my, c.pressed = 680, false
			testing.expect(t, browser_scroll_motion(&c, &e) && !r.v.dragging)
			testing.expect(t, r.v.offset == f64(rows_limit(r)))
			testing.expect(t, e.browser.row == 0 && e.grid.row == 0 && e.browser.worker == nil)
			if shared {
				// The previously auditioned sample is now several pages away.
				// An arrow should audition a visible entry, with no worker.
				v = enter_panel(&c, .Sounds, dock, true)
				draw_sounds(&c, &e, &a)
				leave_panel(&c, v, true)
				at = r.v.offset
				browser_key(&e, {key = s.K_DOWN})
				testing.expect(
					t,
					e.browser.row == r.count - e.browser.rows &&
					r.v.offset == at &&
					e.browser.worker == nil,
				)
			}
		}
		e.settings.active = true
		settings_page(&e, .Shortcuts)
		b := settings_area(&c)
		a: Action
		draw_shortcuts(&c, &e, b, &a)
		r := settings_rows(&e, b)
		c.mx, c.my = r.view.x + 12, r.view.y + 1
		navigation_wheel(&c, &e, {mouse_x = f32(c.mx), mouse_y = f32(c.my), y = -0.5}, {})
		draw_shortcuts(&c, &e, b, &a)
		panel := &e.shortcuts.panel
		testing.expect(t, panel.selected == 0 && panel.browsing && r.v.offset > 0)
		// Selecting an interior row and moving by one key should leave
		// the exposed fraction of the first row exactly where it was.
		at := r.v.offset
		c.my = r.view.y + r.step + 1
		c.pressed, a = true, {}
		draw_shortcuts(&c, &e, b, &a)
		testing.expect(t, a.op == .ShortcutAction && a.row == 1)
		shortcut_panel_action(&e, a)
		c.pressed = false
		shortcut_panel_key(&e, {key = s.K_DOWN})
		draw_shortcuts(&c, &e, b, &a)
		testing.expect(t, panel.selected == 2 && r.v.offset == at)
		c.my = r.view.y - 1
		a = {}
		draw_shortcuts(&c, &e, b, &a)
		testing.expect(t, a.op == .None)
		// The first packet above used SDL's uptime. Continue on the same
		// timeline so the later detents never overlap its 180 ms fine burst
		// just because another test took longer to run.
		stamp := max(c.wheel.last, s.GetTicks())
		settings_wheel(&c, &e, -0.5, stamp + 1)
		offset := r.v.offset
		c.my = r.view.y + 2
		settings_wheel(&c, &e, -1, stamp + 600)
		testing.expect(t, lists_animating(&e) && r.v.offset == offset)
		shortcut_panel_key(&e, {key = s.K_END})
		draw_shortcuts(&c, &e, b, &a)
		testing.expect(
			t,
			!panel.browsing && panel.selected == panel.count - 1 && !lists_animating(&e),
		)
		// Resume arrow navigation on the page we scrolled to. A queued
		// unpainted packet must not move the starting row for that key.
		c.my = r.view.y + 1
		settings_wheel(&c, &e, 1000.5, stamp + 990)
		draw_shortcuts(&c, &e, b, &a)
		settings_wheel(&c, &e, -8.5, stamp + 991)
		shortcut_panel_key(&e, {key = s.K_UP})
		draw_shortcuts(&c, &e, b, &a)
		testing.expect(t, panel.selected == panel.visible - 1 && r.v.offset == 0)
		settings_page(&e, .MIDI)
		devices: [20]midiin.Device
		e.midi.devices = devices[:]
		r = settings_rows(&e, b)
		c.my = r.view.y + 1
		settings_wheel(&c, &e, -0.5, stamp + 1200)
		a = {}
		settings_midi(&c, &e, b, &a)
		testing.expect(t, a == settings_option(.Input, -1))
		// Repeated mouse detents can also advance between the displayed
		// frame and a press. The disconnected row must stay under it.
		at = r.v.offset
		settings_wheel(&c, &e, -1, stamp + 1800)
		settings_wheel(&c, &e, -1, stamp + 1890)
		testing.expect(t, r.v.offset > 28 && lists_animating(&e))
		c.pressed, a = true, {}
		settings_midi(&c, &e, b, &a)
		testing.expect(
			t,
			a == settings_option(.Input, -1) && r.v.offset == at && !lists_animating(&e),
		)
		c.pressed = false
		e.settings.focus = {.Input, 0}
		devices[0].name = "First"
		settings_step_value(&e, {key = s.K_RIGHT})
		testing.expect(t, r.v.offset == at)
		settings_step_value(&e, {key = s.K_HOME})
		testing.expect(t, r.v.offset == 0)
		c.my = r.view.y + r.view.h
		a = {}
		settings_midi(&c, &e, b, &a)
		testing.expect(t, a.op == .None && !s.RenderViewportSet(c.renderer))
	}
	when #config(SIG_FRAME_BENCH, false) {benchmark_list_motion(t, &c)}
}

@(private)
list_pixel_edges :: proc(t: ^testing.T, c: ^Canvas) {
	// One row is 24, 30 or 48 physical pixels in this test. Keep the
	// origin aligned at 125% and move exactly one physical pixel per frame.
	view := Box{40, 80, 144, 72}
	x, y := i32(f32(view.x) * c.scale), i32(f32(view.y) * c.scale)
	h, step := i32(f32(view.h) * c.scale), i32(24 * c.scale)
	first: int
	v: List_Scroll
	r := List_Rows{view, 24, 8, &first, &v}
	for pixel in i32(0) ..< step {
		fill(c, {view.x, view.y - 2, view.w, view.h + 4}, c.theme.bg)
		scroll_direct(&v, f64(pixel) / f64(c.scale), rows_limit(r))
		d := rows_begin(c, r)
		for i in d.first ..< d.end {
			b := Box{view.x, d.y + (i - d.first) * r.step, d.w, r.step}
			label(
				c,
				{b.x + 12, b.y, 36, b.h},
				"A long file name which must be clipped",
				c.theme.fg,
			)
			fill(c, {b.x, b.y, 6, b.h}, c.theme.accent if i == 0 else c.theme.focus)
		}
		rows_end(c, r, d)
		if !testing.expect(
			t,
			!s.RenderClipEnabled(c.renderer) && !s.RenderViewportSet(c.renderer),
		) {return}
		rect := s.Rect{x, y - 1, 2, h + 2}
		surf := s.RenderReadPixels(c.renderer, &rect)
		if !testing.expect(t, surf != nil) {return}
		defer s.DestroySurface(surf)
		n := step - pixel
		if !testing.expectf(
			t,
			pixel_matches(surf, 0, 0, c.theme.bg) &&
			pixel_matches(surf, 0, n, c.theme.accent) &&
			pixel_matches(surf, 0, n + 1, c.theme.focus) &&
			pixel_matches(surf, 0, h + 1, c.theme.bg),
			"scale %v pixel %d",
			c.scale,
			pixel,
		) {return}
	}
}

// Time just the wheel route and panel draw into an SDL software target.
// No sample scans, device enumeration, window server or display sync.
@(private)
benchmark_list_motion :: proc(t: ^testing.T, c: ^Canvas) {
	entries := make([]lib.Entry, 1000, context.temp_allocator)
	matches := make([]int, len(entries), context.temp_allocator)
	for &entry, i in entries {
		entry.path = fmt.tprintf("Drums/Studio kit %04d.wav", i)
		matches[i] = i
	}
	list := Sound_List {
		catalog = {entries = entries},
		matches = matches,
		count = len(matches),
	}
	e := new(Editor)
	defer free(e)
	e.current = &Snapshot{project = &model.Project{}}
	g := &e.space.geometry
	g.visible[.Sounds] = true
	g.panel_rects[.Sounds] = {91, 120, 305, 471}
	g.group_count = 1
	g.groups[0].active, g.groups[0].rect = .Sounds, g.panel_rects[.Sounds]
	dock := panel_bounds(.Sounds, g.panel_rects[.Sounds])
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.temp_allocator = vm.arena_allocator(&scratch)
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
		for shortcuts in ([2]bool{false, true}) {
			c.wheel = {}
			e.settings.active = shortcuts
			e.browser = {
				library = true,
				list    = &list,
			}
			r := browser_dock_rows(e)
			area := settings_area(c)
			a: Action
			if shortcuts {
				settings_page(e, .Shortcuts)
				shortcut_panel_reset(e)
				draw_shortcuts(c, e, area, &a)
				r = settings_rows(e, area)
			}
			ev := s.MouseWheelEvent {
				mouse_x = f32(r.view.x + 25),
				mouse_y = f32(r.view.y + 15),
			}
			samples: [240]i64
			for i in -20 ..< len(samples) {
				free_all(context.temp_allocator)
				j := (i + 20) % 60
				ev.y = -0.85 if j < 30 else 0.85
				ev.integer_y = SCROLL_BEGAN if j % 30 == 0 else SCROLL_CHANGED
				start := time.tick_now()
				navigation_wheel(c, e, ev, {}, .Contact)
				if shortcuts {
					draw_shortcuts(c, e, area, &a)
				} else {
					v := enter_panel(c, .Sounds, dock, true)
					draw_sounds(c, e, &a)
					leave_panel(c, v, true)
				}
				s.FlushRenderer(c.renderer)
				if i >= 0 {samples[i] = time.duration_nanoseconds(time.tick_since(start))}
				if i == -1 && !testing.expect(t, r.v.offset > 169 && !lists_animating(e)) {return}
			}
			name := "Shortcuts" if shortcuts else "Library"
			percentiles(
				fmt.tprintf("Software list %s %d rows @%dx", name, r.count, scale),
				samples[:],
			)
		}
	}
}

// A vertical-only swipe must keep the same left edge of the title as
// the clipped first row leaves the list. At 125%, the palette's origin
// lies on a half pixel and rounding in window coordinates would differ.
@(private = "file")
palette_text_origin :: proc(t: ^testing.T, c: ^Canvas) {
	items: [40]Palette_Item
	for &item in items {
		item = {
			title   = "Track",
			enabled = true,
		}
	}
	p: Palette
	mx, my := c.mx, c.my
	defer {c.mx, c.my = mx, my}
	c.mx, c.my = -1, -1
	palette_open(&p)
	list := palette_layout(c, len(items)).list
	p.browsing = true
	left: i32
	for delta in -2 ..= 2 {
		scroll_direct(&p.viewport, PALETTE_ROW_H + f64(delta) / f64(c.scale), 1000)
		palette_draw(c, &p, items[:], nil)
		rect := s.Rect {
			i32(f32(list.x + 80) * c.scale),
			i32(f32(list.y + 30) * c.scale),
			i32(100 * c.scale),
			i32(24 * c.scale),
		}
		surf := s.RenderReadPixels(c.renderer, &rect)
		if !testing.expect(t, surf != nil) {return}
		edge := rect.w
		for y in i32(0) ..< rect.h {
			for x in i32(0) ..< edge {
				if !pixel_matches(surf, x, y, c.theme.bg) {edge = x; break}
			}
		}
		s.DestroySurface(surf)
		if delta == -2 {left = edge}
		testing.expect(t, edge < rect.w && edge == left)
	}
}
