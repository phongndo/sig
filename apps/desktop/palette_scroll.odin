package main

import "core:math"
import s "vendor:sdl3"

@(private)
palette_wheel :: proc(c: ^Canvas, p: ^Palette, dy: f64, now: u64) {
	if !p.active || p.binding || p.count <= p.visible || dy == 0 {return}
	lay := palette_layout(c, p.count)
	limit := p.count * PALETTE_ROW_H - lay.list.h
	if list_wheel(c, &p.viewport, dy, PALETTE_ROW_H, limit, now) {p.browsing = true}
}

@(private)
palette_position :: proc(p: ^Palette, lay: Palette_Layout, count: int, now: u64) -> Scroll_Bar {
	height := count * PALETTE_ROW_H
	limit := max(0, height - lay.list.h)
	v := &p.viewport
	if p.browsing {
		scroll_advance(v, now)
		if v.goal > f64(limit) || v.offset > f64(limit) {scroll_direct(v, v.offset, limit)}
	}
	v.painted, v.has_paint = v.offset, true
	return scroll_bar(lay.list, height, v.offset)
}

// Pointer coordinates are integral points. Keep the remainder in physical
// pixels so slow motion can advance one pixel at a time on a Retina screen.
// Choose the last point at or above the painted edge for row hit testing.
@(private)
palette_offset :: proc(offset: f64, scale: f32) -> (points, pixels: int) {
	density := max(1.0, f64(scale))
	paint := int(math.round(offset * density))
	points = int(offset)
	if int(math.round(f64(points + 1) * density)) <= paint {points += 1}
	pixels = paint - int(math.round(f64(points) * density))
	return
}

@(private)
palette_bar :: proc(c: ^Canvas, p: ^Palette) -> Scroll_Bar {
	lay := palette_layout(c, p.count)
	return scroll_bar(lay.list, p.count * PALETTE_ROW_H, p.viewport.offset)
}

@(private)
palette_press :: proc(c: ^Canvas, p: ^Palette) -> bool {
	if p.binding {return true}
	if !scroll_press(&p.viewport, palette_bar(c, p), c.mx, c.my) {return false}
	p.browsing = true
	return true
}

@(private)
palette_motion :: proc(c: ^Canvas, p: ^Palette) {
	v := &p.viewport
	if !v.dragging {return}
	scroll_drag(v, palette_bar(c, p), c.my)
	if !c.pressed {v.dragging = false}
}

@(private)
palette_jump :: proc(
	p: ^Palette,
	items: []Palette_Item,
	matches: []Palette_Match,
	start, dir, visible: int,
) {
	if len(matches) == 0 {return}
	for d in ([2]int{dir, -dir}) {
		for i := clamp(start, 0, len(matches) - 1); i >= 0 && i < len(matches); i += d {
			if items[matches[i].index].enabled {
				p.selected, p.browsing = i, false
				clamp_scroll(p, len(matches), visible)
				return
			}
		}
	}
}

@(private)
palette_page :: proc(p: ^Palette, items: []Palette_Item, key: s.Keycode) {
	matches, n := palette_search(p, items)
	if n == 0 {return}
	visible := min(n, p.visible if p.visible > 0 else PALETTE_VISIBLE_MAX)
	step := max(1, visible - 1)
	pos := p.selected if p.selected >= 0 else p.scroll
	dir := 1
	switch key {
	case s.K_HOME:
		pos = 0
	case s.K_END:
		pos, dir = n - 1, -1
	case s.K_PAGEUP:
		pos, dir = pos - step, -1
	case s.K_PAGEDOWN:
		pos += step
	}
	palette_jump(p, items, matches[:n], pos, dir, visible)
}
