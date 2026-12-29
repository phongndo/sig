package main

import "core:fmt"
import "core:math"
import "core:slice"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

@(test)
list_scroll_reversal_bounds_and_accumulation :: proc(t: ^testing.T) {
	v: List_Scroll
	scroll_wheel(&v, -1, 28, 112, 100)
	testing.expect_value(t, v.goal, f64(28))
	scroll_advance(&v, 120)
	value := v.offset
	testing.expect(t, value > 0 && value < 28)
	scroll_wheel(&v, 1, 28, 112, 120)
	scroll_advance(&v, 130)
	testing.expect(t, v.offset < value && v.offset > 0)
	scroll_advance(&v, 270)
	testing.expect_value(t, v.offset, f64(0))
	for _ in 0 ..< 12 {scroll_wheel(&v, -1, 28, 112, 300)}
	scroll_advance(&v, 490)
	testing.expect_value(t, v.offset, f64(112))
	for _ in 0 ..< 50 {scroll_wheel(&v, 0.01, 28, 112, 500)}
	u := 10.0 when ODIN_OS == .Darwin else 28.0
	testing.expect(t, abs(v.offset - (112 - u * 0.5)) < 1e-8)
	scroll_wheel(&v, 1, 28, 112, 620)
	testing.expect(t, abs(v.offset - (112 - u * 1.5)) < 1e-8)
	scroll_wheel(&v, -12.5, 28, 112, 640)
	testing.expect_value(t, v.offset, f64(112))
	scroll_wheel(&v, 0.125, 28, 112, 650)
	testing.expect(t, v.offset < 112 && v.offset == v.goal)
	original := v
	scroll_wheel(&v, math.nan_f64(), 28, 112, 680)
	testing.expect_value(t, v, original)
}

@(test)
palette_pixel_motion :: proc(t: ^testing.T) {
	// Each physical pixel is reachable and the remainder fits behind the
	// divider. At 1× preserve the original nearest-point behavior.
	for d in ([5]f32{1, 1.25, 1.5, 2, 3}) {
		for i in 0 ..= 3 * PALETTE_ROW_H * 3 {
			y, px := palette_offset(f64(i) / f64(d), d)
			testing.expect_value(t, int(math.round(f32(y) * d)) + px, i)
			testing.expect(t, px >= 0 && px <= int(d))
		}
	}
}

@(test)
palette_partial_rows_capture_and_keyboard :: proc(t: ^testing.T) {
	items: [69]Palette_Item
	for &item, i in items {
		item = {
			title = "Import",
			enabled = i != 6 && i != 66,
			action = {op = .Track, row = i},
		}
	}
	p: Palette
	palette_open(&p)
	c := Canvas {
		w = 1440,
		h = 900,
	}
	list := palette_layout(&c, len(items)).list
	a: Action
	palette_draw(&c, &p, items[:], &a)
	c.mx, c.my = list.x + 52, list.y + PALETTE_ROW_H - 2
	palette_wheel(&c, &p, -0.45, 50)
	palette_draw(&c, &p, items[:], &a)
	testing.expect(t, p.drawn_y > 2 && p.drawn_y < PALETTE_ROW_H && p.scroll == 0)
	testing.expect(t, p.selected == 1 && a.row == 1)
	// Taking keyboard control in the middle keeps partial rows and
	// leaves a stationary pointer out of selection until it moves.
	at := p.viewport.offset
	// This unpainted packet crosses a row before the key arrives.
	palette_wheel(&c, &p, -4.5, 60)
	testing.expect(t, p.viewport.offset > at + PALETTE_ROW_H)
	palette_move(&p, items[:], 1)
	palette_draw(&c, &p, items[:], &a)
	testing.expect(t, p.selected == 2 && a.row == 1 && p.viewport.offset == at)
	// Bottom partial row belongs to the list, the footer does not.
	c.my = list.y + list.h - 1
	palette_draw(&c, &p, items[:], &a)
	palette_draw(&c, &p, items[:], &a)
	testing.expect(t, p.selected == 10 && p.viewport.offset == at)
	testing.expect_value(t, a.row, 10)
	c.my += 1
	palette_draw(&c, &p, items[:], &a)
	testing.expect_value(t, a.op, Operation.None)
	// Fast momentum can't wrap past the last command or execute a hidden one.
	palette_wheel(&c, &p, -1100.5, 70)
	palette_draw(&c, &p, items[:], &a)
	testing.expect(t, p.selected == -1 && p.scroll == 59)
	_, ok := palette_choose(&p, items[:])
	testing.expect(t, !ok)
	palette_move(&p, items[:], -1)
	testing.expect_value(t, p.selected, 68)
	palette_page(&p, items[:], s.K_HOME)
	testing.expect_value(t, p.selected, 0)
	palette_page(&p, items[:], s.K_PAGEDOWN)
	testing.expect_value(t, p.selected, 9)
	palette_page(&p, items[:], s.K_END)
	testing.expect_value(t, p.selected, 68)
	palette_draw(&c, &p, items[:], &a)
	// Thumb drag captures outside the strip. Releasing cannot dispatch a row.
	bar := palette_bar(&c, &p)
	c.mx, c.my, c.pressed = bar.thumb.x + 1, bar.thumb.y + 5, true
	palette_draw(&c, &p, items[:], &a)
	testing.expect(t, a.op == .None && palette_press(&c, &p))
	c.mx, c.my = list.x + 10, list.y - 30
	palette_motion(&c, &p)
	palette_draw(&c, &p, items[:], &a)
	testing.expect(t, p.viewport.dragging && p.scroll == 0 && a.op == .None)
	c.my, c.pressed = list.y + list.h + 40, false
	palette_motion(&c, &p)
	palette_draw(&c, &p, items[:], &a)
	testing.expect(t, !p.viewport.dragging && p.scroll == 59)
	palette_input(&p, "Import")
	palette_draw(&c, &p, items[:], &a)
	testing.expect(t, !p.browsing && p.scroll == 0 && p.viewport.offset == 0)
	// Disabled entries stay in the viewport with no activation.
	palette_wheel(&c, &p, -0.1, 1500)
	c.mx, c.my = list.x + 8, list.y + 6 * PALETTE_ROW_H + 4
	palette_draw(&c, &p, items[:], &a)
	testing.expect(t, p.selected == -1 && a.op == .None)
	palette_move(&p, items[:], 1)
	testing.expect(t, p.selected >= 0)
}

verify_palette_scroll :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor) {
	p := &e.palette
	palette_open(p)
	defer close_commands(e)
	ox, oy := c.mx, c.my
	defer {c.mx, c.my = ox, oy}
	items := command_items(e)
	layout := palette_layout(c, len(items))
	// A half wheel unit scrolls 5 points on macOS and 14 elsewhere.
	// Place the pointer inside the visible fragment on every platform.
	c.mx, c.my = layout.list.x + 32, layout.list.y + 6
	draw(c, e)
	ev := s.MouseWheelEvent {
		mouse_x = f32(c.mx),
		mouse_y = f32(c.my),
		y       = -0.5,
	}
	navigation_wheel(c, e, ev, {})
	draw(c, e)
	half := 5 when ODIN_OS == .Darwin else PALETTE_ROW_H / 2
	testing.expect_value(t, p.drawn_y, half)
	testing.expect_value(t, p.selected, 0)
	testing.expect(t, c.ox == 0 && c.oy == 0 && !s.RenderClipEnabled(c.renderer))
	if surf := s.RenderReadPixels(c.renderer, nil); testing.expect(t, surf != nil) {
		defer s.DestroySurface(surf)
		x := i32(layout.list.x)
		top := i32(layout.list.y)
		bottom := top + i32(layout.list.h)
		testing.expect(t, pixel_matches(surf, x, top - 1, c.theme.rule))
		testing.expect(t, pixel_matches(surf, x, top, c.theme.accent))
		testing.expect(t, pixel_matches(surf, x, bottom, c.theme.rule))
		testing.expect(t, pixel_matches(surf, x, bottom + 1, c.theme.strip))
	}
	when #config(SIG_PALETTE_SNAPSHOT, "") != "" {
		testing.expect(t, screenshot(c, #config(SIG_PALETTE_SNAPSHOT, "")))
	}
	// Hit-testing must switch rows at the first unclipped pixel, with no
	// accent bleeding back into the previous row or the search field.
	c.my = layout.list.y + PALETTE_ROW_H - half
	draw(c, e)
	testing.expect_value(t, p.selected, 1)
	if surf := s.RenderReadPixels(c.renderer, nil); testing.expect(t, surf != nil) {
		defer s.DestroySurface(surf)
		x, y := i32(layout.list.x), i32(c.my)
		testing.expect(t, pixel_matches(surf, x, y - 1, c.theme.bg))
		testing.expect(t, pixel_matches(surf, x, y, c.theme.accent))
	}
	if #config(SIG_FRAME_BENCH, false) {
		samples: [360]i64
		for i in -20 ..< len(samples) {
			free_all(context.temp_allocator)
			ev.y = -0.83 if (i + 20) % 120 < 60 else 0.83
			start := time.tick_now()
			navigation_wheel(c, e, ev, {})
			draw(c, e)
			s.RenderPresent(c.renderer)
			if i >= 0 {samples[i] = time.duration_nanoseconds(time.tick_since(start))}
		}
		slice.sort(samples[:])
		fmt.printfln(
			"software 1440x900, scrolling palette, %d frames (ns) p50 %d p95 %d p99 %d max %d",
			len(samples),
			samples[179],
			samples[341],
			samples[356],
			samples[359],
		)
	}
	verify_palette_density(t, e.current)
}

// Exercise the real 2× rasterizer in the existing hidden SDL test lifetime.
// One trimmed physical pixel can be smaller than a pointer coordinate.
@(private)
verify_palette_density :: proc(t: ^testing.T, snapshot: ^Snapshot) {
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true) && configure_snapshot(&c, 1060, 680, 2)) {return}
	e := new(Editor)
	defer free(e)
	e.current = snapshot
	reindex(&e.grid, snapshot.project)
	defer delete(e.grid.rows)
	arrange_panels(&c, e)
	p := &e.palette
	palette_open(p)
	items := command_items(e)
	lay := palette_layout(&c, len(items))
	c.mx, c.my = lay.list.x + 30, lay.list.y
	draw(&c, e)
	capture :: proc(c: ^Canvas, b: Box) -> ^s.Surface {
		r := s.Rect{i32(2 * b.x), i32(2 * b.y), i32(2 * b.w), i32(2 * b.h)}
		return s.RenderReadPixels(c.renderer, &r)
	}
	top, bottom := capture(&c, lay.input), capture(&c, lay.footer)
	defer s.DestroySurface(top)
	defer s.DestroySurface(bottom)
	if !testing.expect(t, top != nil && bottom != nil) {return}
	when #config(SIG_PALETTE_HIDPI, "") != "" {
		testing.expect(t, screenshot(&c, #config(SIG_PALETTE_HIDPI, "")))
	}
	p.browsing = true
	limit := (len(items) - lay.visible) * PALETTE_ROW_H
	scroll_direct(&p.viewport, PALETTE_ROW_H - 0.5, limit)
	draw(&c, e)
	testing.expect_value(t, p.selected, 0)
	if image := capture(&c, lay.list); testing.expect(t, image != nil) {
		defer s.DestroySurface(image)
		testing.expect(t, pixel_matches(image, 0, 0, c.theme.accent))
		testing.expect(t, pixel_matches(image, 0, 1, c.theme.bg))
	}
	// The search line and the key guide must remain pixel-identical while
	// a partial row enters or leaves. In particular, never count fragments.
	for b, i in ([2]Box{lay.input, lay.footer}) {
		before := top if i == 0 else bottom
		after := capture(&c, b)
		if !testing.expect(t, after != nil) {return}
		defer s.DestroySurface(after)
		if !testing.expect(t, before.pitch == after.pitch && before.h == after.h) {return}
		n := before.pitch * before.h
		testing.expect(t, slice.equal(([^]byte)(before.pixels)[:n], ([^]byte)(after.pixels)[:n]))
	}
	// A later packet crosses several rows before the click. Hit-test what
	// was displayed, including the last physical pixel of the first row.
	scroll_direct(&p.viewport, 4 * PALETTE_ROW_H, limit)
	c.pressed = true
	action := draw(&c, e)
	testing.expect(t, action.op == items[0].action.op && p.viewport.offset == PALETTE_ROW_H - 0.5)
	c.pressed = false
	palette_input(p, "import")
	palette_move(p, items, 1)
	draw(&c, e)
	testing.expect(t, p.selected == 1 && p.scroll == 0 && p.viewport.offset == 0)
	when #config(SIG_PALETTE_QUERY, "") != "" {
		testing.expect(t, screenshot(&c, #config(SIG_PALETTE_QUERY, "")))
	}
}
