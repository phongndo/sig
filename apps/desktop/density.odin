package main

import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

@(private = "file")
SNAPSHOT_MIN_W :: 1060
@(private = "file")
SNAPSHOT_MIN_H :: 680
@(private = "file")
SNAPSHOT_MAX_W :: 4096
@(private = "file")
SNAPSHOT_MAX_H :: 4096

// Reconfigure an already-opened hidden software canvas for high-DPI snapshot
// rendering at logical (width, height) and integer scale 1..3. Draws into a
// physical (width*scale x height*scale) target texture read by screenshot() /
// RenderReadPixels(). The previous target texture is destroyed on reconfigure,
// and close_canvas() frees the active target via DestroyRenderer().
configure_snapshot :: proc(c: ^Canvas, width, height, scale: int) -> bool {
	if c == nil || c.window == nil || c.renderer == nil {return false}
	if !(.HIDDEN in s.GetWindowFlags(c.window)) {return false}
	renderer_name := s.GetRendererName(c.renderer)
	if renderer_name == nil || string(renderer_name) != "software" {return false}
	if width < SNAPSHOT_MIN_W ||
	   height < SNAPSHOT_MIN_H ||
	   width > SNAPSHOT_MAX_W ||
	   height > SNAPSHOT_MAX_H {return false}
	if scale < 1 || scale > 3 {return false}

	pw, ph := i32(width * scale), i32(height * scale)
	prev_target, has_prev := s.GetRenderTarget(c.renderer).?
	reuse := false
	if has_prev && prev_target != nil {
		cw, ch: i32
		if s.GetCurrentRenderOutputSize(c.renderer, &cw, &ch) && cw == pw && ch == ph {
			reuse = true
		}
	}

	target: ^s.Texture =
		prev_target if reuse else s.CreateTexture(c.renderer, .RGBA32, .TARGET, pw, ph)
	if target == nil {return false}

	prev_scale := c.scale
	new_scale := f32(scale)
	resized_fonts := false
	if abs(new_scale - prev_scale) > 0.001 {
		sizes := SIZES
		for font, i in c.fonts {
			if font == nil {continue}
			if !ttf.SetFontSize(font, f32(sizes[i]) * new_scale) {
				for rollback, j in c.fonts {
					if j == i {break}
					if rollback != nil {ttf.SetFontSize(rollback, f32(sizes[j]) * prev_scale)}
				}
				if !reuse {s.DestroyTexture(target)}
				return false
			}
		}
		resized_fonts = true
	}

	if !reuse {
		if !s.SetRenderTarget(c.renderer, target) {
			if resized_fonts {
				sizes := SIZES
				for font, i in c.fonts {
					if font != nil {ttf.SetFontSize(font, f32(sizes[i]) * prev_scale)}
				}
			}
			s.DestroyTexture(target)
			return false
		}
		if has_prev && prev_target != nil {s.DestroyTexture(prev_target)}
	}

	s.SetRenderClipRect(c.renderer, nil)
	s.SetRenderDrawColor(c.renderer, 0, 0, 0, 255)
	s.RenderClear(c.renderer)
	c.w = width
	c.h = height
	c.scale = new_scale
	c.labels = 0
	return true
}
