package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

@(private)
surface_rgb :: proc(surf: ^s.Surface, x, y: i32) -> (r, g, b: u8) {
	a: u8
	s.ReadSurfacePixel(surf, x, y, &r, &g, &b, &a)
	return
}

// The graphics checks share the SDL lifetime of software_canvas. The
// Odin runner may otherwise initialize and quit global video on other threads.
paint_font_hinting_and_weights :: proc(t: ^testing.T, c: ^Canvas) {
	sizes := SIZES
	for font, i in c.fonts {
		testing.expect_value(t, ttf.GetFontHinting(font), ttf.Hinting.LIGHT)
		testing.expect_value(t, ttf.GetFontSize(font), f32(sizes[i]) * c.scale)
	}
	if strings.has_suffix(os.get_env("SIG_FONT", context.temp_allocator), "Inter.ttc") {
		testing.expect_value(t, string(ttf.GetFontStyleName(c.fonts[.Bold])), "SemiBold")
		testing.expect_value(t, string(ttf.GetFontStyleName(c.fonts[.Brand])), "Bold")
	}
}

paint_text_cache_keyed_and_lru :: proc(t: ^testing.T) {
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true), string(s.GetError())) {return}

	box := Box{10, 10, 120, 24}
	// Allocate strings via temp_allocator and wipe between frames to verify zero stale-string reliance.
	label(&c, box, fmt.tprintf("Track %d", 1), c.theme.fg, .Body)
	testing.expect(t, c.text[0] != nil)
	first_ptr := c.text[0]
	label(&c, box, fmt.tprintf("Track %d", 1), c.theme.fg, .Bold)
	testing.expect_value(t, c.text_count, 2)
	testing.expect(t, c.text[1] != nil && c.text[1] != first_ptr)
	free_all(context.temp_allocator)

	// Reversed / shifted draw order hits existing slots without growing cache or reallocating.
	testing.expect(t, resize_canvas(&c))
	label(&c, box, fmt.tprintf("Header %d", 9), c.theme.dim, .Title)
	label(&c, box, fmt.tprintf("Track %d", 1), c.theme.accent, .Bold)
	label(&c, box, fmt.tprintf("Track %d", 1), c.theme.warn, .Body)
	testing.expect_value(t, c.text_count, 3)
	testing.expect_value(t, c.labels, 3)
	testing.expect(t, c.text[0] == first_ptr)

	// Keep a hot anchor label alive while overflowing all 1024 slots to verify LRU eviction
	// (never dropping labels, preserving hot keys, maintaining hash table consistency).
	hot_key := "HOT-ANCHOR"
	label(&c, box, hot_key, c.theme.fg, .Caption)
	hot_slot := c.text_count - 1
	hot_ptr := c.text[hot_slot]

	for i in 0 ..< TEXT_SLOTS + 400 {
		free_all(context.temp_allocator)
		if i % 64 == 0 {
			label(&c, box, hot_key, c.theme.fg, .Caption)
		}
		label(&c, box, fmt.tprintf("unique-%04d", i), c.theme.fg, .Small)
	}
	testing.expect_value(t, c.text_count, TEXT_SLOTS)
	testing.expect(t, c.text[0] != nil)
	testing.expect(t, c.text[hot_slot] == hot_ptr)

	// Re-drawing the hot anchor and the most recent 200 unique strings must hit without evicting.
	before_head := c.lru_head
	for i in TEXT_SLOTS + 200 ..< TEXT_SLOTS + 400 {
		free_all(context.temp_allocator)
		label(&c, box, fmt.tprintf("unique-%04d", i), c.theme.fg, .Small)
	}
	label(&c, box, hot_key, c.theme.fg, .Caption)
	testing.expect_value(t, c.text_count, TEXT_SLOTS)
	testing.expect(t, c.text[hot_slot] == hot_ptr)
	testing.expect(t, int(c.lru_head - 1) == hot_slot)
	testing.expect(t, before_head != 0)

	// Verify bucket count matches exact TEXT_SLOTS and LRU chain has exact length TEXT_SLOTS.
	occupied := 0
	for b in c.text_buckets {
		if b != 0 {occupied += 1}
	}
	testing.expect_value(t, occupied, TEXT_SLOTS)
	chain := 0
	for cur := c.lru_head; cur != 0; cur = c.text_meta[cur - 1].next {
		chain += 1
		if !testing.expect(t, chain <= TEXT_SLOTS) {break}
	}
	testing.expect_value(t, chain, TEXT_SLOTS)
}

paint_square_edges_and_hidpi :: proc(t: ^testing.T) {
	// 2x physical surface (128x128 physical == 64x64 logical).
	surf := s.CreateSurface(128, 128, .RGBA32)
	if !testing.expect(t, surf != nil) {return}
	defer s.DestroySurface(surf)
	r := s.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) {return}
	defer s.DestroyRenderer(r)

	c := Canvas {
		renderer = r,
		scale    = 2.0,
	}
	// All four corners, down to the final physical pixel, must be opaque.
	s.SetRenderDrawColor(r, 0, 0, 0, 255)
	s.RenderClear(r)
	fill(&c, {10, 10, 40, 30}, 0xffffff)
	s.FlushRenderer(r)
	for y in ([6]i32{19, 20, 21, 78, 79, 80}) {
		for x in ([6]i32{19, 20, 21, 98, 99, 100}) {
			v, g, b := surface_rgb(surf, x, y)
			want: u8 = 255 if x >= 20 && x < 100 && y >= 20 && y < 80 else 0
			testing.expect(t, v == want && g == want && b == want)
		}
	}

	// Fractional DPI (1.5x): adjacent logical fills must meet with zero gap and zero overlap.
	c.scale = 1.5
	s.SetRenderDrawColor(r, 0, 0, 0, 255)
	s.RenderClear(r)
	fill(&c, {5, 10, 5, 10}, 0xff0000) // [round(7.5)=8 .. round(15.0)=15)
	fill(&c, {10, 10, 5, 10}, 0x00ff00) // [round(15.0)=15 .. round(22.5)=23)
	s.FlushRenderer(r)
	lr, lg, _ := surface_rgb(surf, 14, 18)
	rr, rg, _ := surface_rgb(surf, 15, 18)
	testing.expect(t, lr == 255 && lg == 0)
	testing.expect(t, rr == 0 && rg == 255)

}
