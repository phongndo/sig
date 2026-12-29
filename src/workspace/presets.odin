package workspace

Preset :: enum {
	Studio,
	Compose,
	Mix,
	Arrange,
}

preset_name :: proc(p: Preset) -> string {
	switch p {
	case .Studio:
		return "Studio"
	case .Compose:
		return "Compose"
	case .Mix:
		return "Mix"
	case .Arrange:
		return "Arrange"
	}
	return ""
}

@(private = "file")
parent_of :: proc(w: ^Workspace, child: int) -> (int, bool) {
	for i in 0 ..< MAX_NODES {
		nd := w.nodes[i]
		if nd.kind == .Split && (nd.first == child || nd.second == child) {return i, true}
	}
	return NONE, false
}

@(private = "file")
dock_with_ratio :: proc(w: ^Workspace, p, target: Panel, edge: Edge, ratio: int) -> bool {
	if !dock(w, p, target, edge) {return false}
	if edge != .Center {
		if idx, _, ok := find(w, p); ok {
			if par, hp := parent_of(w, idx); hp {resize_split(w, par, ratio)}
		}
	}
	return true
}

// Studio: ~17% left sidebar stacking Sounds (45%), Spectrum (19%), Keyboard (12%),
// Inspector (24%); right side Arrangement (46%) over tabbed Sequencer/Roll/Mixer.
@(private = "file")
preset_studio :: proc() -> Workspace {
	w := single(.Sounds)
	dock_with_ratio(&w, .Arrangement, .Sounds, .Right, 1700)
	dock_with_ratio(&w, .Sequencer, .Arrangement, .Bottom, 4600)
	dock(&w, .Roll, .Sequencer, .Center)
	dock(&w, .Mixer, .Sequencer, .Center)
	activate(&w, .Sequencer)
	// Nested sidebar shares: 76% above Inspector (24%); 64/76 above Keyboard (12%); 45/64 above Spectrum (19%).
	dock_with_ratio(&w, .Inspector, .Sounds, .Bottom, 7600)
	dock_with_ratio(&w, .Keyboard, .Sounds, .Bottom, 8421)
	dock_with_ratio(&w, .Spectrum, .Sounds, .Bottom, 7031)
	return w
}

// Compose: large foreground Piano Roll under a compact Arrangement strip,
// with Sounds and Inspector in a compact left sidebar.
@(private = "file")
preset_compose :: proc() -> Workspace {
	w := single(.Sounds)
	dock_with_ratio(&w, .Roll, .Sounds, .Right, 1700)
	dock_with_ratio(&w, .Arrangement, .Roll, .Top, 2400)
	dock_with_ratio(&w, .Inspector, .Sounds, .Bottom, 6200)
	return w
}

// Mix: full-height foreground Mixer beside a dedicated Spectrum analyzer.
@(private = "file")
preset_mix :: proc() -> Workspace {
	w := single(.Spectrum)
	dock_with_ratio(&w, .Mixer, .Spectrum, .Right, 2200)
	return w
}

// Arrange: large foreground Arrangement beside Sounds and Inspector.
@(private = "file")
preset_arrange :: proc() -> Workspace {
	w := single(.Sounds)
	dock_with_ratio(&w, .Arrangement, .Sounds, .Right, 1800)
	dock_with_ratio(&w, .Inspector, .Sounds, .Bottom, 6200)
	return w
}

preset :: proc(p: Preset) -> Workspace {
	switch p {
	case .Studio:
		return preset_studio()
	case .Compose:
		return preset_compose()
	case .Mix:
		return preset_mix()
	case .Arrange:
		return preset_arrange()
	}
	return preset_studio()
}

@(private = "file")
first_visible :: proc(w: ^Workspace, candidates: []Panel) -> (Panel, bool) {
	for c in candidates {
		if _, _, ok := find(w, c); ok {return c, true}
	}
	return .Arrangement, false
}

@(private = "file")
any_visible :: proc(w: ^Workspace) -> (Panel, bool) {
	for p in Panel {
		if _, _, ok := find(w, p); ok {return p, true}
	}
	return .Arrangement, false
}

@(private = "file")
is_sidebar_panel :: proc(p: Panel) -> bool {
	return p == .Sounds || p == .Spectrum || p == .Keyboard || p == .Inspector
}

// Activate p if already visible; otherwise dock it at the most natural location
// that preserves all existing panels and maximizes space for the focused panel.
show :: proc(w: ^Workspace, p: Panel) -> bool {
	if !valid(w) || int(p) < 0 || int(p) >= PANEL_COUNT {return false}
	if _, _, ok := find(w, p); ok {return activate(w, p)}

	editors := [3]Panel{.Sequencer, .Roll, .Mixer}
	main_panels := [4]Panel{.Arrangement, .Roll, .Sequencer, .Mixer}
	sidebar_panels := [4]Panel{.Sounds, .Spectrum, .Keyboard, .Inspector}

	switch p {
	case .Custom1 ..= .Custom8:
		// Keep newly shown slots together without splitting the editor
		// into progressively narrower panes.
		for i in 0 ..< CUSTOM_COUNT {
			target := custom_panel(i)
			if _, _, ok := find(w, target); ok {return dock(w, p, target, .Center)}
		}
		if t, ok := first_visible(w, editors[:]); ok {return dock(w, p, t, .Center)}
		if t, ok := any_visible(w); ok {return dock(w, p, t, .Center)}
	case .Sequencer, .Roll, .Mixer:
		if t, ok := first_visible(w, editors[:]); ok {
			return dock(w, p, t, .Center)
		}
		if _, _, ok := find(w, .Arrangement); ok {
			return dock_with_ratio(w, p, .Arrangement, .Bottom, 4000)
		}
		if t, ok := first_visible(w, sidebar_panels[:]); ok {
			return dock_with_ratio(w, p, t, .Right, 2000)
		}
	case .Arrangement:
		if t, ok := first_visible(w, editors[:]); ok {
			return dock_with_ratio(w, p, t, .Top, 5000)
		}
		if t, ok := first_visible(w, sidebar_panels[:]); ok {
			return dock_with_ratio(w, p, t, .Right, 2000)
		}
	case .Sounds:
		if t, ok := first_visible(w, []Panel{.Spectrum, .Keyboard, .Inspector}); ok {
			return dock_with_ratio(w, p, t, .Top, 5500)
		}
		if t, ok := first_visible(w, main_panels[:]); ok {
			return dock_with_ratio(w, p, t, .Left, 2000)
		}
	case .Inspector:
		if t, ok := first_visible(w, []Panel{.Keyboard, .Spectrum, .Sounds}); ok {
			return dock_with_ratio(w, p, t, .Bottom, 5800)
		}
		if t, ok := first_visible(w, main_panels[:]); ok {
			return dock_with_ratio(w, p, t, .Left, 2000)
		}
	case .Spectrum:
		if _, _, ok := find(w, .Sounds); ok {
			return dock_with_ratio(w, p, .Sounds, .Bottom, 6000)
		}
		if t, ok := first_visible(w, []Panel{.Keyboard, .Inspector}); ok {
			return dock_with_ratio(w, p, t, .Top, 5000)
		}
		if t, ok := first_visible(w, main_panels[:]); ok {
			return dock_with_ratio(w, p, t, .Left, 2200)
		}
	case .Keyboard:
		if _, _, ok := find(w, .Inspector); ok {
			return dock_with_ratio(w, p, .Inspector, .Top, 4000)
		}
		if t, ok := first_visible(w, []Panel{.Spectrum, .Sounds}); ok {
			return dock_with_ratio(w, p, t, .Bottom, 6500)
		}
		if t, ok := first_visible(w, main_panels[:]); ok {
			return dock_with_ratio(w, p, t, .Bottom, 7800)
		}
	}

	// A custom-only workspace has no built-in anchor.
	if fallback, ok := any_visible(w); ok {
		edge: Edge = .Left if is_sidebar_panel(p) else .Right
		ratio := 2200 if is_sidebar_panel(p) else 3000
		return dock_with_ratio(w, p, fallback, edge, ratio)
	}
	return false
}
