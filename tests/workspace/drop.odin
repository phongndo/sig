package workspace_test

import ws "../../src/workspace"
import "core:testing"

@(test)
drop_target_zones_and_symmetry :: proc(t: ^testing.T) {
	w := ws.single(.Arrangement)
	bounds := ws.Rect{100, 200, 400, 200}
	l := ws.arrange(&w, bounds, {}, 1)

	// Exact 25% horizontal bands: [100..199] Left, [200..399] Center, [400..499] Right (at y = 300).
	p, e, r, ok := ws.drop_target(&l, 100, 300)
	testing.expect(t, ok)
	testing.expect_value(t, p, ws.Panel.Arrangement)
	testing.expect_value(t, e, ws.Edge.Left)
	testing.expect_value(t, r, ws.Rect{100, 200, 200, 200})

	_, e, _, ok = ws.drop_target(&l, 199, 300)
	testing.expect(t, ok)
	testing.expect_value(t, e, ws.Edge.Left)

	_, e, r, ok = ws.drop_target(&l, 200, 300)
	testing.expect(t, ok)
	testing.expect_value(t, e, ws.Edge.Center)
	testing.expect_value(t, r, bounds)

	_, e, _, ok = ws.drop_target(&l, 399, 300)
	testing.expect(t, ok)
	testing.expect_value(t, e, ws.Edge.Center)

	_, e, r, ok = ws.drop_target(&l, 400, 300)
	testing.expect(t, ok)
	testing.expect_value(t, e, ws.Edge.Right)
	testing.expect_value(t, r, ws.Rect{300, 200, 200, 200})

	_, e, _, ok = ws.drop_target(&l, 499, 300)
	testing.expect(t, ok)
	testing.expect_value(t, e, ws.Edge.Right)

	// Exact 25% vertical bands: [200..249] Top, [250..349] Center, [350..399] Bottom (at x = 300).
	_, e, r, ok = ws.drop_target(&l, 300, 200)
	testing.expect(t, ok)
	testing.expect_value(t, e, ws.Edge.Top)
	testing.expect_value(t, r, ws.Rect{100, 200, 400, 100})

	_, e, _, ok = ws.drop_target(&l, 300, 249)
	testing.expect(t, ok)
	testing.expect_value(t, e, ws.Edge.Top)

	_, e, _, ok = ws.drop_target(&l, 300, 250)
	testing.expect(t, ok)
	testing.expect_value(t, e, ws.Edge.Center)

	_, e, _, ok = ws.drop_target(&l, 300, 349)
	testing.expect(t, ok)
	testing.expect_value(t, e, ws.Edge.Center)

	_, e, r, ok = ws.drop_target(&l, 300, 350)
	testing.expect(t, ok)
	testing.expect_value(t, e, ws.Edge.Bottom)
	testing.expect_value(t, r, ws.Rect{100, 300, 400, 100})

	_, e, _, ok = ws.drop_target(&l, 300, 399)
	testing.expect(t, ok)
	testing.expect_value(t, e, ws.Edge.Bottom)

	// Outside bounds misses cleanly.
	_, _, _, ok = ws.drop_target(&l, 99, 300)
	testing.expect(t, !ok)
	_, _, _, ok = ws.drop_target(&l, 500, 300)
	testing.expect(t, !ok)
	_, _, _, ok = ws.drop_target(&l, 300, 199)
	testing.expect(t, !ok)
	_, _, _, ok = ws.drop_target(&l, 300, 400)
	testing.expect(t, !ok)

	// Odd dimensions: Left + Right and Top + Bottom still partition exact rect.
	odd := ws.Rect{0, 0, 101, 51}
	lo := ws.arrange(&w, odd, {}, 1)
	_, el, rl, okl := ws.drop_target(&lo, 0, 25)
	_, er, rr, okr := ws.drop_target(&lo, 100, 25)
	testing.expect(t, okl && okr && el == .Left && er == .Right)
	testing.expect_value(t, rl.x + rl.w, rr.x)
	testing.expect_value(t, rl.w + rr.w, odd.w)

	_, et, rt, okt := ws.drop_target(&lo, 50, 0)
	_, eb, rb, okb := ws.drop_target(&lo, 50, 50)
	testing.expect(t, okt && okb && et == .Top && eb == .Bottom)
	testing.expect_value(t, rt.y + rt.h, rb.y)
	testing.expect_value(t, rt.h + rb.h, odd.h)
}

@(test)
drop_target_normalized_inverted_aspect_and_degenerate :: proc(t: ^testing.T) {
	w := ws.single(.Mixer)

	// Wide 4:1 vs tall 1:4 (inverted aspect ratio): corner diagonal stays aspect-normalized.
	wide := ws.arrange(&w, {0, 0, 400, 100}, {}, 1)
	tall := ws.arrange(&w, {0, 0, 100, 400}, {}, 1)

	// (20, 10) in 400x100: nx = 20.5/400 (5.1%) < ny = 10.5/100 (10.5%) -> Left (despite 10px < 20px).
	_, ew1, _, okw1 := ws.drop_target(&wide, 20, 10)
	testing.expect(t, okw1)
	testing.expect_value(t, ew1, ws.Edge.Left)

	// Transposed (10, 20) in 100x400: ny = 20.5/400 (5.1%) < nx = 10.5/100 (10.5%) -> Top.
	_, et1, _, okt1 := ws.drop_target(&tall, 10, 20)
	testing.expect(t, okt1)
	testing.expect_value(t, et1, ws.Edge.Top)

	// Bottom-right mirror: (379, 89) in wide -> Right; (89, 379) in tall -> Bottom.
	_, ew2, _, okw2 := ws.drop_target(&wide, 379, 89)
	testing.expect(t, okw2)
	testing.expect_value(t, ew2, ws.Edge.Right)

	_, et2, _, okt2 := ws.drop_target(&tall, 89, 379)
	testing.expect(t, okt2)
	testing.expect_value(t, et2, ws.Edge.Bottom)

	// Tiny 1x1 and 2x2 rects stay Center and never produce zero-width/height previews.
	tiny1 := ws.arrange(&w, {5, 5, 1, 1}, {}, 1)
	_, e1, r1, ok1 := ws.drop_target(&tiny1, 5, 5)
	testing.expect(t, ok1)
	testing.expect_value(t, e1, ws.Edge.Center)
	testing.expect_value(t, r1, ws.Rect{5, 5, 1, 1})

	tiny2 := ws.arrange(&w, {0, 0, 2, 2}, {}, 1)
	_, e2, r2, ok2 := ws.drop_target(&tiny2, 0, 0)
	testing.expect(t, ok2)
	testing.expect_value(t, e2, ws.Edge.Center)
	testing.expect_value(t, r2, ws.Rect{0, 0, 2, 2})

	// Nil and malformed/inverted Layout rects fail cleanly.
	_, _, _, ok_nil := ws.drop_target(nil, 0, 0)
	testing.expect(t, !ok_nil)

	bad := ws.Layout {
		group_count = 1,
	}
	bad.groups[0] = {
		node = 0,
		rect = {10, 10, -40, 20},
		tabs = {0 = .Mixer},
		tab_count = 1,
		active = .Mixer,
	}
	_, _, _, ok_bad := ws.drop_target(&bad, 0, 15)
	testing.expect(t, !ok_bad)

	// Splitter gap between groups misses drop_target cleanly.
	split_w := ws.single(.Sounds)
	testing.expect(t, ws.dock(&split_w, .Arrangement, .Sounds, .Right))
	ls := ws.arrange(&split_w, {0, 0, 404, 200}, {}, 4)
	sp := ls.splitters[0].rect
	_, _, _, ok_sp := ws.drop_target(&ls, sp.x + 1, sp.y + 10)
	testing.expect(t, !ok_sp)
}

@(test)
reorder_tab_nested_and_active_preservation :: proc(t: ^testing.T) {
	// Nested workspace with a 4-tab group inside a deep split hierarchy.
	w := ws.default_workspace()
	testing.expect(t, ws.dock(&w, .Spectrum, .Sequencer, .Center))
	testing.expect(t, ws.activate(&w, .Roll))
	testing.expect(t, ws.valid(&w))

	ni, idx, ok := ws.find(&w, .Sequencer)
	testing.expect(t, ok && idx == 0)
	testing.expect_value(t, w.nodes[ni].tab_count, 4)
	testing.expect_value(t, w.nodes[ni].active, ws.Panel.Roll)
	// Initial order: [Sequencer, Roll, Mixer, Spectrum].

	// Move inactive tab forward: Sequencer 0 -> 2 => [Roll, Mixer, Sequencer, Spectrum].
	testing.expect(t, ws.reorder_tab(&w, .Sequencer, 2))
	testing.expect(t, ws.valid(&w))
	ni2, idx2, ok2 := ws.find(&w, .Sequencer)
	testing.expect(t, ok2 && ni2 == ni && idx2 == 2)
	testing.expect_value(t, w.nodes[ni].active, ws.Panel.Roll)
	testing.expect_value(t, w.nodes[ni].tabs[0], ws.Panel.Roll)
	testing.expect_value(t, w.nodes[ni].tabs[1], ws.Panel.Mixer)
	testing.expect_value(t, w.nodes[ni].tabs[2], ws.Panel.Sequencer)
	testing.expect_value(t, w.nodes[ni].tabs[3], ws.Panel.Spectrum)

	// Move active tab forward: Roll 0 -> 3 => [Mixer, Sequencer, Spectrum, Roll].
	testing.expect(t, ws.reorder_tab(&w, .Roll, 3))
	testing.expect(t, ws.valid(&w))
	testing.expect_value(t, w.nodes[ni].active, ws.Panel.Roll)
	testing.expect_value(t, w.nodes[ni].tabs[0], ws.Panel.Mixer)
	testing.expect_value(t, w.nodes[ni].tabs[1], ws.Panel.Sequencer)
	testing.expect_value(t, w.nodes[ni].tabs[2], ws.Panel.Spectrum)
	testing.expect_value(t, w.nodes[ni].tabs[3], ws.Panel.Roll)

	// Move inactive tab backward: Spectrum 2 -> 0 => [Spectrum, Mixer, Sequencer, Roll].
	testing.expect(t, ws.reorder_tab(&w, .Spectrum, 0))
	testing.expect(t, ws.valid(&w))
	testing.expect_value(t, w.nodes[ni].active, ws.Panel.Roll)
	testing.expect_value(t, w.nodes[ni].tabs[0], ws.Panel.Spectrum)
	testing.expect_value(t, w.nodes[ni].tabs[1], ws.Panel.Mixer)
	testing.expect_value(t, w.nodes[ni].tabs[2], ws.Panel.Sequencer)
	testing.expect_value(t, w.nodes[ni].tabs[3], ws.Panel.Roll)

	// No-op move returns true and preserves layout rects.
	l_before := ws.arrange(&w, {0, 0, 1440, 900}, {}, 1)
	testing.expect(t, ws.reorder_tab(&w, .Mixer, 1))
	l_after := ws.arrange(&w, {0, 0, 1440, 900}, {}, 1)
	testing.expect_value(t, l_before.panel_rects, l_after.panel_rects)

	// Single-tab group accepts 0 and rejects out-of-bounds.
	testing.expect(t, ws.reorder_tab(&w, .Arrangement, 0))
	testing.expect(t, !ws.reorder_tab(&w, .Arrangement, 1))
	testing.expect(t, !ws.reorder_tab(&w, .Arrangement, -1))

	// Hidden panel, out-of-bounds index, and invalid/nil workspace fail without mutation.
	testing.expect(t, ws.hide(&w, .Keyboard))
	snapshot := w
	testing.expect(t, !ws.reorder_tab(&w, .Keyboard, 0))
	testing.expect(t, !ws.reorder_tab(&w, .Roll, -1))
	testing.expect(t, !ws.reorder_tab(&w, .Roll, 4))
	testing.expect(t, !ws.reorder_tab(nil, .Roll, 0))
	testing.expect_value(t, w, snapshot)
}

@(test)
preview_matches_actual_arrange_and_guards_inverted :: proc(t: ^testing.T) {
	w := ws.default_workspace()
	bounds := ws.Rect{0, 38, 1440, 840}
	mins := [ws.Panel]ws.Size {
		.Arrangement = {400, 180},
		.Sequencer   = {400, 200},
		.Roll        = {400, 200},
		.Mixer       = {400, 200},
		.Sounds      = {220, 120},
		.Spectrum    = {220, 90},
		.Keyboard    = {220, 70},
		.Custom1 ..= .Custom8             = {140, 80},
		.Inspector   = {220, 120},
	}

	// Verify trial preview matches real dock + arrange across all edges and leaves w untouched.
	cases := [5]struct {
		panel, target: ws.Panel,
		edge:          ws.Edge,
	} {
		{.Mixer, .Sequencer, .Right}, // tear tab out onto its own group sibling
		{.Spectrum, .Arrangement, .Bottom}, // move nested sidebar leaf into right stack
		{.Keyboard, .Inspector, .Center}, // collapse sibling split -> expanded group rect
		{.Sounds, .Arrangement, .Top}, // move top-left leaf above Arrangement
		{.Arrangement, .Arrangement, .Center}, // self-center no-op
	}
	before := w
	for tc in cases {
		got, ok := ws.preview(&w, tc.panel, tc.target, tc.edge, bounds, mins, 2)
		testing.expect(t, ok)
		testing.expect_value(t, w, before)

		expected_w := w
		testing.expect(t, ws.dock(&expected_w, tc.panel, tc.target, tc.edge))
		expected_l := ws.arrange(&expected_w, bounds, mins, 2)
		testing.expect_value(t, got, expected_l.panel_rects[tc.panel])
	}

	// Collapse/expand proof: merging direct sibling Spectrum into Sounds expands across both.
	l_cur := ws.arrange(&w, bounds, mins, 2)
	merged, ok := ws.preview(&w, .Spectrum, .Sounds, .Center, bounds, mins, 2)
	testing.expect(t, ok)
	testing.expect_value(
		t,
		merged.h,
		l_cur.panel_rects[.Sounds].h + l_cur.panel_rects[.Spectrum].h + 2,
	)

	// Re-docking a hidden panel previews cleanly without mutating w.
	testing.expect(t, ws.hide(&w, .Spectrum))
	before_hidden := w
	r_hid, ok_hid := ws.preview(&w, .Spectrum, .Arrangement, .Left, bounds, mins, 2)
	testing.expect(t, ok_hid)
	testing.expect(t, r_hid.w >= mins[.Spectrum].w && r_hid.h >= mins[.Spectrum].h)
	testing.expect_value(t, w, before_hidden)

	// Invalid docks and inverted/degenerate geometry fail safely.
	_, ok = ws.preview(&w, .Arrangement, .Arrangement, .Left, bounds, mins, 2)
	testing.expect(t, !ok)
	_, ok = ws.preview(&w, .Mixer, .Spectrum, .Right, bounds, mins, 2) // hidden target
	testing.expect(t, !ok)
	_, ok = ws.preview(&w, .Mixer, .Arrangement, .Right, {0, 0, -400, 300}, mins, 1)
	testing.expect(t, !ok)
	_, ok = ws.preview(&w, .Mixer, .Arrangement, .Right, {0, 0, 400, -300}, mins, 1)
	testing.expect(t, !ok)
	_, ok = ws.preview(&w, .Mixer, .Arrangement, .Right, {0, 0, 0, 300}, mins, 1)
	testing.expect(t, !ok)
	_, ok = ws.preview(&w, .Mixer, .Arrangement, .Right, {0, 0, 400, 0}, mins, 1)
	testing.expect(t, !ok)
	// Splitter wider than bounds collapses rect to 0 width -> rejected cleanly.
	_, ok = ws.preview(&w, .Mixer, .Arrangement, .Right, {0, 0, 10, 100}, {}, 50)
	testing.expect(t, !ok)
	// Nil/invalid workspace rejected cleanly.
	_, ok = ws.preview(nil, .Mixer, .Arrangement, .Right, bounds, mins, 1)
	testing.expect(t, !ok)
	empty := ws.Workspace {
		root = ws.NONE,
	}
	_, ok = ws.preview(&empty, .Mixer, .Arrangement, .Right, bounds, mins, 1)
	testing.expect(t, !ok)

	// Tight viewport smaller than sum of mins still produces positive rect matching arrange.
	tight := ws.Rect{-10, -5, 200, 150}
	r_tight, ok_tight := ws.preview(&w, .Mixer, .Arrangement, .Right, tight, mins, 2)
	testing.expect(t, ok_tight)
	testing.expect(t, r_tight.w > 0 && r_tight.h > 0)
	tw := w
	testing.expect(t, ws.dock(&tw, .Mixer, .Arrangement, .Right))
	tl := ws.arrange(&tw, tight, mins, 2)
	testing.expect_value(t, r_tight, tl.panel_rects[.Mixer])
}
