package main

import lib "../../src/library"
import "../../src/midiin"
import "../../src/model"
import "core:testing"
import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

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
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(&c, 1060, 680, scale)) {return}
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
				x := i32(scale * (dock.x + 1))
				footer := i32(scale * (dock.y + dock.h - 32))
				testing.expect(t, pixel_matches(surf, x, footer, c.theme.line))
				testing.expect(t, pixel_matches(surf, x, footer + 1 + i32(scale), c.theme.bg))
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
		c.my = r.view.y - 1
		a = {}
		draw_shortcuts(&c, &e, b, &a)
		testing.expect(t, a.op == .None)
		settings_wheel(&c, &e, -0.5, 112)
		offset := r.v.offset
		c.my = r.view.y + 2
		settings_wheel(&c, &e, -1, s.GetTicks() + 600)
		testing.expect(t, lists_animating(&e) && r.v.offset == offset)
		shortcut_panel_key(&e, {key = s.K_END})
		draw_shortcuts(&c, &e, b, &a)
		testing.expect(
			t,
			!panel.browsing && panel.selected == panel.count - 1 && !lists_animating(&e),
		)
		settings_page(&e, .MIDI)
		devices: [20]midiin.Device
		e.midi.devices = devices[:]
		r = settings_rows(&e, b)
		c.my = r.view.y + 1
		settings_wheel(&c, &e, -0.5, 200)
		a = {}
		settings_midi(&c, &e, b, &a)
		testing.expect(t, a == settings_option(.Input, -1))
		c.my = r.view.y + r.view.h
		a = {}
		settings_midi(&c, &e, b, &a)
		testing.expect(t, a.op == .None && !s.RenderViewportSet(c.renderer))
	}
}
