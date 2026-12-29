package main

import "../../src/preferences"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

Font :: enum {
	Small,
	Body,
	Title,
	Digits,
	Bold,
	Caption,
	Brand,
}
SIZES :: [Font]int {
	.Small   = 11,
	.Body    = 12,
	.Title   = 13,
	.Digits  = 18,
	.Bold    = 12,
	.Caption = 12,
	.Brand   = 17,
}

TEXT_SLOTS :: 1024
TEXT_BUCKETS :: 2048
TEXT_MASK :: TEXT_BUCKETS - 1

Text_Slot :: struct {
	hash: u64,
	len:  i32,
	font: Font,
	prev: u16, // 1-based slot index; 0 = head/none
	next: u16, // 1-based slot index; 0 = tail/none
}

Canvas :: struct {
	theme:        preferences.Theme,
	ox, oy:       int,
	local:        bool,
	tab_end:      int,
	cursors:      [s.SystemCursor]^s.Cursor,
	cursor:       s.SystemCursor,
	window:       ^s.Window,
	icons:        Icon_Atlas,
	pressed:      bool,
	secondary:    bool,
	unified:      bool,
	chrome:       Chrome_State,
	wheel:        Wheel_Gesture,
	renderer:     ^s.Renderer,
	vsync:        bool,
	typography:   ^ttf.TextEngine,
	fonts:        [Font]^ttf.Font,
	text:         [TEXT_SLOTS]^ttf.Text,
	text_meta:    [TEXT_SLOTS]Text_Slot,
	text_buckets: [TEXT_BUCKETS]u16,
	text_count:   int,
	lru_head:     u16,
	lru_tail:     u16,
	labels:       int,
	w, h:         int,
	scale:        f32,
	mx, my:       int,
}

@(private = "file")
read_canvas_size :: proc(c: ^Canvas) -> bool {
	w, h, pw, ph: i32
	if !s.GetWindowSize(c.window, &w, &h) ||
	   !s.GetRenderOutputSize(c.renderer, &pw, &ph) {return false}
	c.w, c.h = int(w), int(h)
	if w < 1060 || h < 680 || pw <= 0 || ph <= 0 {return false}
	c.scale = f32(pw) / f32(w)
	return true
}

// Window coordinates are logical points. Rasterize both geometry and fonts
// directly at physical resolution, including after a move between displays.
resize_canvas :: proc(c: ^Canvas) -> bool {
	prev := c.scale
	if !read_canvas_size(c) {return false}
	if abs(c.scale - prev) > 0.001 {
		sizes := SIZES
		for font, i in c.fonts {
			if font != nil && !ttf.SetFontSize(font, f32(sizes[i]) * c.scale) {return false}
		}
	}
	c.labels = 0
	return true
}

desktop_hints :: proc() {
	s.SetHint(s.HINT_APP_NAME, "Sig")
	// SDL registers AppleMomentumScrollSupported during video startup.
	// After Init the default has already been installed for this process.
	when ODIN_OS == .Darwin {s.SetHint(s.HINT_MAC_SCROLL_MOMENTUM, "1")}
}

open_canvas :: proc(c: ^Canvas, hidden: bool) -> bool {
	c.theme = preferences.theme_default()
	flags := s.WindowFlags{.HIGH_PIXEL_DENSITY, .RESIZABLE}
	if hidden {flags += {.HIDDEN}}
	w, h := i32(1440), i32(900)
	bounds: s.Rect
	if !hidden && s.GetDisplayUsableBounds(s.GetPrimaryDisplay(), &bounds) {
		w = clamp(bounds.w - 32, 1060, w)
		h = clamp(bounds.h - 54, 680, h)
	}
	c.window = s.CreateWindow("Sig", w, h, flags)
	if c.window == nil {return false}
	s.SetWindowMinimumSize(c.window, 1060, 680)
	c.renderer = s.CreateRenderer(c.window, nil)
	if c.renderer == nil {return false}
	if !hidden {c.vsync = s.SetRenderVSync(c.renderer, 1)}
	c.typography = ttf.CreateRendererTextEngine(c.renderer)
	if c.typography == nil {return false}
	if !read_canvas_size(c) {return false}
	font_path := os.get_env("SIG_FONT", context.temp_allocator)
	if font_path == "" {
		// Portable distributions keep the type collection with the application.
		// A compiled store path is only usable on the development host.
		if dir, err := os.get_executable_directory(context.temp_allocator); err == nil {
			when ODIN_OS == .Darwin {
				resource := fmt.tprintf("%s/../Resources/Inter.ttc", dir)
				if os.exists(resource) {font_path = resource}
			}
			if font_path == "" {
				bundled := fmt.tprintf("%s/Inter.ttc", dir)
				if os.exists(bundled) {font_path = bundled}
			}
		}
		if font_path == "" {font_path = #config(SIG_FONT, "")}
	}
	file := strings.clone_to_cstring(font_path, context.temp_allocator)
	// These face indices belong to the pinned Inter 4.1 collection.
	// Keep custom single-face files usable via SIG_FONT.
	collection := strings.has_suffix(font_path, "Inter.ttc")
	properties := s.CreateProperties()
	defer s.DestroyProperties(properties)
	if !s.SetStringProperty(properties, ttf.PROP_FONT_CREATE_FILENAME_STRING, file) {return false}
	sizes := SIZES
	for &font, i in c.fonts {
		size := f32(sizes[i]) * c.scale
		face: i64
		#partial switch i {
		case .Digits:
			face = 10 // Medium
		case .Title, .Bold:
			face = 12 // SemiBold
		case .Brand:
			face = 14 // Bold
		}
		if collection {
			if !s.SetFloatProperty(properties, ttf.PROP_FONT_CREATE_SIZE_FLOAT, size) ||
			   !s.SetNumberProperty(
					   properties,
					   ttf.PROP_FONT_CREATE_FACE_NUMBER,
					   face,
				   ) {return false}
			font = ttf.OpenFontWithProperties(properties)
		} else {
			font = ttf.OpenFont(file, size)
			if font != nil && face >= 12 {ttf.SetFontStyle(font, {.BOLD})}
		}
		if font == nil {return false}
		ttf.SetFontHinting(font, .LIGHT)
	}
	return resize_canvas(c)
}

close_canvas :: proc(c: ^Canvas) {
	if c.cursor != .DEFAULT {_ = s.SetCursor(s.GetDefaultCursor())}
	for &cur in c.cursors {if cur != nil {s.DestroyCursor(cur); cur = nil}}
	release_chrome(c)
	if c.icons.texture != nil {s.DestroyTexture(c.icons.texture); c.icons = {}}
	for &label in c.text {if label != nil {ttf.DestroyText(label); label = nil}}
	for &font in c.fonts {if font != nil {ttf.CloseFont(font); font = nil}}
	if c.typography != nil {ttf.DestroyRendererTextEngine(c.typography); c.typography = nil}
	if c.renderer != nil {s.DestroyRenderer(c.renderer); c.renderer = nil}
	if c.window != nil {s.DestroyWindow(c.window); c.window = nil}
	c.text_buckets = {}
	c.text_meta = {}
	c.text_count = 0
	c.lru_head = 0
	c.lru_tail = 0
	c.labels = 0
}

@(private)
px_span :: proc(pos, size: int, scale: f32) -> (start, extent: f32) {
	p0 := math.round(f32(pos) * scale)
	p1 := math.round(f32(pos + size) * scale)
	return p0, max(0, p1 - p0)
}

fill :: proc(c: ^Canvas, b: Box, color: u32) {
	if b.w <= 0 || b.h <= 0 {return}
	x, w := px_span(b.x - c.ox, b.w, c.scale)
	y, h := px_span(b.y - c.oy, b.h, c.scale)
	r := s.FRect{x, y, max(1, w), max(1, h)}
	s.SetRenderDrawColor(c.renderer, u8(color >> 16), u8(color >> 8), u8(color), 255)
	s.RenderFillRect(c.renderer, &r)
}

@(private = "file")
hash_label :: proc(font: Font, str: string) -> u64 {
	h: u64 = 14695981039346656037
	h = (h ~ u64(font)) * 1099511628211
	for i in 0 ..< len(str) {
		h = (h ~ u64(str[i])) * 1099511628211
	}
	return h
}

@(private = "file")
lru_remove :: proc(c: ^Canvas, slot: int) {
	m := &c.text_meta[slot]
	if m.prev != 0 {
		c.text_meta[m.prev - 1].next = m.next
	} else {
		c.lru_head = m.next
	}
	if m.next != 0 {
		c.text_meta[m.next - 1].prev = m.prev
	} else {
		c.lru_tail = m.prev
	}
	m.prev = 0
	m.next = 0
}

@(private = "file")
lru_push_front :: proc(c: ^Canvas, slot: int) {
	id := u16(slot + 1)
	m := &c.text_meta[slot]
	m.prev = 0
	m.next = c.lru_head
	if c.lru_head != 0 {
		c.text_meta[c.lru_head - 1].prev = id
	} else {
		c.lru_tail = id
	}
	c.lru_head = id
}

@(private = "file")
bucket_insert :: proc(c: ^Canvas, slot: int) {
	b := int(c.text_meta[slot].hash & TEXT_MASK)
	for c.text_buckets[b] != 0 {
		b = (b + 1) & TEXT_MASK
	}
	c.text_buckets[b] = u16(slot + 1)
}

@(private = "file")
bucket_remove :: proc(c: ^Canvas, slot: int) {
	id := u16(slot + 1)
	b := int(c.text_meta[slot].hash & TEXT_MASK)
	for c.text_buckets[b] != 0 {
		if c.text_buckets[b] == id {
			hole := b
			next := (hole + 1) & TEXT_MASK
			for c.text_buckets[next] != 0 {
				other := int(c.text_buckets[next] - 1)
				home := int(c.text_meta[other].hash & TEXT_MASK)
				if ((hole - home) & TEXT_MASK) < ((next - home) & TEXT_MASK) {
					c.text_buckets[hole] = c.text_buckets[next]
					hole = next
				}
				next = (next + 1) & TEXT_MASK
			}
			c.text_buckets[hole] = 0
			return
		}
		b = (b + 1) & TEXT_MASK
	}
}

@(private = "file")
acquire_text :: proc(c: ^Canvas, font: Font, str: string) -> ^ttf.Text {
	if c.typography == nil || c.fonts[font] == nil {return nil}
	h := hash_label(font, str)
	b := int(h & TEXT_MASK)
	for c.text_buckets[b] != 0 {
		slot := int(c.text_buckets[b] - 1)
		m := c.text_meta[slot]
		t := c.text[slot]
		if m.hash == h &&
		   m.font == font &&
		   int(m.len) == len(str) &&
		   t != nil &&
		   t.text != nil &&
		   string(cstring(t.text)) == str {
			if c.lru_head != u16(slot + 1) {
				lru_remove(c, slot)
				lru_push_front(c, slot)
			}
			return t
		}
		b = (b + 1) & TEXT_MASK
	}

	slot: int
	t: ^ttf.Text
	if c.text_count < TEXT_SLOTS {
		t = ttf.CreateText(c.typography, c.fonts[font], raw_data(str), uint(len(str)))
		if t == nil {return nil}
		slot = c.text_count
		c.text[slot] = t
		c.text_count += 1
	} else {
		slot = int(c.lru_tail - 1)
		t = c.text[slot]
		lru_remove(c, slot)
		bucket_remove(c, slot)
		if !ttf.SetTextString(t, raw_data(str), uint(len(str))) {
			bucket_insert(c, slot)
			lru_push_front(c, slot)
			return nil
		}
		if ttf.GetTextFont(t) != c.fonts[font] {
			ttf.SetTextFont(t, c.fonts[font])
		}
	}
	c.text_meta[slot] = {
		hash = h,
		len  = i32(len(str)),
		font = font,
	}
	bucket_insert(c, slot)
	lru_push_front(c, slot)
	return t
}

// Key shaped SDL_ttf text objects by (font, content) in a fixed 1024-slot LRU
// cache so view switches and dynamic UI reuse glyphs without per-frame heap work.
measure_width :: proc(c: ^Canvas, font: Font, str: string) -> int {
	if str == "" {return 0}
	if c != nil && c.fonts[font] != nil && c.scale > 0 {
		w, h: i32
		if ttf.GetStringSize(c.fonts[font], raw_data(str), len(str), &w, &h) {
			return int(math.ceil(f32(w) / c.scale))
		}
	}
	return len(str) * 7
}

// Use the shaped text already in the renderer cache for static captions.
// This also keeps shortcut and tab sizing tied to the actual display font.
caption_width :: proc(c: ^Canvas, font: Font, title: string) -> int {
	if title == "" {return 0}
	if c != nil && c.typography != nil && c.fonts[font] != nil && c.scale > 0 {
		if t := acquire_text(c, font, title); t != nil {
			w, h: i32
			if ttf.GetTextSize(t, &w, &h) {return int(math.ceil(f32(w) / c.scale))}
		}
	}
	return measure_width(c, font, title)
}

// SDL_ttf returns the byte count of the prefix that fits at this density.
@(private)
fitted_label :: proc(c: ^Canvas, b: Box, title: string, ink: u32, font: Font) {
	if b.w <= 0 || title == "" {return}
	if caption_width(c, font, title) > b.w && c.fonts[font] != nil {
		w := max(1, b.w - measure_width(c, font, "…"))
		n: uint
		if ttf.MeasureString(
			c.fonts[font],
			raw_data(title),
			len(title),
			i32(f32(w) * c.scale),
			nil,
			&n,
		) {
			label(c, b, fmt.tprintf("%s…", title[:n]), ink, font)
			return
		}
	}
	label(c, b, title, ink, font)
}

label :: proc(c: ^Canvas, b: Box, str: string, color: u32, font: Font = .Body, center := false) {
	if b.w <= 0 || b.h <= 0 || str == "" {return}
	t := acquire_text(c, font, str)
	if t == nil {return}
	c.labels += 1
	ttf.SetTextColor(t, u8(color >> 16), u8(color >> 8), u8(color), 255)
	w, h: i32
	ttf.GetTextSize(t, &w, &h)
	x0, cw := px_span(b.x - c.ox, b.w, c.scale)
	y0, ch := px_span(b.y - c.oy, b.h, c.scale)
	cw, ch = max(1, cw), max(1, ch)
	clip := s.Rect{i32(x0), i32(y0), i32(cw), i32(ch)}
	x := x0
	if center {x += max(0, math.floor((cw - f32(w)) * 0.5))}
	y := y0 + math.floor((ch - f32(h)) * 0.5)
	// Partially scrolled rows can already be clipped to their viewport.
	// An overlong caption may narrow that clip but must never erase it.
	outer: s.Rect
	nested := w > clip.w && s.RenderClipEnabled(c.renderer)
	if w > clip.w {
		if nested {
			s.GetRenderClipRect(c.renderer, &outer)
			intersection: s.Rect
			if !s.GetRectIntersection(outer, clip, &intersection) {return}
			clip = intersection
		}
		s.SetRenderClipRect(c.renderer, &clip)
	}
	ttf.DrawRendererText(t, x, y)
	if nested {s.SetRenderClipRect(c.renderer, &outer)} else if w > clip.w {s.SetRenderClipRect(c.renderer, nil)}
}

tint :: proc(a, b: u32, fraction: int) -> u32 {
	n := u32(clamp(fraction, 0, 100))
	r := ((a >> 16) * (100 - n) + (b >> 16) * n) / 100
	g := (((a >> 8) & 255) * (100 - n) + ((b >> 8) & 255) * n) / 100
	return r << 16 | g << 8 | (((a & 255) * (100 - n) + (b & 255) * n) / 100)
}

track_color :: proc(c: ^Canvas, i: int) -> u32 {return(
		c.theme.tracks[max(0, i) % len(c.theme.tracks)] \
	)}

inset :: proc(b: Box, n: int) -> Box {return {b.x + n, b.y + n, b.w - 2 * n, b.h - 2 * n}}

point :: proc(c: ^Canvas, x, y: f32, color: u32) -> s.Vertex {
	return {
		position = {(x - f32(c.ox)) * c.scale, (y - f32(c.oy)) * c.scale},
		color = {f32(color >> 16) / 255, f32((color >> 8) & 255) / 255, f32(color & 255) / 255, 1},
	}
}

tri :: proc(c: ^Canvas, x0, y0, x1, y1, x2, y2: int, color: u32) {
	v := [3]s.Vertex {
		point(c, f32(x0), f32(y0), color),
		point(c, f32(x1), f32(y1), color),
		point(c, f32(x2), f32(y2), color),
	}
	s.RenderGeometry(c.renderer, nil, &v[0], 3, nil, 0)
}

line :: proc(c: ^Canvas, x0, y0, x1, y1: int, color: u32, w: f32 = 1.5) {
	a, b, x, y := f32(x0), f32(y0), f32(x1), f32(y1)
	dx, dy := x - a, y - b
	d := w * 0.5 / max(0.01, math.sqrt(dx * dx + dy * dy))
	u, v := dy * d, -dx * d
	pts := [4]s.Vertex {
		point(c, a + u, b + v, color),
		point(c, x + u, y + v, color),
		point(c, x - u, y - v, color),
		point(c, a - u, b - v, color),
	}
	indices := [6]i32{0, 1, 2, 2, 3, 0}
	s.RenderGeometry(c.renderer, nil, &pts[0], 4, &indices[0], 6)
}

// The Dock icon is rendered separately from the small UI glyphs.
write_iconset :: proc(folder: string) -> bool {
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	if !s.Init({.VIDEO}) {return false}
	defer s.Quit()
	theme := preferences.theme_default()
	for size in ([7]int{16, 32, 64, 128, 256, 512, 1024}) {
		surface := s.CreateSurface(i32(size), i32(size), .RGBA32)
		if surface == nil {return false}
		defer s.DestroySurface(surface)

		// Sample a 128 pt master at each resolution. Filter both the outline
		// and the slanted strokes over a physical pixel, even at Finder sizes.
		scale := f32(size) / 128
		for row in 0 ..< size {
			offset := row * int(surface.pitch)
			pixels := ([^]u8)(surface.pixels)[offset:offset + size * 4]
			y := (f32(row) + 0.5) / scale - 64
			base := tint(theme.hover, theme.bg, int(y + 52))
			ink := tint(theme.accent, theme.caution, int(12 - y * 0.5))
			for col in 0 ..< size {
				x := (f32(col) + 0.5) / scale - 64
				a, b := max(abs(x) - 29, 0), max(abs(y) - 29, 0)
				edge := 23 - math.sqrt(a * a + b * b)
				alpha := clamp(0.5 + edge * scale, 0, 1)
				dist := f32(128)
				for h, j in ([5]f32{7, 19, 32, 17, 6}) {
					u := x - f32(j - 2) * 15 + 0.18 * y
					v := max(abs(y) - h, 0)
					dist = min(dist, math.sqrt(u * u + v * v))
				}
				rim := tint(base, theme.soft, int(55 * clamp(1.5 - edge, 0, 1)))
				color := tint(rim, ink, int(100 * (0.5 + (4.8 - dist) * scale)))
				pixels[col * 4 + 0] = u8(color >> 16)
				pixels[col * 4 + 1] = u8(color >> 8)
				pixels[col * 4 + 2] = u8(color)
				pixels[col * 4 + 3] = u8(alpha * 255)
			}
		}
		if !s.SavePNG(surface, fmt.ctprintf("%s/%d.png", folder, size)) {return false}
	}
	return true
}
