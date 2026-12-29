package main

import "../../src/model"
import "core:testing"
import s "vendor:sdl3"

@(test)
scroll_contact_interrupt :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	e.current = &e.slots[0]
	c := Canvas {
		w     = 1060,
		h     = 680,
		scale = 2,
	}
	items: [52]Palette_Item
	for &item, i in items {
		item = {
			title = "Test",
			enabled = true,
			action = {op = .Track, row = i},
		}
	}
	p := &e.palette
	list := palette_layout(&c, len(items)).list
	for first in ([2]f32{0, 0.25}) {
		palette_open(p)
		palette_draw(&c, p, items[:], nil)
		ev := s.MouseWheelEvent {
			mouse_x   = f32(list.x + 10),
			mouse_y   = f32(list.y + 12),
			integer_y = SCROLL_BEGAN,
			y         = -5.25,
		}
		navigation_wheel(&c, e, ev, {}, .Contact)
		palette_draw(&c, p, items[:], nil)
		// A fling packet and the interrupting touch can share a single pump.
		ev.y = -3.25
		navigation_wheel(&c, e, ev, {}, .Momentum)
		testing.expect_value(t, p.viewport.offset, 85.0)
		ev.y = first
		navigation_wheel(&c, e, ev, {}, .Contact)
		palette_draw(&c, p, items[:], nil)
		at := 52.5 - f64(first) * 10
		testing.expect_value(t, p.viewport.offset, at)
		ev.integer_y, ev.y = SCROLL_CHANGED, 0.125
		navigation_wheel(&c, e, ev, {}, .Contact)
		navigation_wheel(&c, e, ev, {}, .Contact)
		palette_draw(&c, p, items[:], nil)
		testing.expect_value(t, p.viewport.offset, at - 2.5)
	}
}

@(test)
scroll_rail_reverse :: proc(t: ^testing.T) {
	for sign in ([2]int{1, -1}) {
		v := List_Scroll {
			offset = 140,
		}
		bar := scroll_bar({20, 40, 400, 280}, 560, v.offset)
		edge := bar.track.y if sign == 1 else bar.track.y + bar.track.h - 1
		if !testing.expect(t, scroll_press(&v, bar, bar.track.x, edge)) {return}
		at := 0.0 if sign == 1 else f64(bar.limit)
		testing.expect_value(t, v.offset, at)
		scroll_drag(&v, bar, edge + sign)
		testing.expect_value(
			t,
			v.offset,
			at + f64(sign * bar.limit) / f64(bar.track.h - bar.thumb.h),
		)
		scroll_drag(&v, bar, edge)
		testing.expect_value(t, v.offset, at)
	}
}

@(test)
palette_scroll_shortcut_capture :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	e.current = &e.slots[0]
	e.current.project = &model.Project{}
	items := command_items(e)
	c := Canvas {
		w     = 1060,
		h     = 680,
		scale = 2,
	}
	p := &e.palette
	palette_open(p)
	palette_draw(&c, p, items, nil)
	list := palette_layout(&c, len(items)).list
	ev := s.MouseWheelEvent {
		mouse_x   = f32(list.x + 12),
		mouse_y   = f32(list.y + PALETTE_ROW_H),
		integer_y = SCROLL_BEGAN,
		y         = -2.25,
	}
	navigation_wheel(&c, e, ev, {}, .Contact)
	palette_draw(&c, p, items, nil)
	if !testing.expect(t, p.selected == 1 && p.viewport.offset == 22.5) {return}
	// Keyboard selection remains locked until the pointer actually moves.
	palette_move(p, items, 1)
	palette_draw(&c, p, items, nil)
	testing.expect(t, p.selected == 2 && p.viewport.offset == 22.5)
	c.mx += 1
	palette_draw(&c, p, items, nil)
	testing.expect_value(t, p.selected, 1)
	search_key(e, {key = s.K_RETURN, mod = s.KMOD_CTRL})
	palette_draw(&c, p, items, nil)
	testing.expect(t, p.binding && p.target == 1)
	testing.expect_value(t, p.viewport.offset, 22.5)
}

@(test)
scroll_interrupt_track_rows :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	tracks: [12]model.Track
	e.current = &e.slots[0]
	e.current.project = &model.Project{tracks = tracks[:]}
	g := &e.space.geometry
	g.group_count = 1
	g.groups[0].active, g.groups[0].rect = .Arrangement, {20, 40, 790, 199}
	g.visible[.Arrangement], g.panel_rects[.Arrangement] = true, g.groups[0].rect
	c := Canvas {
		w = 1060,
		h = 680,
	}
	ev := s.MouseWheelEvent {
		mouse_x   = 240,
		mouse_y   = 160,
		integer_y = SCROLL_BEGAN,
		y         = -2.25,
	}
	axis := &e.nav.tracks
	navigation_wheel(&c, e, ev, {}, .Contact)
	advance_rows(&c, e, axis)
	// Fling stays with this lane after the pointer leaves the pane.
	ev.mouse_y, ev.y = 300, -6.25
	navigation_wheel(&c, e, ev, {}, .Momentum)
	testing.expect(t, axis.motion.offset == 85 && e.first_track == 1)
	ev.mouse_y, ev.y = 160, 0.25
	navigation_wheel(&c, e, ev, {}, .Contact)
	advance_rows(&c, e, axis)
	testing.expect(t, axis.painted == 20 && e.first_track == 0)
}
