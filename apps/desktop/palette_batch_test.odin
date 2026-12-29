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
