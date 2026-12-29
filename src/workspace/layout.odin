package workspace

PANEL_COUNT :: len(Panel)
BUILTIN_COUNT :: int(Panel.Custom1)
CUSTOM_COUNT :: PANEL_COUNT - BUILTIN_COUNT
MAX_NODES :: 2 * PANEL_COUNT - 1 // A full tree has one fewer split than leaves.
RATIO_SCALE :: 10000
NONE :: -1

Panel :: enum {
	Arrangement,
	Sequencer,
	Roll,
	Mixer,
	Sounds,
	Inspector,
	Spectrum,
	Keyboard,
	Custom1,
	Custom2,
	Custom3,
	Custom4,
	Custom5,
	Custom6,
	Custom7,
	Custom8,
}

// Slots use zero-based indices internally. An invalid index never aliases
// a built-in panel, even when supplied by a malformed external binding.
custom_panel :: proc(i: int) -> Panel {
	if i < 0 || i >= CUSTOM_COUNT {return Panel(NONE)}
	return Panel(BUILTIN_COUNT + i)
}

custom_index :: proc(p: Panel) -> (int, bool) {
	if int(p) < BUILTIN_COUNT || int(p) >= PANEL_COUNT {return NONE, false}
	return int(p) - BUILTIN_COUNT, true
}

Edge :: enum {
	Center,
	Left,
	Right,
	Top,
	Bottom,
}
Axis :: enum {
	Horizontal,
	Vertical,
}
Node_Kind :: enum {
	Empty,
	Leaf,
	Split,
}
Rect :: struct {
	x, y, w, h: int,
}
Size :: struct {
	w, h: int,
}

Node :: struct {
	kind:                 Node_Kind,
	tabs:                 [PANEL_COUNT]Panel,
	tab_count:            int,
	active:               Panel,
	axis:                 Axis,
	ratio, first, second: int,
}
Workspace :: struct {
	nodes: [MAX_NODES]Node,
	root:  int,
}
Group_Rect :: struct {
	node:      int,
	rect:      Rect,
	tabs:      [PANEL_COUNT]Panel,
	tab_count: int,
	active:    Panel,
}
Splitter :: struct {
	node:       int,
	axis:       Axis,
	rect, span: Rect,
}
Layout :: struct {
	bounds:                      Rect,
	groups:                      [PANEL_COUNT]Group_Rect,
	group_count, splitter_count: int,
	splitters:                   [PANEL_COUNT]Splitter,
	panel_rects:                 [Panel]Rect,
	visible:                     [Panel]bool,
}

@(private = "file")
ok_panel :: proc(p: Panel) -> bool {return int(p) >= 0 && int(p) < PANEL_COUNT}

@(private = "file")
make_leaf :: proc(p: Panel) -> Node {
	n := Node {
		kind      = .Leaf,
		tab_count = 1,
		active    = p,
	}
	n.tabs[0] = p
	return n
}

single :: proc(panel: Panel) -> Workspace {
	w := Workspace {
		root = NONE,
	}
	if !ok_panel(panel) {return w}
	w.root = 0
	w.nodes[0] = make_leaf(panel)
	return w
}

@(private = "file")
dock_ratio :: proc(w: ^Workspace, p, t: Panel, e: Edge, r: int) {
	if !dock(w, p, t, e) {return}
	if idx, _, ok := find(w, p); ok {
		if par, _, hp := find_parent(w, idx); hp {resize_split(w, par, r)}
	}
}

// Compact left sidebar (Sounds, Spectrum, Keyboard, Inspector) beside
// Arrangement over tabbed Sequencer/Roll/Mixer.
default_workspace :: proc() -> Workspace {
	w := single(.Sounds)
	dock_ratio(&w, .Arrangement, .Sounds, .Right, 1800)
	dock_ratio(&w, .Sequencer, .Arrangement, .Bottom, 4500)
	dock(&w, .Roll, .Sequencer, .Center)
	dock(&w, .Mixer, .Sequencer, .Center)
	activate(&w, .Sequencer)
	dock_ratio(&w, .Inspector, .Sounds, .Bottom, 6800)
	dock_ratio(&w, .Keyboard, .Sounds, .Bottom, 7800)
	dock_ratio(&w, .Spectrum, .Sounds, .Bottom, 6200)
	return w
}

@(private = "file")
check_node :: proc(
	w: ^Workspace,
	i: int,
	vis: ^[MAX_NODES]bool,
	seen: ^[PANEL_COUNT]bool,
	n: ^int,
) -> bool {
	if i < 0 || i >= MAX_NODES || vis[i] {return false}
	vis[i] = true
	nd := w.nodes[i]
	if nd.kind == .Leaf {
		if nd.tab_count < 1 || nd.tab_count > PANEL_COUNT || !ok_panel(nd.active) {return false}
		has := false
		for k in 0 ..< nd.tab_count {
			p := nd.tabs[k]
			if !ok_panel(p) || seen[int(p)] {return false}
			seen[int(p)] = true
			n^ += 1
			if p == nd.active {has = true}
		}
		return has
	}
	if nd.kind == .Split {
		if (nd.axis != .Horizontal && nd.axis != .Vertical) ||
		   nd.ratio < 0 ||
		   nd.ratio > RATIO_SCALE ||
		   nd.first == nd.second {return false}
		return check_node(w, nd.first, vis, seen, n) && check_node(w, nd.second, vis, seen, n)
	}
	return false
}

valid :: proc(w: ^Workspace) -> bool {
	if w == nil || w.root < 0 || w.root >= MAX_NODES {return false}
	vis: [MAX_NODES]bool
	seen: [PANEL_COUNT]bool
	n := 0
	if !check_node(w, w.root, &vis, &seen, &n) || n < 1 {return false}
	for i in 0 ..< MAX_NODES {if !vis[i] && w.nodes[i].kind != .Empty {return false}}
	return true
}

@(private = "file")
find_in :: proc(w: ^Workspace, i: int, p: Panel, vis: ^[MAX_NODES]bool) -> (int, int, bool) {
	if i < 0 || i >= MAX_NODES || vis[i] {return NONE, NONE, false}
	vis[i] = true
	nd := w.nodes[i]
	if nd.kind == .Leaf {
		for k in 0 ..< min(nd.tab_count, PANEL_COUNT) {if nd.tabs[k] == p {return i, k, true}}
	} else if nd.kind == .Split {
		if ni, ti, ok := find_in(w, nd.first, p, vis); ok {return ni, ti, true}
		return find_in(w, nd.second, p, vis)
	}
	return NONE, NONE, false
}

find :: proc(w: ^Workspace, panel: Panel) -> (node_index, tab_index: int, ok: bool) {
	if w == nil || !ok_panel(panel) || w.root < 0 || w.root >= MAX_NODES {return NONE, NONE, false}
	vis: [MAX_NODES]bool
	return find_in(w, w.root, panel, &vis)
}

@(private = "file")
find_parent :: proc(w: ^Workspace, child: int) -> (int, bool, bool) {
	for i in 0 ..< MAX_NODES {
		nd := w.nodes[i]
		if nd.kind != .Split {continue}
		if nd.first == child {return i, true, true}
		if nd.second == child {return i, false, true}
	}
	return NONE, false, false
}

@(private = "file")
alloc_node :: proc(w: ^Workspace) -> (int, bool) {
	for i in 0 ..< MAX_NODES {if w.nodes[i].kind == .Empty {return i, true}}
	return NONE, false
}

activate :: proc(w: ^Workspace, panel: Panel) -> bool {
	if !valid(w) || !ok_panel(panel) {return false}
	ni, _, ok := find(w, panel)
	if !ok {return false}
	w.nodes[ni].active = panel
	return true
}

hide :: proc(w: ^Workspace, panel: Panel) -> bool {
	if !valid(w) || !ok_panel(panel) {return false}
	ni, ti, ok := find(w, panel)
	total := 0
	for nd in w.nodes {if nd.kind == .Leaf {total += nd.tab_count}}
	if !ok || total <= 1 {return false}

	leaf := &w.nodes[ni]
	for k in ti ..< leaf.tab_count - 1 {leaf.tabs[k] = leaf.tabs[k + 1]}
	leaf.tab_count -= 1
	if leaf.tab_count > 0 {
		leaf.tabs[leaf.tab_count] = {}
		if leaf.active == panel {leaf.active = leaf.tabs[min(ti, leaf.tab_count - 1)]}
		return true
	}

	par, is_first, hp := find_parent(w, ni)
	if !hp {return false}
	sib := w.nodes[par].second if is_first else w.nodes[par].first
	if par == w.root {
		w.root = sib
	} else {
		gp, gf, hgp := find_parent(w, par)
		if !hgp {return false}
		if gf {w.nodes[gp].first = sib} else {w.nodes[gp].second = sib}
	}
	w.nodes[ni], w.nodes[par] = {}, {}
	return true
}

dock :: proc(w: ^Workspace, panel, target: Panel, edge: Edge) -> bool {
	if !valid(w) ||
	   !ok_panel(panel) ||
	   !ok_panel(target) ||
	   int(edge) < 0 ||
	   int(edge) >= len(Edge) {return false}
	tn, _, tok := find(w, target)
	if !tok {return false}
	if panel == target {
		if edge == .Center {w.nodes[tn].active = panel; return true}
		return false
	}
	cn, _, vis := find(w, panel)
	if vis && cn == tn && edge == .Center {w.nodes[tn].active = panel; return true}

	saved := w^
	if vis {
		if !hide(w, panel) {w^ = saved; return false}
		tn, _, tok = find(w, target)
		if !tok {w^ = saved; return false}
	}
	if edge == .Center {
		leaf := &w.nodes[tn]
		if leaf.tab_count >= PANEL_COUNT {w^ = saved; return false}
		leaf.tabs[leaf.tab_count] = panel
		leaf.tab_count += 1
		leaf.active = panel
		return true
	}

	par, is_first, hp := find_parent(w, tn)
	if tn != w.root && !hp {w^ = saved; return false}
	li, ok1 := alloc_node(w)
	if !ok1 {w^ = saved; return false}
	w.nodes[li] = make_leaf(panel)
	si, ok2 := alloc_node(w)
	if !ok2 {w^ = saved; return false}
	ax: Axis = .Horizontal if (edge == .Left || edge == .Right) else .Vertical
	first, second := tn, li
	if edge == .Left || edge == .Top {first, second = li, tn}
	w.nodes[si] = {
		kind   = .Split,
		axis   = ax,
		ratio  = RATIO_SCALE / 2,
		first  = first,
		second = second,
	}
	if tn ==
	   w.root {w.root = si} else if is_first {w.nodes[par].first = si} else {w.nodes[par].second = si}
	return true
}

resize_split :: proc(w: ^Workspace, index, ratio: int) -> bool {
	if !valid(w) || index < 0 || index >= MAX_NODES || w.nodes[index].kind != .Split {return false}
	if ratio < 0 || ratio > RATIO_SCALE {return false}
	w.nodes[index].ratio = ratio
	return true
}

@(private = "file")
calc_mins :: proc(
	w: ^Workspace,
	i: int,
	pm: [Panel]Size,
	gap: int,
	out: ^[MAX_NODES]Size,
) -> Size {
	nd := w.nodes[i]
	if nd.kind == .Leaf {
		mw, mh := 0, 0
		for k in 0 ..< nd.tab_count {
			s := pm[nd.tabs[k]]
			mw, mh = max(mw, max(0, s.w)), max(mh, max(0, s.h))
		}
		out[i] = {mw, mh}
		return out[i]
	}
	a := calc_mins(w, nd.first, pm, gap, out)
	b := calc_mins(w, nd.second, pm, gap, out)
	out[i] =
		{a.w + b.w + gap, max(a.h, b.h)} if nd.axis == .Horizontal else {max(a.w, b.w), a.h + b.h + gap}
	return out[i]
}

@(private = "file")
place_node :: proc(
	w: ^Workspace,
	i: int,
	r: Rect,
	gap: int,
	mins: ^[MAX_NODES]Size,
	out: ^Layout,
) {
	nd := w.nodes[i]
	if nd.kind == .Leaf {
		out.groups[out.group_count] = {i, r, nd.tabs, nd.tab_count, nd.active}
		out.group_count += 1
		for k in 0 ..< nd.tab_count {
			p := nd.tabs[k]
			out.panel_rects[p], out.visible[p] = r, true
		}
		return
	}
	hz := nd.axis == .Horizontal
	tot := r.w if hz else r.h
	s := min(gap, tot)
	av := tot - s
	m1 := mins[nd.first].w if hz else mins[nd.first].h
	m2 := mins[nd.second].w if hz else mins[nd.second].h
	f := 0
	if av > 0 {
		if m1 + m2 <=
		   av {f = clamp((av * nd.ratio + RATIO_SCALE / 2) / RATIO_SCALE, m1, av - m2)} else {
			sum := m1 + m2
			f = clamp((av * m1 + sum / 2) / sum, 0, av)
		}
	}
	rem := av - f
	r1, r2, sp: Rect
	if hz {
		r1, sp, r2 = {r.x, r.y, f, r.h}, {r.x + f, r.y, s, r.h}, {r.x + f + s, r.y, rem, r.h}
	} else {
		r1, sp, r2 = {r.x, r.y, r.w, f}, {r.x, r.y + f, r.w, s}, {r.x, r.y + f + s, r.w, rem}
	}
	out.splitters[out.splitter_count] = {i, nd.axis, sp, r}
	out.splitter_count += 1
	place_node(w, nd.first, r1, gap, mins, out)
	place_node(w, nd.second, r2, gap, mins, out)
}

arrange :: proc(
	w: ^Workspace,
	bounds: Rect,
	min_sizes: [Panel]Size = {},
	splitter_size := 1,
) -> Layout {
	out: Layout
	if !valid(w) {return out}
	safe := Rect{max(0, bounds.x), max(0, bounds.y), max(0, bounds.w), max(0, bounds.h)}
	gap := max(0, splitter_size)
	out.bounds = safe
	mins: [MAX_NODES]Size
	calc_mins(w, w.root, min_sizes, gap, &mins)
	place_node(w, w.root, safe, gap, &mins, &out)
	return out
}

hit_split :: proc(l: ^Layout, x, y: int, pad := 0) -> (node_index: int, axis: Axis, ok: bool) {
	if l == nil {return NONE, .Horizontal, false}
	p, best_d, best_n := max(0, pad), max(int), NONE
	best_a: Axis
	for i in 0 ..< l.splitter_count {
		sp := l.splitters[i]
		r := sp.rect
		if sp.axis == .Horizontal {
			if y < r.y || y >= r.y + r.h || x < r.x - p || x >= r.x + max(1, r.w) + p {continue}
			if d := abs(x - (r.x + r.w / 2));
			   d < best_d {best_d, best_n, best_a = d, sp.node, sp.axis}
		} else {
			if x < r.x || x >= r.x + r.w || y < r.y - p || y >= r.y + max(1, r.h) + p {continue}
			if d := abs(y - (r.y + r.h / 2));
			   d < best_d {best_d, best_n, best_a = d, sp.node, sp.axis}
		}
	}
	if best_n == NONE {return NONE, .Horizontal, false}
	return best_n, best_a, true
}

ratio_for_position :: proc(sp: Splitter, x, y: int) -> int {
	hz := sp.axis == .Horizontal
	av := max(1, (sp.span.w - sp.rect.w) if hz else (sp.span.h - sp.rect.h))
	pos := clamp((x - sp.span.x - sp.rect.w / 2) if hz else (y - sp.span.y - sp.rect.h / 2), 0, av)
	return clamp((pos * RATIO_SCALE + av / 2) / av, 0, RATIO_SCALE)
}

group_at :: proc(l: ^Layout, x, y: int) -> (group_index: int, ok: bool) {
	if l == nil {return NONE, false}
	for i in 0 ..< l.group_count {
		r := l.groups[i].rect
		if x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h {return i, true}
	}
	return NONE, false
}

// Slot numbers and unused array entries don't belong to a saved layout.
// Compare the reachable panels, tab order and split proportions instead.
equivalent :: proc(a, b: ^Workspace) -> bool {
	return valid(a) && valid(b) && same_node(a, a.root, b, b.root)
}

@(private = "file")
same_node :: proc(a: ^Workspace, ai: int, b: ^Workspace, bi: int) -> bool {
	x, y := &a.nodes[ai], &b.nodes[bi]
	if x.kind != y.kind {return false}
	if x.kind == .Split {
		return(
			x.axis == y.axis &&
			x.ratio == y.ratio &&
			same_node(a, x.first, b, y.first) &&
			same_node(a, x.second, b, y.second) \
		)
	}
	if x.active != y.active || x.tab_count != y.tab_count {return false}
	for p, i in x.tabs[:x.tab_count] {if p != y.tabs[i] {return false}}
	return true
}
