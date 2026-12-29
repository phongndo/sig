package main

import "../../src/model"
import "core:slice"

// UI-owned, one active project. At a fixed zoom the two rounded clip
// endpoints give floor(width) or ceil(width). A clip crossing the left
// edge can also lose a pixel because negative division truncates to zero.
// Index three consecutive widths modulo three, replacing entries in place
// as the window resizes. No project, texture, position or color is retained.
MARK_WIDTHS :: 3
Mark_Range :: struct {
	left, right: int,
}
Mark_Projection :: struct {
	spans:               []Mark_Range,
	offset:              [129]u32,
	rows, width, length: int,
}
Arrangement_Marks :: struct {
	patterns: [][MARK_WIDTHS]Mark_Projection,
	storage:  []Mark_Range,
}
#assert(model.MAX_NOTES <= max(u32))

// Every present, including undo, external reload and a same-revision
// project switch, invalidates the geometry. Reuse bounded backing storage.
reset_marks :: proc(cache: ^Arrangement_Marks, p: ^model.Project) {
	count := 0
	for pattern in p.patterns {count += len(pattern.notes)}
	if len(cache.patterns) < len(p.patterns) {
		n := min(model.MAX_ITEMS, max(len(p.patterns), 2 * len(cache.patterns)))
		delete(cache.patterns)
		cache.patterns = make([][MARK_WIDTHS]Mark_Projection, n)
	}
	if len(cache.storage) < MARK_WIDTHS * count {
		n := min(MARK_WIDTHS * model.MAX_NOTES, max(MARK_WIDTHS * count, 2 * len(cache.storage)))
		delete(cache.storage)
		cache.storage = make([]Mark_Range, n)
	}
	for &unused in cache.patterns[len(p.patterns):] {unused = {}}
	at := 0
	for pattern, i in p.patterns {
		for &entry in cache.patterns[i] {
			entry.width = 0
			entry.spans = cache.storage[at:at + len(pattern.notes)]
			at += len(pattern.notes)
		}
	}
}

@(private)
project_marks :: proc(entry: ^Mark_Projection, p: ^model.Pattern, width: int) {
	entry.width, entry.length = width, p.length
	low, high := 127, 0
	for n in p.notes {low = min(low, n.key); high = max(high, n.key)}
	// Group a single-pitch groove by its first eight distinct samples.
	// Later samples share row zero, preserving the compact preview.
	samples: [8]string
	count := 0
	entry.offset = {}
	for n in p.notes {
		row := high - n.key
		if low == high {row = sample_row(&samples, &count, n.sample)}
		entry.offset[row + 1] += 1
	}
	entry.rows = count if low == high else high - low + 1
	for row in 0 ..< entry.rows {entry.offset[row + 1] += entry.offset[row]}
	cursor := entry.offset
	unsorted: [128]bool
	for n in p.notes {
		row := high - n.key
		if low == high {row = sample_row(&samples, &count, n.sample)}
		x := 5 + n.tick * max(1, width - 10) / p.length
		duration := n.duration if n.duration > 0 else STEP
		i := int(cursor[row])
		entry.spans[i] = {x, x + max(2, (width - 10) * duration / p.length - 1)}
		if i > int(entry.offset[row]) && x < entry.spans[i - 1].left {unsorted[row] = true}
		cursor[row] += 1
	}
	// Notes can arrive in any order. Sort only out-of-order rows, then
	// compact the union of opaque spans into the same storage.
	written := 0
	for row in 0 ..< entry.rows {
		line := entry.spans[entry.offset[row]:entry.offset[row + 1]]
		if unsorted[row] {slice.sort_by(line, proc(a, b: Mark_Range) -> bool {return a.left < b.left})}
		first := written
		entry.offset[row] = u32(written)
		for span in line {
			if written > first && span.left <= entry.spans[written - 1].right {
				entry.spans[written - 1].right = max(entry.spans[written - 1].right, span.right)
			} else {entry.spans[written] = span; written += 1}
		}
	}
	entry.offset[entry.rows] = u32(written)
}

@(private = "file")
sample_row :: proc(ids: ^[8]string, count: ^int, sample: string) -> int {
	for id, i in ids[:count^] {if id == sample {return i}}
	if count^ == len(ids) {return 0}
	i := count^
	ids[i] = sample
	count^ += 1
	return i
}

pattern_marks :: proc(
	c: ^Canvas,
	cache: ^Arrangement_Marks,
	index: int,
	p: ^model.Pattern,
	b: Box,
	x, width: int,
	col: u32,
) {
	if b.h < 6 || b.w < 4 || width <= 0 || len(p.notes) == 0 {return}
	// Directly embedded canvases may supply a project without present().
	tmp: Mark_Projection
	entry := &tmp
	if index < len(cache.patterns) {entry = &cache.patterns[index][width % MARK_WIDTHS]}
	if len(entry.spans) != len(p.notes) {
		entry = &tmp
		entry.spans = make([]Mark_Range, len(p.notes), context.temp_allocator)
	}
	if entry.width != width || entry.length != p.length {project_marks(entry, p, width)}
	left, right := b.x - x, b.x + b.w - x
	for row in 0 ..< entry.rows {
		line := entry.spans[entry.offset[row]:entry.offset[row + 1]]
		if len(line) == 0 {continue}
		lo, hi := 0, len(line)
		if line[0].right <= left {
			for lo < hi {
				mid := (lo + hi) / 2
				if line[mid].right <= left {lo = mid + 1} else {hi = mid}
			}
		}
		y := b.y + (b.h - 3) * row / max(1, entry.rows - 1)
		for span in line[lo:] {
			if span.left >= right {break}
			xx := max(left, span.left)
			fill(c, {x + xx, y, min(right, span.right) - xx, 2 if b.h < 20 else 3}, col)
		}
	}
}
