package main

import "core:math"
import s "vendor:sdl3"

// One 20-point view box for each pictogram. Compute edge coverage once per
// backing scale. The renderer tints the same alpha masks for every control.
Icon :: enum {
	Command,
	Search,
	Workspace,
	Expand,
	Collapse,
	Close,
	Play,
	Pause,
	Stop,
	Back,
	Loop,
	Undo,
	Redo,
	Export,
	Plus,
	Minus,
	Folder,
	Left,
	Right,
	Up,
	Down,
	Grid,
	Piano,
	Mix,
	Arrange,
	Sample,
	Repeat,
	Fork,
	Trash,
	Check,
	Link,
	Swap,
	Eye,
	Route,
	Clock,
	File,
	Gear,
	Power,
	FitTime,
	Scissors,
	Record,
	Recording,
	Metronome,
	Freeze,
	Crossfade,
}

// Center all controls on the same 20 pt tile. The standard stroke runs
// between -7 and +7 pt. Dense outlines inset by a quarter or half point,
// while isolated diagonals and curves can extend a little farther. Solid
// transport marks use a common 14 pt cap height with optical compensation
// for the heavier square. These metrics are independent of the hit area.
ICON_SIZE :: 20
ICON_EDGE :: f32(7)
ICON_STROKE :: f32(1.5)
Icon_Atlas :: struct {
	texture: ^s.Texture,
	pixels:  int,
}

@(private = "file")
stroke_distance :: proc(x, y, x0, y0, x1, y1: f32) -> f32 {
	dx, dy := x1 - x0, y1 - y0
	u := clamp(((x - x0) * dx + (y - y0) * dy) / max(0.0001, dx * dx + dy * dy), 0, 1)
	a, b := x - x0 - dx * u, y - y0 - dy * u
	return math.sqrt(a * a + b * b)
}

@(private = "file")
icon_distance :: proc(i: Icon, x0, y: f32) -> f32 {
	x := x0
	edge :: ICON_EDGE
	stroke :: ICON_STROKE / 2
	ax, ay := abs(x), abs(y)
	rect :: proc(x, y, a, b: f32) -> f32 {return max(abs(x) - a, abs(y) - b)}
	circle :: proc(x, y, r: f32) -> f32 {return math.sqrt(x * x + y * y) - r}
	seg :: stroke_distance
	switch i {
	case .Command:
		// Four tangent three-quarter circles around a single interlocked grid.
		r :: f32(2.25)
		arm :: edge - 2 * r
		a, b := ax - arm - r, ay - arm - r
		if a > 0 || b > 0 {return abs(circle(a, b, r)) - stroke}
		return min(abs(ax - arm), abs(ay - arm)) - stroke
	case .Search:
		return min(abs(circle(x + 1.5, y + 1.5, 5.25)), seg(x, y, 2.25, 2.25, edge, edge)) - stroke
	case .Workspace:
		return(
			min(
				abs(rect(x, y, edge - 0.25, 5.75)),
				max(abs(x + 2), ay - 5.5),
				max(-x - 2, abs(y), x - 6.5),
			) -
			stroke \
		)
	case .Expand:
		return max(3 - min(ax, ay), abs(max(ax, ay) - edge)) - stroke
	case .FitTime:
		return(
			min(
				max(abs(ax - edge), ay - 5.75),
				seg(ax, ay, 1.5, 2.75, 4.25, 0),
				max(ay, ax - 4.0),
			) -
			stroke \
		)
	case .Collapse:
		return max(max(ax, ay) - edge, abs(min(ax, ay) - 3)) - stroke
	case .Close:
		return seg(ax, ay, 0, 0, 5.5, 5.5) - stroke
	case .Play:
		return max(-x - 4.75, (ay + (x - 8) * (edge / 12.75)) * 0.876)
	case .Record:
		return abs(circle(x, y, 6.25)) - stroke
	case .Recording:
		return circle(x, y, 6.5)
	case .Crossfade:
		return min(seg(ax, ay, 0, 0, 4, 4.75), seg(ax, ay, 4, 4.75, edge, 4.75)) - stroke
	case .Freeze:
		// Mirror a vertical arm and its sixty-degree rotation into six tips.
		return(
			min(
				seg(ax, ay, 0, 0, 0, edge),
				seg(ax, ay, 0, 0, 6.06, 3.5),
				seg(ax, ay, 0, 3.65, 2.05, 5.55),
				seg(ax, ay, 3.16, 1.83, 3.78, 4.55),
				seg(ax, ay, 3.16, 1.83, 5.83, 1.00),
			) -
			stroke \
		)
	case .Metronome:
		// Trapezoid, foot and swinging pendulum. Leave space around the
		// top of the arm so it reads as a metronome at toolbar density.
		body := min(
			seg(ax, y, 1.5, -6.75, 6, 6.5),
			seg(ax, y, 0, 6.5, 6, 6.5),
			seg(ax, y, 0, -6.75, 1.5, -6.75),
		)
		arm := seg(x, y, -1, 3.25, 6.75, -6.5)
		return min(body, arm, seg(x, y, 3.05, -4.2, 5.9, -2.1)) - stroke
	case .Pause:
		return rect(ax - 3.5, y, ICON_STROKE, edge)
	case .Stop:
		return rect(x, y, edge - ICON_STROKE, edge - ICON_STROKE)
	case .Back:
		return min(
			rect(x + 6.5, y, stroke, edge),
			max(x - 6, (ay - (x + 4.5) * (edge / 10.5)) * 0.832),
		)
	case .Loop, .Swap:
		yy := ay - 3.75
		if y < 0 {x = -x}
		if i == .Swap {
			return(
				min(seg(x, yy, -edge, 0, edge, 0), seg(x, abs(yy), 4.25, 2.75, edge, 0)) -
				stroke \
			)
		}
		q := min(seg(x, yy, -edge, 0, 6, 0), seg(x, yy, -edge, -2.25, -edge, 0))
		return min(q, seg(x, abs(yy), 4, 3, edge, 0)) - stroke
	case .Undo, .Redo:
		if i == .Redo {x = -x}
		q := min(seg(x, y, -edge, -2.5, 2.5, -2.5), seg(x, abs(y + 2.5), -3, 4, -edge, 0))
		bend := abs(circle(x - 2.5, y - 1.75, 4.25))
		return min(q, max(2.5 - x, bend), seg(x, y, -1, 6, 2.5, 6)) - stroke
	case .Export:
		q := min(seg(x, y, 0, -edge, 0, 2), seg(ax, y, 0, -edge, 4, -3))
		return min(q, max(1.5 - y, abs(max(ax, y + 0.5) - 6.5))) - stroke
	case .Plus, .Minus:
		bar := rect(x, y, edge, stroke)
		return min(bar, rect(x, y, stroke, edge)) if i == .Plus else bar
	case .Left, .Right:
		return seg(x if i == .Right else -x, ay, -2.75, 5.5, 2.75, 0) - stroke
	case .Up, .Down:
		return seg(ax, y if i == .Down else -y, 5.5, -2.75, 0, 2.75) - stroke
	case .Grid:
		return min(rect(ax - 5.5, ay - 3, 1.75, 2), rect(x, ay - 3, 1.75, 2))
	case .Piano:
		k := min(abs(rect(x, y, edge, 5.5)), rect(ax - 2.5, y, 0, 5))
		return min(k - stroke, rect(ax - 2.5, y + 3, 1.4, 3))
	case .Mix:
		return min(
			rect(x, y, stroke, edge),
			rect(ax - 5.5, y, stroke, edge),
			rect(x, y - 3, 2.25, ICON_STROKE),
			rect(ax - 5.5, y + 3, 2.25, ICON_STROKE),
		)
	case .Arrange:
		return min(
			rect(x + 2, y + 5, 5.5, 1.25),
			rect(x - 3.5, y, 4, 1.25),
			rect(x + 2.5, y - 5, 5, 1.25),
		)
	case .Sample:
		return min(
			rect(ax - edge, y, stroke, 2),
			rect(x + 3.5, y, stroke, edge),
			rect(x, y, stroke, 4),
			rect(x - 3.5, y, stroke, 5.5),
		)
	case .Repeat:
		return(
			min(
				abs(rect(x - 2, y - 2, 5, 5)),
				max(min(x - 0.5, y - 0.5), abs(rect(x + 2, y + 2, 5, 5)), min(x + 3, y + 3)),
			) -
			stroke \
		)
	case .Link, .Fork:
		a, b := (x - y) * 0.707107, (x + y) * 0.707107
		loop := abs(circle(max(abs(abs(a) - 4.75) - 1.75, 0), b, 2.5))
		if i == .Fork {return min(max(1.8 - abs(a), loop), rect(a, b, 0, 7.75)) - stroke}
		return min(max(min(3.5 - abs(a), 1.5 - abs(b)), loop), rect(a, b, 4, 0)) - stroke
	case .Scissors:
		x -= 0.5 // Balance the two handles against the open blades.
		handles := abs(circle(x + 4.75, ay - 4.5, 2.25))
		blades := min(seg(x, y, -3.15, 2.9, edge, -6.25), seg(x, -y, -3.15, 2.9, edge, -6.25))
		return min(handles, blades) - stroke
	case .Trash:
		return(
			min(
				rect(x, y + 4.5, edge, 0),
				rect(x, y + edge, 2.25, 0),
				max(-y - 2, abs(rect(x, y, 5, 6.5))),
				rect(ax - 1.75, y + 0.25, 0, 3.25),
			) -
			stroke \
		)
	case .Check:
		return min(seg(x, y, -6.5, 0, -2, 4.5), seg(x, y, -2, 4.5, 6.5, -5)) - stroke
	case .Folder:
		return(
			min(
				abs(rect(x, y - 1, edge, 5)),
				seg(x, y, -edge, -6.5, -2.75, -6.5),
				seg(x, y, -2.75, -6.5, -0.25, -4),
				seg(x, y, -edge, -6.5, -edge, -4),
			) -
			stroke \
		)
	case .File:
		return(
			min(abs(rect(x, y, 5.5, edge)), rect(x, y + 2, 2.5, 0), rect(x, y - 1, 2.5, 0)) -
			stroke \
		)
	case .Eye:
		return min(abs(circle(x, ay + 3, 8)) - stroke, circle(x, y, 2.25))
	case .Route:
		return(
			min(
				seg(x, y, -edge, -6, -1, -6),
				seg(x, y, -1, -6, -1, 4),
				seg(x, y, -1, 4, 6.5, 4),
				seg(x, abs(y - 4), 3.5, 3, 6.5, 0),
			) -
			stroke \
		)
	case .Clock:
		return(
			min(abs(circle(x, y, edge)), seg(x, y, 0, 0, 0, -4.5), seg(x, y, 0, 0, 3, 2)) -
			stroke \
		)
	case .Gear:
		return(
			min(
				abs(circle(x, y, 5.25)),
				abs(circle(x, y, 2)),
				rect(ax - 6.25, y, 0.75, 0.5),
				rect(x, ay - 6.25, 0.5, 0.75),
				rect((ax - ay) * 0.707107, (ax + ay) * 0.707107 - 6.25, 0.5, 0.75),
			) -
			stroke \
		)
	case .Power:
		return(
			min(max(min(2.5 - ax, -y), abs(circle(x, y - 1, 6))), seg(x, y, 0, -edge, 0, 0)) -
			stroke \
		)
	}
	unreachable()
}

// Integrate coverage over the four quadrants of edge pixels. Interior
// and exterior pixels take one distance evaluation. This runs once when
// the display scale changes, so controls share identical cached masks.
@(private = "file")
icon_alpha :: proc(glyph: Icon, x, y, scale: f32) -> u8 {
	d := icon_distance(glyph, x, y) * scale
	if d >= 0.75 {return 0}
	if d <= -0.75 {return 255}
	offset := 0.25 / scale
	coverage := f32(0)
	for dy in ([2]f32{-offset, offset}) {
		for dx in ([2]f32{-offset, offset}) {
			coverage += clamp(0.5 - icon_distance(glyph, x + dx, y + dy) * (2 * scale), 0, 1)
		}
	}
	return u8(coverage * (255.0 / 4) + 0.5)
}

@(private = "file")
make_atlas :: proc(c: ^Canvas, n: int) -> bool {
	width := len(Icon) * n
	mask := make([][4]u8, width * n)
	defer delete(mask)
	scale := f32(n) / ICON_SIZE
	for glyph in Icon {
		for y in 0 ..< n {
			for x in 0 ..< n {
				u := (f32(x) + 0.5) / scale - ICON_SIZE / 2
				v := (f32(y) + 0.5) / scale - ICON_SIZE / 2
				mask[y * width + int(glyph) * n + x] = {
					255,
					255,
					255,
					icon_alpha(glyph, u, v, scale),
				}
			}
		}
	}
	texture := s.CreateTexture(c.renderer, .RGBA32, .STATIC, i32(width), i32(n))
	if texture == nil {return false}
	if !s.UpdateTexture(texture, nil, raw_data(mask), i32(width * 4)) ||
	   !s.SetTextureBlendMode(texture, s.BLENDMODE_BLEND) ||
	   !s.SetTextureScaleMode(texture, .NEAREST) {
		s.DestroyTexture(texture)
		return false
	}
	if c.icons.texture != nil {s.DestroyTexture(c.icons.texture)}
	c.icons = {texture, n}
	return true
}

icon :: proc(c: ^Canvas, b: Box, i: Icon, col: u32) {
	if c.renderer == nil || b.w < 1 || b.h < 1 {return}
	n := clamp(int(math.round(c.scale * ICON_SIZE)), 10, 80)
	if c.icons.pixels != n && !make_atlas(c, n) {return}
	// Snap the center only after resolving both physical edges. An odd
	// logical button width is exactly centerable on a 2x display.
	x, w := px_span(b.x - c.ox, b.w, c.scale)
	y, h := px_span(b.y - c.oy, b.h, c.scale)
	side := f32(n)
	src := s.FRect{f32(int(i) * n), 0, side, side}
	dst := s.FRect{x + math.floor((w - side) * 0.5), y + math.floor((h - side) * 0.5), side, side}
	s.SetTextureColorMod(c.icons.texture, u8(col >> 16), u8(col >> 8), u8(col))
	s.RenderTexture(c.renderer, c.icons.texture, &src, &dst)
}
