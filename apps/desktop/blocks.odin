// The configuration owns the immutable description. This stack-local list
// of leaves lasts one draw, including hit testing. Nothing here calls Lua.
package main

import "../../src/blocks"
import "../../src/model"
import "core:sync"

@(private)
Block_Leaf :: struct {
	block: ^blocks.Block,
	box:   Box,
}

@(private)
Block_Layout :: struct {
	items:        [blocks.MAX_NODES]Block_Leaf,
	count, nodes: int,
}

@(private)
block_height :: proc(b: ^blocks.Block) -> int {
	if b.height > 0 {return b.height}
	#partial switch b.kind {
	case .Divider:
		return 1
	case .Space:
		return 8
	case .Button, .Control:
		return 28
	case .Meter:
		return 38
	}
	return 24
}

// Columns stack intrinsic heights, rows partition the fixed width by
// cumulative weight. Rounding never loses a pixel or overlaps a neighbor.
@(private)
place_block :: proc(layout_: ^Block_Layout, b: ^blocks.Block, x, y, w: int, depth := 1) -> int {
	if depth > blocks.MAX_DEPTH || layout_.nodes >= blocks.MAX_NODES {return 0}
	layout_.nodes += 1
	if b.kind != .Row && b.kind != .Column {
		h := block_height(b)
		layout_.items[layout_.count] = {b, {x, y, w, h}}
		layout_.count += 1
		return h
	}
	n := len(b.children)
	if n == 0 || n > blocks.MAX_NODES - layout_.nodes {return 0}
	gap := max(0, b.gap)
	h := 0
	if b.kind == .Column {
		for &child, i in b.children {
			if i > 0 {h += gap}
			h += place_block(layout_, &child, x, y + h, w, depth + 1)
		}
		return h
	}

	total := 0
	for &child in b.children {total += max(1, child.weight)}
	span := max(0, w - (n - 1) * gap)
	weight, left := 0, 0
	for &child, i in b.children {
		weight += max(1, child.weight)
		right := span * weight / total
		h = max(h, place_block(layout_, &child, x + left + i * gap, y, right - left, depth + 1))
		left = right
	}
	return h
}

@(private)
block_track :: proc(e: ^Editor) -> int {
	tracks := e.current.project.tracks
	if e.grid.track != nil {return model.index(tracks, e.grid.track.id)}
	return 0 if len(tracks) > 0 && e.grid.clip == nil else -1
}

// Relative drags preserve the initial value on press. Only the geometry is
// specific to these controls. Monitoring, cancel and commit use the same
// transport and mixer actions as the built-in editor.
block_motion :: proc(c: ^Canvas, e: ^Editor, d: ^Drag) -> bool {
	if !d.action.grip {return false}
	initial := d.action.delta
	#partial switch d.action.op {
	case .Tempo:
		// The shared tempo command takes whole BPM deltas. Clamp that
		// delta so a fractional starting tempo previews exactly what commits.
		bpm := clamp((d.y - c.my) / 2, (20_000 - initial) / 1000, (400_000 - initial) / 1000)
		d.value = initial + bpm * 1000
		return true
	case .Fader:
		d.value = clamp(initial + (d.y - c.my) * 2, -1200, 120)
	case .Pan:
		d.value = clamp(initial + c.mx - d.x, -100, 100)
	case:
		return false
	}
	if d.value == initial {
		sync.atomic_store(&e.current.mix_row, 0)
	} else {
		monitor_mix(e, d)
	}
	return true
}

draw_blocks :: proc(
	c: ^Canvas,
	e: ^Editor,
	a: ^Action,
	panel: ^blocks.Panel,
	offset: ^int,
) -> int {
	fill(c, {0, 0, c.w, c.h}, c.theme.panel)
	if panel == nil || e.current == nil || c.w <= 0 || c.h <= 0 {offset^ = 0; return 0}
	layout_: Block_Layout
	pad := panel.padding
	width := max(0, c.w - pad - max(pad, 3))
	height := 2 * pad + place_block(&layout_, &panel.root, pad, pad, width)
	limit := max(0, height - c.h)
	offset^ = clamp(offset^, 0, limit)
	track := block_track(e)
	phrases: Maybe(bool)
	for item in layout_.items[:layout_.count] {
		r := item.box
		r.y -= offset^
		if r.w <= 0 || r.y >= c.h || r.y + r.h <= 0 {continue}
		b := item.block
		switch b.kind {
		case .Space, .Row, .Column:
		case .Divider:
			fill(c, {r.x, r.y + r.h / 2, r.w, 1}, c.theme.rule)
		case .Label, .Heading:
			if r.h >= 14 {
				heading := b.kind == .Heading
				ink := block_ink(c, b, c.theme.fg if heading else c.theme.dim)
				label(c, r, b.text, ink, .Bold if heading else .Body)
			}
		case .Button:
			block_button(c, e, a, r, b, &phrases)
		case .Meter:
			block_meter(c, e, r, b, track)
		case .Readout, .Control:
			block_readout(c, e, a, r, b, track)
		}
	}
	if limit > 0 {
		h := min(c.h, max(8, c.h * c.h / height))
		fill(c, {c.w - 3, (c.h - h) * offset^ / limit, 2, h}, c.theme.keyline)
	}
	return limit
}
