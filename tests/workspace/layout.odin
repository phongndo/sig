package workspace_test

import ws "../../src/workspace"
import "core:testing"

@(private = "file")
rects_overlap :: proc(a, b: ws.Rect) -> bool {
	if a.w <= 0 || a.h <= 0 || b.w <= 0 || b.h <= 0 {return false}
	return a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h
}

@(private = "file")
verify_tiling :: proc(t: ^testing.T, l: ^ws.Layout, bounds: ws.Rect) {
	safe := ws.Rect{max(0, bounds.x), max(0, bounds.y), max(0, bounds.w), max(0, bounds.h)}
	testing.expect_value(t, l.bounds, safe)
	rects: [ws.MAX_NODES]ws.Rect
	count := 0
	area := 0
	for i in 0 ..< l.group_count {
		r := l.groups[i].rect
		testing.expect(t, r.x >= safe.x && r.y >= safe.y && r.w >= 0 && r.h >= 0)
		testing.expect(t, r.x + r.w <= safe.x + safe.w && r.y + r.h <= safe.y + safe.h)
		area += r.w * r.h
		rects[count] = r
		count += 1
	}
	for i in 0 ..< l.splitter_count {
		r := l.splitters[i].rect
		testing.expect(t, r.x >= safe.x && r.y >= safe.y && r.w >= 0 && r.h >= 0)
		testing.expect(t, r.x + r.w <= safe.x + safe.w && r.y + r.h <= safe.y + safe.h)
		area += r.w * r.h
		rects[count] = r
		count += 1
	}
	testing.expect_value(t, area, safe.w * safe.h)
	for i in 0 ..< count {
		for j in i + 1 ..< count {
			testing.expect(t, !rects_overlap(rects[i], rects[j]))
		}
	}
}

@(test)
default_and_composition :: proc(t: ^testing.T) {
	w := ws.default_workspace()
	testing.expect(t, ws.valid(&w))
	for p in ws.Panel {
		_, _, ok := ws.find(&w, p)
		testing.expect_value(t, ok, int(p) < ws.BUILTIN_COUNT)
	}

	mins := [ws.Panel]ws.Size {
		.Arrangement = {400, 180},
		.Sequencer   = {400, 220},
		.Roll        = {400, 220},
		.Mixer       = {400, 220},
		.Sounds      = {220, 120},
		.Spectrum    = {220, 90},
		.Keyboard    = {220, 70},
		.Custom1 ..= .Custom8             = {140, 80},
		.Inspector   = {220, 120},
	}
	bounds := ws.Rect{0, 60, 1440, 818}
	l := ws.arrange(&w, bounds, mins, 1)
	verify_tiling(t, &l, bounds)
	testing.expect_value(t, l.group_count, 6) // 4 sidebar leaves + Arrangement + tabbed editor group
	testing.expect_value(t, l.splitter_count, 5)

	// Left sidebar order: Sounds above Spectrum above Keyboard above Inspector, all left of Arrangement.
	testing.expect(
		t,
		l.panel_rects[.Sounds].y + l.panel_rects[.Sounds].h < l.panel_rects[.Spectrum].y + 2,
	)
	testing.expect(
		t,
		l.panel_rects[.Spectrum].y + l.panel_rects[.Spectrum].h < l.panel_rects[.Keyboard].y + 2,
	)
	testing.expect(
		t,
		l.panel_rects[.Keyboard].y + l.panel_rects[.Keyboard].h < l.panel_rects[.Inspector].y + 2,
	)
	testing.expect(
		t,
		l.panel_rects[.Sounds].x + l.panel_rects[.Sounds].w <= l.panel_rects[.Arrangement].x,
	)
	// Arrangement sits above tabbed Sequencer/Roll/Mixer group.
	testing.expect(
		t,
		l.panel_rects[.Arrangement].y + l.panel_rects[.Arrangement].h <=
		l.panel_rects[.Sequencer].y,
	)
	testing.expect_value(t, l.panel_rects[.Sequencer], l.panel_rects[.Roll])
	testing.expect_value(t, l.panel_rects[.Sequencer], l.panel_rects[.Mixer])

	// Min sizes strictly respected when viewport can fit them.
	for p in ws.Panel {
		if !l.visible[p] {continue}
		r := l.panel_rects[p]
		testing.expect(t, r.w >= mins[p].w && r.h >= mins[p].h)
	}

	// Sequencer is active tab initially; activate switches cleanly.
	ni, _, ok := ws.find(&w, .Sequencer)
	testing.expect(t, ok && w.nodes[ni].active == .Sequencer)
	testing.expect(t, ws.activate(&w, .Mixer))
	testing.expect_value(t, w.nodes[ni].active, ws.Panel.Mixer)

	// Arbitrary composition from single panel.
	custom := ws.single(.Mixer)
	testing.expect(t, ws.valid(&custom))
	testing.expect(t, !ws.hide(&custom, .Mixer)) // cannot hide last panel
	testing.expect(t, ws.dock(&custom, .Spectrum, .Mixer, .Left))
	testing.expect(t, ws.dock(&custom, .Roll, .Mixer, .Top))
	testing.expect(t, ws.dock(&custom, .Sequencer, .Roll, .Center))
	testing.expect(t, ws.valid(&custom))
	cl := ws.arrange(&custom, {0, 0, 1280, 720}, {}, 2)
	verify_tiling(t, &cl, {0, 0, 1280, 720})
	testing.expect_value(t, cl.group_count, 3)
	testing.expect(
		t,
		cl.panel_rects[.Spectrum].x + cl.panel_rects[.Spectrum].w <= cl.panel_rects[.Roll].x,
	)
	testing.expect(
		t,
		cl.panel_rects[.Roll].y + cl.panel_rects[.Roll].h <= cl.panel_rects[.Mixer].y,
	)
}

@(test)
dock_hide_resize_and_hit_split :: proc(t: ^testing.T) {
	w := ws.default_workspace()
	bounds := ws.Rect{0, 0, 1060, 680}
	mins := [ws.Panel]ws.Size {
		.Arrangement = {300, 140},
		.Sequencer   = {300, 140},
		.Roll        = {300, 140},
		.Mixer       = {300, 140},
		.Sounds      = {180, 100},
		.Spectrum    = {180, 80},
		.Keyboard    = {180, 60},
		.Custom1 ..= .Custom8             = {140, 80},
		.Inspector   = {180, 100},
	}

	// Tear a tab (.Mixer) out of its group onto the right edge of its own sibling (.Sequencer).
	testing.expect(t, ws.dock(&w, .Mixer, .Sequencer, .Right))
	testing.expect(t, ws.valid(&w))
	l := ws.arrange(&w, bounds, mins, 4)
	verify_tiling(t, &l, bounds)
	testing.expect(
		t,
		l.panel_rects[.Sequencer].x + l.panel_rects[.Sequencer].w < l.panel_rects[.Mixer].x,
	)

	// Hit-test every splitter at its center and with padding, then resize via ratio_for_position.
	for i in 0 ..< l.splitter_count {
		sp := l.splitters[i]
		cx := sp.rect.x + sp.rect.w / 2
		cy := sp.rect.y + sp.rect.h / 2
		hit_node, hit_axis, ok := ws.hit_split(&l, cx, cy, 2)
		testing.expect(t, ok && hit_node == sp.node && hit_axis == sp.axis)
		new_ratio := ws.ratio_for_position(sp, cx + 40, cy + 40)
		testing.expect(t, ws.resize_split(&w, sp.node, new_ratio))
	}
	testing.expect(t, ws.valid(&w))

	// Extreme ratios still respect min sizes and strict tiling.
	for i in 0 ..< l.splitter_count {
		testing.expect(t, ws.resize_split(&w, l.splitters[i].node, 0))
	}
	l0 := ws.arrange(&w, bounds, mins, 1)
	verify_tiling(t, &l0, bounds)
	for p in ws.Panel {
		if l0.visible[p] {
			testing.expect(t, l0.panel_rects[p].w >= mins[p].w && l0.panel_rects[p].h >= mins[p].h)
		}
	}

	// Tight viewport smaller than sum of minimums degrades cleanly with non-negative tiling.
	tiny := ws.Rect{-10, -5, 200, 150}
	lt := ws.arrange(&w, tiny, mins, 2)
	verify_tiling(t, &lt, tiny)

	// Zero-thickness splitter still hits via padding and preserves group_at coverage.
	l_zero := ws.arrange(&w, bounds, mins, 0)
	verify_tiling(t, &l_zero, bounds)
	sp0 := l_zero.splitters[0]
	hit_n, _, ok0 := ws.hit_split(&l_zero, sp0.rect.x, sp0.rect.y + sp0.rect.h / 2, 3)
	testing.expect(t, ok0 && hit_n == sp0.node)
	gi, gok := ws.group_at(&l_zero, l_zero.groups[0].rect.x + 1, l_zero.groups[0].rect.y + 1)
	testing.expect(t, gok && gi == 0)

	// Hide every panel down to the last, verify last cannot be hidden, then re-dock all.
	for p in ws.Panel {
		if p == .Arrangement || int(p) >= ws.BUILTIN_COUNT {continue}
		testing.expect(t, ws.hide(&w, p))
		testing.expect(t, ws.valid(&w))
	}
	testing.expect(t, !ws.hide(&w, .Arrangement))
	testing.expect(t, !ws.activate(&w, .Mixer)) // hidden panel cannot be activated
	testing.expect(t, ws.dock(&w, .Mixer, .Arrangement, .Right))
	testing.expect(t, ws.valid(&w))
}

@(test)
repeated_operations_stress :: proc(t: ^testing.T) {
	w := ws.default_workspace()
	edges := [5]ws.Edge{.Center, .Left, .Right, .Top, .Bottom}
	mins := [ws.Panel]ws.Size {
		.Arrangement = {120, 80},
		.Sequencer   = {120, 80},
		.Roll        = {120, 80},
		.Mixer       = {120, 80},
		.Sounds      = {100, 60},
		.Inspector   = {100, 60},
		.Spectrum    = {100, 60},
		.Keyboard    = {100, 60},
		.Custom1 ..= .Custom8             = {140, 80},
	}

	// Deterministic pseudo-random sequence of 400 dock/hide/activate/resize ops.
	state: u64 = 0x9e3779b97f4a7c15
	next := proc(s: ^u64) -> int {
		s^ = s^ * 6364136223846793005 + 1442695040888963407
		return int((s^ >> 33) & 0x7fffffff)
	}
	for step in 0 ..< 400 {
		op := next(&state) % 4
		p := ws.Panel(next(&state) % ws.PANEL_COUNT)
		target := ws.Panel(next(&state) % ws.PANEL_COUNT)
		edge := edges[next(&state) % len(edges)]
		switch op {
		case 0:
			ws.dock(&w, p, target, edge)
		case 1:
			ws.hide(&w, p)
		case 2:
			ws.activate(&w, p)
		case 3:
			idx := next(&state) % ws.MAX_NODES
			ratio := next(&state) % (ws.RATIO_SCALE + 1)
			ws.resize_split(&w, idx, ratio)
		}
		if !testing.expect(t, ws.valid(&w)) {return}
		if step % 20 == 0 {
			l := ws.arrange(&w, {0, 0, 1440, 900}, mins, 1)
			verify_tiling(t, &l, {0, 0, 1440, 900})
		}
	}
}

@(test)
invalid_and_cyclic_inputs :: proc(t: ^testing.T) {
	// Empty/uninitialized workspace is invalid.
	empty := ws.Workspace {
		root = ws.NONE,
	}
	testing.expect(t, !ws.valid(&empty))
	testing.expect(t, !ws.dock(&empty, .Mixer, .Arrangement, .Right))
	testing.expect_value(t, ws.arrange(&empty, {0, 0, 800, 600}).group_count, 0)

	// Self-loop cycle.
	cyc := ws.Workspace {
		root = 0,
	}
	cyc.nodes[0] = {
		kind   = .Split,
		axis   = .Horizontal,
		ratio  = 5000,
		first  = 0,
		second = 1,
	}
	cyc.nodes[1] = {
		kind = .Leaf,
		tab_count = 1,
		active = .Mixer,
		tabs = {0 = .Mixer},
	}
	testing.expect(t, !ws.valid(&cyc))
	_, _, found := ws.find(&cyc, .Arrangement) // must terminate without hanging
	testing.expect(t, !found)

	// 2-node mutual cycle.
	cyc2 := ws.Workspace {
		root = 0,
	}
	cyc2.nodes[0] = {
		kind   = .Split,
		axis   = .Horizontal,
		ratio  = 5000,
		first  = 1,
		second = 2,
	}
	cyc2.nodes[1] = {
		kind   = .Split,
		axis   = .Vertical,
		ratio  = 5000,
		first  = 0,
		second = 2,
	}
	cyc2.nodes[2] = {
		kind = .Leaf,
		tab_count = 1,
		active = .Sounds,
		tabs = {0 = .Sounds},
	}
	testing.expect(t, !ws.valid(&cyc2))

	// Shared child (DAG).
	dag := ws.Workspace {
		root = 0,
	}
	dag.nodes[0] = {
		kind   = .Split,
		axis   = .Horizontal,
		ratio  = 5000,
		first  = 1,
		second = 1,
	}
	dag.nodes[1] = {
		kind = .Leaf,
		tab_count = 1,
		active = .Sounds,
		tabs = {0 = .Sounds},
	}
	testing.expect(t, !ws.valid(&dag))

	// Duplicate panel across two leaves.
	dup := ws.Workspace {
		root = 0,
	}
	dup.nodes[0] = {
		kind   = .Split,
		axis   = .Horizontal,
		ratio  = 5000,
		first  = 1,
		second = 2,
	}
	dup.nodes[1] = {
		kind = .Leaf,
		tab_count = 1,
		active = .Roll,
		tabs = {0 = .Roll},
	}
	dup.nodes[2] = {
		kind = .Leaf,
		tab_count = 1,
		active = .Roll,
		tabs = {0 = .Roll},
	}
	testing.expect(t, !ws.valid(&dup))

	// Active panel not in leaf's tabs.
	bad_active := ws.single(.Arrangement)
	bad_active.nodes[0].active = .Mixer
	testing.expect(t, !ws.valid(&bad_active))

	// Out-of-range ratio and unreachable orphan node.
	w := ws.default_workspace()
	testing.expect(t, !ws.resize_split(&w, w.root, -1))
	testing.expect(t, !ws.resize_split(&w, w.root, ws.RATIO_SCALE + 1))
	testing.expect(t, !ws.dock(&w, .Arrangement, .Arrangement, .Left))
	testing.expect(t, ws.dock(&w, .Arrangement, .Arrangement, .Center))

	orphan := ws.single(.Arrangement)
	orphan.nodes[5] = {
		kind = .Leaf,
		tab_count = 1,
		active = .Mixer,
		tabs = {0 = .Mixer},
	}
	testing.expect(t, !ws.valid(&orphan))
}
