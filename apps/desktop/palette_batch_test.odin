package main

import "../../src/model"
import "core:testing"
import s "vendor:sdl3"

@(test)
palette_batched_keyboard :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	e.current = &e.slots[0]
	e.current.project = &model.Project{}
	c := Canvas {
		w = 1440,
		h = 900,
	}
	items: [48]Palette_Item
	for &item, i in items {item = {
			title = "Select",
			enabled = true,
			action = {op = .Track, row = i},
		}}
	p := &e.palette
	wheel_keyboard(&c, p)
	key_event(e, {key = s.K_K, mod = TEST_PRIMARY})
	if !testing.expect(t, p.active) {return}
	palette_draw(&c, p, items[:], nil)
	list := palette_layout(&c, len(items)).list
	ev := s.MouseWheelEvent {
		integer_y = SCROLL_BEGAN,
		mouse_x   = f32(list.x + 8),
		mouse_y   = f32(list.y + 5 * PALETTE_ROW_H),
		y         = -5.5,
	}
	// Down overtakes a pending pointer and scroll sample. Return should
	// choose the keyboard selection even if we paint between those keys.
	navigation_wheel(&c, e, ev, {}, .Contact)
	wheel_keyboard(&c, p)
	palette_move(p, items[:], 1)
	navigation_wheel(&c, e, ev, {}, .Momentum)
	palette_draw(&c, p, items[:], nil)
	testing.expect_value(t, p.selected, 1)
	a, ok := palette_choose(p, items[:])
	testing.expect(t, ok)
	testing.expect_value(t, a.row, 1)
	c.my += PALETTE_ROW_H
	wheel_keyboard(&c, p)
	palette_page(p, items[:], s.K_END)
	palette_draw(&c, p, items[:], nil)
	testing.expect_value(t, p.selected, len(items) - 1)
	c.my += PALETTE_ROW_H
	wheel_keyboard(&c, p)
	palette_input(p, "sel")
	palette_draw(&c, p, items[:], nil)
	testing.expect_value(t, p.selected, 0)
	// A real movement after the key, still before paint, wins.
	wheel_keyboard(&c, p)
	palette_move(p, items[:], 1)
	c.my += PALETTE_ROW_H
	palette_draw(&c, p, items[:], nil)
	testing.expect_value(t, p.selected, 8)
	// End during a thumb drag cannot let the old grab take over again.
	bar := palette_bar(&c, p)
	c.mx, c.my, c.pressed = bar.thumb.x + 1, bar.thumb.y + 3, true
	testing.expect(t, palette_press(&c, p))
	wheel_keyboard(&c, p)
	palette_page(p, items[:], s.K_END)
	palette_draw(&c, p, items[:], nil)
	c.my += 1
	palette_motion(&c, p)
	testing.expect_value(t, p.viewport.offset, f64(bar.limit))
	testing.expect(t, !p.viewport.dragging)
	c.pressed = false
	wheel_keyboard(&c, p)
	key_event(e, {key = s.K_K, mod = TEST_PRIMARY})
	testing.expect(t, !p.active)
}

@(test)
palette_batched_first_flick :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	e.current = &e.slots[0]
	e.current.project = &model.Project{}
	c := Canvas {
		w     = 1440,
		h     = 900,
		scale = 2,
	}
	p := &e.palette
	key := s.KeyboardEvent {
		key = s.K_K,
		mod = TEST_PRIMARY,
	}
	wheel_keyboard(&c, p)
	key_event(e, key)
	if !testing.expect(t, p.active) {return}
	items := command_items(e)
	list := palette_layout(&c, len(items)).list
	ev := s.MouseWheelEvent {
		integer_y = SCROLL_BEGAN,
		mouse_x   = f32(list.x + 10),
		mouse_y   = f32(list.y + 10),
		y         = -3.25,
	}
	// Only the direct contact shares a pump with the opening key.
	// Dropping it also loses every later momentum packet.
	navigation_wheel(&c, e, ev, {}, .Contact)
	palette_draw(&c, p, items, nil)
	testing.expect_value(t, p.viewport.offset, 32.5)
	ev.y = -0.5
	for _ in 0 ..< 12 {navigation_wheel(&c, e, ev, {}, .Momentum)}
	palette_draw(&c, p, items, nil)
	testing.expect_value(t, p.viewport.offset, 92.5)

	// Backspacing a search before repaint must use the new result count.
	for query in ([2]string{"~", "e~"}) {
		wheel_keyboard(&c, p)
		palette_input(p, query)
		palette_draw(&c, p, items, nil)
		testing.expect(t, p.count <= p.visible)
		wheel_keyboard(&c, p)
		key_event(e, {key = s.K_BACKSPACE})
		_, n := palette_search(p, items)
		ev.y = -1
		navigation_wheel(&c, e, ev, {})
		testing.expect_value(t, p.count, n)
		testing.expect_value(t, p.viewport.goal, f64(PALETTE_ROW_H))
	}
	wheel_keyboard(&c, p)
	key_event(e, key)
	if !testing.expect(t, !p.active) {return}

	// Shortcuts shares the search state but uses a separate match list.
	e.settings.active = true
	settings_page(e, .Shortcuts)
	p = &e.shortcuts.panel
	shortcut_panel_text(e, "e")
	_, n := shortcut_matches(e)
	r := settings_rows(e, settings_area(&c))
	ev.mouse_x, ev.mouse_y = f32(r.view.x + 6), f32(r.view.y + 8)
	navigation_wheel(&c, e, ev, {}, .Contact)
	navigation_wheel(&c, e, ev, {}, .Momentum)
	testing.expect_value(t, p.count, n)
	testing.expect(t, p.browsing && p.selected == 0 && !p.binding)
	testing.expect_value(t, p.viewport.offset, 20.0)
}

@(test)
palette_first_full_row :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	e.current = &e.slots[0]
	e.current.project = &model.Project{}
	items := command_items(e)
	p := &e.palette
	c := Canvas {
		w     = 1440,
		h     = 900,
		scale = 2,
	}
	key_event(e, {key = s.K_K, mod = TEST_PRIMARY})
	palette_draw(&c, p, items, nil)
	// With the pointer outside the list there is no selection after
	// scrolling the old one away. Only a pixel of row 1 is visible.
	ev := s.MouseWheelEvent {
		integer_y = SCROLL_BEGAN,
		mouse_x   = 8,
		mouse_y   = 6,
		y         = -3.25,
	}
	navigation_wheel(&c, e, ev, {}, .Contact)
	ev.y = -2.3
	navigation_wheel(&c, e, ev, {}, .Momentum)
	palette_draw(&c, p, items, nil)
	at := p.viewport.offset
	if !testing.expect(t, p.selected == -1 && abs(at - 55.5) < 0.0001) {return}
	// The keyboard should take over from the displayed list. A queued
	// packet cannot advance the scroll or select the previous row.
	navigation_wheel(&c, e, ev, {}, .Momentum)
	wheel_keyboard(&c, p)
	key_event(e, {key = s.K_DOWN})
	navigation_wheel(&c, e, ev, {}, .Momentum)
	palette_draw(&c, p, items, nil)
	testing.expect_value(t, p.selected, 2)
	testing.expect_value(t, p.viewport.offset, at)
}

// Start a 120 Hz gesture in the same pump as Cmd/Ctrl-K. Simulate painting
// every two packets, every packet, and at alternating 60/120 Hz intervals.
// Only event routing and list layout run here, without a physical display.
@(test)
palette_flick_cadence :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	e.current = &e.slots[0]
	e.current.project = &model.Project{}
	items := command_items(e)
	for pattern in ([3][6]int{{2, 2, 2, 2, 2, 2}, {1, 1, 1, 1, 1, 1}, {1, 2, 2, 1, 1, 2}}) {
		// One direct sample followed by momentum, then a longer swipe.
		for length in ([2]int{1, 18}) {
			c := Canvas {
				w     = 1440,
				h     = 900,
				scale = 2,
			}
			p := &e.palette
			wheel_keyboard(&c, p)
			key_event(e, {key = s.K_K, mod = TEST_PRIMARY})
			ev := s.MouseWheelEvent {
				integer_y = SCROLL_BEGAN,
				mouse_x   = 5,
				mouse_y   = 5,
			}
			navigation_wheel(&c, e, ev, {}, .Contact)
			expected, max_err: f64
			last, back, frames := 0, 0, 0
			period := pattern[0]
			for i in 0 ..< 120 {
				scale := 1 + f64(max(0, i - length)) / 10
				ev.y = f32(-1.5 / (scale * scale))
				ev.timestamp = (u64(1) << 60) + u64(i) * 8_333_333
				expected -= 10 * f64(ev.y)
				navigation_wheel(&c, e, ev, {}, .Contact if i < length else .Momentum)
				ev.integer_y = SCROLL_CHANGED
				period -= 1
				if period == 0 || i == 119 {
					palette_draw(&c, p, items, nil)
					max_err = max(max_err, abs(p.viewport.offset - expected))
					if p.drawn_y < last {back += 1}
					last = p.drawn_y
					frames += 1
					period = pattern[frames % len(pattern)]
				}
			}
			testing.expect(t, back == 0 && max_err < 0.000001)
			close_commands(e)
		}
	}
}

// A shortcut starts with the modifier, often a frame or more before
// Return. A queued packet must not move a different command under it.
@(test)
palette_modifier_grip :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	e.current = &e.slots[0]
	e.current.project = &model.Project{}
	p := &e.palette
	items := command_items(e)
	for phased in ([2]bool{true, false}) {
		c := Canvas {
			w     = 1060,
			h     = 680,
			scale = 2,
		}
		key_event(e, {key = s.K_K, mod = TEST_PRIMARY})
		defer close_commands(e)
		palette_draw(&c, p, items, nil)
		list := palette_layout(&c, len(items)).list
		ev := s.MouseWheelEvent {
			mouse_x   = f32(list.x + 12),
			mouse_y   = f32(list.y + 8),
			integer_y = SCROLL_BEGAN,
			y         = -2.25,
		}
		navigation_wheel(&c, e, ev, {}, .Contact)
		palette_draw(&c, p, items, nil)
		if !testing.expect(t, p.selected == 1 && p.viewport.painted == 22.5) {return}
		if phased {
			ev.y = -3
			navigation_wheel(&c, e, ev, {}, .Momentum)
		} else {
			ev.y = -1
			navigation_wheel(&c, e, ev, {})
			testing.expect(t, p.viewport.goal != p.viewport.offset)
		}
		wheel_keyboard(&c, p)
		mod: s.Keycode = s.K_LGUI when ODIN_OS == .Darwin else s.K_LCTRL
		key_event(e, {key = mod, mod = TEST_PRIMARY})
		navigation_wheel(&c, e, ev, {}, .Momentum)
		scroll_advance(&p.viewport, p.viewport.started + 200)
		palette_draw(&c, p, items, nil)
		testing.expect_value(t, p.viewport.offset, 22.5)
		testing.expect_value(t, p.selected, 1)
		wheel_keyboard(&c, p)
		key_event(e, {key = s.K_RETURN, mod = TEST_PRIMARY})
		testing.expect(t, p.binding)
		testing.expect_value(t, p.target, 1)
	}
}

@(test)
palette_retina_keyboard :: proc(t: ^testing.T) {
	c := Canvas {
		w     = 1060,
		h     = 680,
		scale = 2,
	}
	items: [40]Palette_Item
	for &it in items {it.enabled = true}
	p: Palette
	palette_open(&p)
	palette_draw(&c, &p, items[:], nil)
	c.wheel.phase = .Contact
	palette_wheel(&c, &p, -5.65, 1)
	palette_draw(&c, &p, items[:], nil)
	if !testing.expect(t, p.selected == -1 && p.viewport.painted == 56.5) {return}
	wheel_keyboard(&c, &p)
	palette_move(&p, items[:], 1)
	palette_draw(&c, &p, items[:], nil)
	testing.expect_value(t, p.selected, 3)
	testing.expect_value(t, p.viewport.painted, 56.5)

	// A stationary pointer yields to the keyboard until the list really
	// moves. One physical pixel of direct motion returns hover control.
	list := palette_layout(&c, len(items)).list
	c.mx, c.my = list.x + 10, list.y + 3 * PALETTE_ROW_H
	palette_draw(&c, &p, items[:], nil)
	palette_move(&p, items[:], 1)
	palette_draw(&c, &p, items[:], nil)
	testing.expect_value(t, p.selected, 6)
	c.wheel.phase = .Contact
	palette_wheel(&c, &p, 0.05, 2)
	for _ in 0 ..< 8 {
		palette_draw(&c, &p, items[:], nil)
		testing.expect_value(t, p.selected, 5)
		testing.expect_value(t, p.viewport.painted, 56.0)
		testing.expect_value(t, p.viewport.goal, p.viewport.offset)
	}
}

@(test)
list_retina_keyboard :: proc(t: ^testing.T) {
	for scale in ([3]f32{1.25, 2, 3}) {
		v := List_Scroll {
			has_paint   = true,
			paint_scale = scale,
			painted     = 2 * 28 + 1 / f64(scale),
		}
		r := List_Rows {
			view = {h = 10 * 28},
			step = 28,
			count = 50,
			v = &v,
		}
		testing.expect_value(t, rows_key_target(r, 0, 1), 3)
		testing.expect_value(t, rows_key_target(r, 40, -1), 11)
		// Even one physical pixel of an existing selection is visible.
		testing.expect_value(t, rows_key_target(r, 12, 1), 13)
	}
}
