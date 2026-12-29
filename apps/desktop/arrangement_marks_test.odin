package main

import "../../src/model"
import "core:mem"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

// Independent note-by-note reference for the optimized interval union.
@(private = "file")
reference_marks :: proc(c: ^Canvas, p: ^model.Pattern, b: Box, x, width: int, col: u32) {
	if b.h < 6 || b.w < 4 {return}
	low, high := 127, 0
	for n in p.notes {low = min(low, n.key); high = max(high, n.key)}
	// In a single-pitch groove the lanes are sample IDs. Melodic
	// patterns use pitch so chords remain visible in the arrangement.
	rows: [8]string
	count := 0
	if low == high {
		for n in p.notes {
			found := false
			for id in rows[:count] {if id == n.sample {found = true; break}}
			if !found {rows[count] = n.sample; count += 1; if count == len(rows) {break}}
		}
	}
	for n in p.notes {
		xx := x + 5 + n.tick * max(1, width - 10) / p.length
		duration := n.duration if n.duration > 0 else STEP
		end := xx + max(2, (width - 10) * duration / p.length - 1)
		if end <= b.x || xx >= b.x + b.w {continue}
		xx = max(b.x, xx)
		yy := 0
		if low == high {
			for id, j in rows[:count] {if id == n.sample {yy = j; break}}
			yy = (b.h - 3) * yy / max(1, count - 1)
		} else {yy = (b.h - 3) * (high - n.key) / (high - low)}
		w := min(end, b.x + b.w) - xx
		fill(c, {xx, b.y + yy, w, 2 if b.h < 20 else 3}, col)
	}
}


// Draw reference and cached previews on adjacent strips of a real software
// canvas, then compare every pixel. Exercise unordered notes, overlapping
// spans, clipped sustains, pitch extremes and more than eight samples.
verify_arrangement_marks :: proc(t: ^testing.T, c: ^Canvas) {
	cache: Arrangement_Marks
	defer {delete(cache.patterns); delete(cache.storage)}
	defer c.scale = 1
	notes: [317]model.Note
	ids := [10]string{"a", "b", "c", "d", "e", "f", "g", "h", "i", "j"}
	pats := [1]model.Pattern{{length = model.BAR, notes = notes[:]}}
	project := model.Project {
		patterns = pats[:],
	}
	for drum in ([2]bool{false, true}) {
		for &n, i in notes {
			tick := i * 347 % model.BAR
			n = {
				sample   = ids[i % len(ids)],
				tick     = tick,
				key      = 60 if drum else i * 19 % 128,
				duration = min(i * 37 % 560, model.BAR - tick) if i % 3 != 0 else 0,
			}
		}
		notes[0].duration = model.BAR - 17
		reset_marks(&cache, &project)
		for scale in ([4]f32{1, 1.5, 2, 3}) {
			c.scale = scale
			for width, j in ([8]int{44, 45, 46, 259, 260, 261, 4096, 259}) {
				b := Box{9, 2, 301, 17 if j % 2 == 0 else 48}
				origin := 5 if j < 4 else -width / 2
				col := c.theme.dim if j % 3 == 0 else c.theme.accent
				fill(c, {0, 0, 320, 128}, c.theme.panel)
				reference_marks(c, &pats[0], b, origin, width, col)
				b.y += 64
				pattern_marks(c, &cache, 0, &pats[0], b, origin, width, col)
				rect := s.Rect{0, 0, i32(320 * scale), i32(128 * scale)}
				image := s.RenderReadPixels(c.renderer, &rect)
				if !testing.expect(t, image != nil) {return}
				defer s.DestroySurface(image)
				n := int(image.pitch) * int(image.h) / 2
				data := ([^]byte)(image.pixels)[:2 * n]
				testing.expectf(
					t,
					string(data[:n]) == string(data[n:]),
					"Drums %t, scale %.1f, width %d",
					drum,
					scale,
					width,
				)
			}
		}
	}
}

@(test)
arrangement_marks_storage :: proc(t: ^testing.T) {
	notes := make([]model.Note, model.MAX_NOTES)
	defer delete(notes)
	for &n, i in notes {
		n = {
			sample   = "one",
			tick     = len(notes) - i - 1,
			key      = 127,
			duration = 1,
		}
	}
	patterns := [1]model.Pattern{{length = len(notes), notes = notes}}
	p := model.Project {
		patterns = patterns[:],
	}
	cache: Arrangement_Marks
	defer {delete(cache.patterns); delete(cache.storage)}
	reset_marks(&cache, &p)
	// A maximal row of reverse-ordered onsets exercises both the offset
	// bound and the sort. Zoom changes and invalidations reuse storage.
	{
		context.allocator = mem.panic_allocator()
		context.temp_allocator = mem.panic_allocator()
		for width in ([6]int{300, 301, 302, 777, 86, 4 * model.MAX_NOTES + 10}) {
			project_marks(&cache.patterns[0][width % MARK_WIDTHS], &patterns[0], width)
		}
	}
	entry := &cache.patterns[0][(4 * model.MAX_NOTES + 10) % MARK_WIDTHS]
	testing.expect_value(t, int(entry.offset[1]), model.MAX_NOTES)
	testing.expect_value(t, len(cache.storage), MARK_WIDTHS * model.MAX_NOTES)
	storage := raw_data(cache.storage)
	patterns[0].notes = notes[:1]
	reset_marks(&cache, &p)
	testing.expect(t, raw_data(cache.storage) == storage)
	for variant in cache.patterns[0] {
		testing.expect(t, variant.width == 0 && len(variant.spans) == 1)
	}
}

@(test)
arrangement_marks_revision :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-marks-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	if !testing.expect(t, e.grid.pattern != nil) {return}
	for expected, i in ([5]int{0, 480, 0, 480, 480}) {
		switch i {
		case 0, 1:
			op := "note.insert" if i == 0 else "note.update"
			edit(
				e,
				note_cmd(
					op,
					"preview",
					e.grid.pattern.id,
					e.current.project.samples[0].id,
					{expected, 60, 100, 120},
				),
			)
		case 2:
			dispatch(e, {op = .Undo})
		case 3:
			dispatch(e, {op = .Redo})
		case 4:
			testing.expect(t, refresh(e, true))
		}
		p := e.grid.pattern
		if !testing.expect(
			t,
			p != nil && len(p.notes) == 1 && p.notes[0].tick == expected,
		) {return}
		for width in 170 ..= 172 {
			shape := &e.marks.patterns[0][width % MARK_WIDTHS]
			testing.expect_value(t, shape.width, 0)
			project_marks(shape, p, width)
			testing.expect_value(t, shape.spans[0].left, 5 + expected * (width - 10) / p.length)
		}
	}
}
