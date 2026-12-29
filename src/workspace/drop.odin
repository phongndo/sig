package workspace

@(private = "file")
valid_panel :: proc(p: Panel) -> bool {
	return int(p) >= 0 && int(p) < PANEL_COUNT
}

@(private = "file")
valid_edge :: proc(e: Edge) -> bool {
	return int(e) >= 0 && int(e) < len(Edge)
}

@(private = "file")
edge_preview :: proc(r: Rect, edge: Edge) -> Rect {
	switch edge {
	case .Center:
		return r
	case .Left:
		f := (r.w + 1) / 2
		return {r.x, r.y, f, r.h}
	case .Right:
		f := (r.w + 1) / 2
		return {r.x + f, r.y, r.w - f, r.h}
	case .Top:
		f := (r.h + 1) / 2
		return {r.x, r.y, r.w, f}
	case .Bottom:
		f := (r.h + 1) / 2
		return {r.x, r.y + f, r.w, r.h - f}
	}
	return r
}

// Classify (x, y) within the hit group using aspect-normalized 25% edge bands
// vs the inner 50% center. Returns the group's active panel as target and the
// local half/full preview rectangle for that edge.
drop_target :: proc(
	l: ^Layout,
	x, y: int,
) -> (
	target: Panel,
	edge: Edge,
	preview: Rect,
	ok: bool,
) {
	if l == nil || l.group_count <= 0 || l.group_count > PANEL_COUNT {
		return {}, .Center, {}, false
	}
	gi, hit := group_at(l, x, y)
	if !hit || gi < 0 || gi >= l.group_count {
		return {}, .Center, {}, false
	}
	g := l.groups[gi]
	r := g.rect
	if r.w <= 0 ||
	   r.h <= 0 ||
	   g.tab_count <= 0 ||
	   g.tab_count > PANEL_COUNT ||
	   !valid_panel(g.active) {
		return {}, .Center, {}, false
	}
	has_active := false
	for k in 0 ..< g.tab_count {
		if g.tabs[k] == g.active {
			has_active = true
			break
		}
	}
	if !has_active {
		return {}, .Center, {}, false
	}

	// Pixel-center distances preserve exact Left/Right and Top/Bottom symmetry:
	// u_l + u_r == 2*r.w and v_t + v_b == 2*r.h.
	u_l := i128(x - r.x) * 2 + 1
	u_r := i128(r.x + r.w - x) * 2 - 1
	v_t := i128(y - r.y) * 2 + 1
	v_b := i128(r.y + r.h - y) * 2 - 1

	h_num := min(u_l, u_r)
	h_den := i128(r.w) * 2
	v_num := min(v_t, v_b)
	v_den := i128(r.h) * 2

	in_h := h_num * 4 < h_den
	in_v := v_num * 4 < v_den
	h_edge: Edge = .Left if u_l <= u_r else .Right
	v_edge: Edge = .Top if v_t <= v_b else .Bottom

	if !in_h && !in_v {
		edge = .Center
	} else if in_h && !in_v {
		edge = h_edge
	} else if in_v && !in_h {
		edge = v_edge
	} else {
		// In a corner (both axes < 25%), pick the smaller normalized edge distance.
		edge = h_edge if h_num * v_den <= v_num * h_den else v_edge
	}

	return g.active, edge, edge_preview(r, edge), true
}

// Reorder a docked tab within its current leaf group without changing the
// group's active panel or workspace topology.
reorder_tab :: proc(w: ^Workspace, panel: Panel, to_index: int) -> bool {
	if !valid(w) || !valid_panel(panel) {
		return false
	}
	ni, from, ok := find(w, panel)
	if !ok {
		return false
	}
	leaf := &w.nodes[ni]
	if to_index < 0 || to_index >= leaf.tab_count {
		return false
	}
	if from == to_index {
		return true
	}
	if from < to_index {
		for k in from ..< to_index {
			leaf.tabs[k] = leaf.tabs[k + 1]
		}
	} else {
		for k := from; k > to_index; k -= 1 {
			leaf.tabs[k] = leaf.tabs[k - 1]
		}
	}
	leaf.tabs[to_index] = panel
	return true
}

// Compute the actual post-dock rectangle for panel by executing dock() and
// arrange() on a trial copy of w. Leaves w unchanged.
preview :: proc(
	w: ^Workspace,
	panel, target: Panel,
	edge: Edge,
	bounds: Rect,
	mins: [Panel]Size = {},
	split_size := 1,
) -> (
	Rect,
	bool,
) {
	if !valid(w) || !valid_panel(panel) || !valid_panel(target) || !valid_edge(edge) {
		return {}, false
	}
	if bounds.w <= 0 || bounds.h <= 0 {
		return {}, false
	}
	trial := w^
	if !dock(&trial, panel, target, edge) {
		return {}, false
	}
	l := arrange(&trial, bounds, mins, split_size)
	if !l.visible[panel] {
		return {}, false
	}
	r := l.panel_rects[panel]
	if r.w <= 0 || r.h <= 0 {
		return {}, false
	}
	return r, true
}
