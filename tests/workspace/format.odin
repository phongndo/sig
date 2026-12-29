package workspace_test

import ws "../../src/workspace"
import "core:bytes"
import "core:testing"

@(private = "file")
expect_roundtrip :: proc(t: ^testing.T, w: ^ws.Workspace) {
	raw, err := ws.encode(w)
	if !testing.expect_value(t, err, "") {return}
	defer delete(raw)
	testing.expect(t, len(raw) > 0 && len(raw) <= ws.MAX_PRESET_BYTES)

	decoded, derr := ws.decode(raw)
	if !testing.expect_value(t, derr, "") {return}
	testing.expect(t, ws.valid(&decoded))

	raw2, err2 := ws.encode(&decoded)
	if !testing.expect_value(t, err2, "") {return}
	defer delete(raw2)
	testing.expect(t, bytes.equal(raw, raw2))

	// Semantic equivalence: identical tiled rectangles on desktop and minimum viewports.
	mins := [ws.Panel]ws.Size {
		.Arrangement = {300, 140},
		.Sequencer   = {300, 140},
		.Roll        = {300, 140},
		.Mixer       = {300, 140},
		.Sounds      = {180, 100},
		.Inspector   = {180, 100},
		.Spectrum    = {180, 80},
		.Keyboard    = {180, 60},
		.Custom1 ..= .Custom8             = {140, 80},
	}
	for bounds in ([2]ws.Rect{{0, 60, 1440, 818}, {0, 60, 1060, 598}}) {
		la := ws.arrange(w, bounds, mins, 1)
		lb := ws.arrange(&decoded, bounds, mins, 1)
		testing.expect_value(t, lb.visible, la.visible)
		testing.expect_value(t, lb.panel_rects, la.panel_rects)
		testing.expect_value(t, lb.group_count, la.group_count)
		testing.expect_value(t, lb.splitter_count, la.splitter_count)
	}
}

@(test)
panel_names_and_parsing :: proc(t: ^testing.T) {
	expected := [ws.Panel]string {
		.Arrangement = "arrangement",
		.Sequencer   = "sequencer",
		.Roll        = "roll",
		.Mixer       = "mixer",
		.Sounds      = "sounds",
		.Inspector   = "inspector",
		.Spectrum    = "spectrum",
		.Keyboard    = "keyboard",
		.Custom1     = "custom1",
		.Custom2     = "custom2",
		.Custom3     = "custom3",
		.Custom4     = "custom4",
		.Custom5     = "custom5",
		.Custom6     = "custom6",
		.Custom7     = "custom7",
		.Custom8     = "custom8",
	}
	for p in ws.Panel {
		name := ws.panel_name(p)
		testing.expect_value(t, name, expected[p])
		parsed, ok := ws.parse_panel(name)
		testing.expect(t, ok && parsed == p)
	}
	testing.expect_value(t, ws.panel_name(ws.Panel(-1)), "")
	testing.expect_value(t, ws.panel_name(ws.Panel(ws.PANEL_COUNT)), "")
	for bad in ([6]string{"", "Roll", "ROLL", " roll", "piano_roll", "unknown"}) {
		_, ok := ws.parse_panel(bad)
		testing.expect(t, !ok)
	}
}

@(test)
roundtrip_presets_and_fragmented_trees :: proc(t: ^testing.T) {
	def := ws.default_workspace()
	expect_roundtrip(t, &def)

	// Single panel leaf.
	one := ws.single(.Roll)
	expect_roundtrip(t, &one)
	one_json, err := ws.encode(&one)
	testing.expect_value(t, err, "")
	defer delete(one_json)
	testing.expect_value(
		t,
		string(one_json),
		`{"version":1,"layout":{"tabs":["roll"],"active":"roll"}}`,
	)

	// All panels tabbed in one leaf.
	all_tabs := ws.single(.Arrangement)
	for p in ws.Panel {
		if p != .Arrangement {testing.expect(t, ws.dock(&all_tabs, p, .Arrangement, .Center))}
	}
	testing.expect(t, ws.activate(&all_tabs, .Spectrum))
	expect_roundtrip(t, &all_tabs)

	// Max-depth split chain with boundary ratios 1 and 9999.
	chain := ws.single(.Arrangement)
	prev := ws.Panel.Arrangement
	for p in ws.Panel {
		if p == .Arrangement {continue}
		testing.expect(t, ws.dock(&chain, p, prev, .Right if int(p) % 2 == 0 else .Bottom))
		prev = p
	}
	for i in 0 ..< ws.MAX_NODES {
		if chain.nodes[i].kind == .Split {
			testing.expect(
				t,
				ws.resize_split(&chain, i, ws.MIN_RATIO if i % 2 == 0 else ws.MAX_RATIO),
			)
		}
	}
	expect_roundtrip(t, &chain)

	// Fragmented node arena after dock/hide churn roundtrips deterministically.
	frag := ws.default_workspace()
	testing.expect(t, ws.hide(&frag, .Sounds))
	testing.expect(t, ws.hide(&frag, .Spectrum))
	testing.expect(t, ws.dock(&frag, .Mixer, .Arrangement, .Left))
	testing.expect(t, ws.dock(&frag, .Sounds, .Inspector, .Top))
	testing.expect(t, ws.dock(&frag, .Spectrum, .Roll, .Center))
	testing.expect(t, ws.activate(&frag, .Roll))
	expect_roundtrip(t, &frag)
}

@(test)
arbitrary_key_orderings_and_whitespace :: proc(t: ^testing.T) {
	canonical := `{"version":1,"layout":{"axis":"horizontal","ratio":2500,"first":{"tabs":["sounds","inspector"],"active":"inspector"},"second":{"axis":"vertical","ratio":6000,"first":{"tabs":["arrangement"],"active":"arrangement"},"second":{"tabs":["sequencer","roll","mixer"],"active":"roll"}}}}`
	reordered := `{
		"layout": {
			"second": {
				"second": { "active": "roll", "tabs": ["sequencer", "roll", "mixer"] },
				"ratio": 6000,
				"first": { "active": "arrangement", "tabs": ["arrangement"] },
				"axis": "vertical"
			},
			"ratio": 2500,
			"first": { "active": "inspector", "tabs": ["sounds", "inspector"] },
			"axis": "horizontal"
		},
		"version": 1
	}`
	escaped := `{"ver\u0073ion":1,"layout":{"axis":"horizontal","ratio":2500,"first":{"tabs":["sounds","inspector"],"active":"inspector"},"second":{"axis":"vertical","ratio":6000,"first":{"tabs":["arrangement"],"active":"arrangement"},"second":{"tabs":["sequencer","\u0072oll","mixer"],"active":"roll"}}}}`

	w0, err0 := ws.decode(transmute([]byte)canonical)
	w1, err1 := ws.decode(transmute([]byte)reordered)
	w2, err2 := ws.decode(transmute([]byte)escaped)
	testing.expect_value(t, err0, "")
	testing.expect_value(t, err1, "")
	testing.expect_value(t, err2, "")
	testing.expect_value(t, w1, w0)
	testing.expect_value(t, w2, w0)

	raw, eerr := ws.encode(&w1)
	testing.expect_value(t, eerr, "")
	defer delete(raw)
	testing.expect_value(t, string(raw), canonical)
}

@(test)
reject_malformed_and_invalid_presets :: proc(t: ^testing.T) {
	bad_cases := [?]string {
		``,
		`[]`,
		`null`,
		`{}`,
		`{"version":1}`,
		`{"layout":{"tabs":["roll"],"active":"roll"}}`,
		`{"version":2,"layout":{"tabs":["roll"],"active":"roll"}}`,
		`{"version":0,"layout":{"tabs":["roll"],"active":"roll"}}`,
		`{"version":1.0,"layout":{"tabs":["roll"],"active":"roll"}}`,
		`{"version":"1","layout":{"tabs":["roll"],"active":"roll"}}`,
		`{"version":1,"extra":true,"layout":{"tabs":["roll"],"active":"roll"}}`,
		`{"version":1,"version":1,"layout":{"tabs":["roll"],"active":"roll"}}`,
		`{"version":1,"ver\u0073ion":1,"layout":{"tabs":["roll"],"active":"roll"}}`,
		`{"version":1,"layout":{"tabs":["roll"],"active":"roll"}} trailing`,
		`{"version":1,"layout":{"tabs":["roll"],"active":"roll",}}`,
		`{"version":1,"layout":{"tabs":["roll",],"active":"roll"}}`,
		`{"version":1,"layout":{}}`,
		`{"version":1,"layout":{"tabs":[],"active":"roll"}}`,
		`{"version":1,"layout":{"tabs":["roll"]}}`,
		`{"version":1,"layout":{"active":"roll"}}`,
		`{"version":1,"layout":{"tabs":["roll"],"active":"mixer"}}`,
		`{"version":1,"layout":{"tabs":["bogus"],"active":"bogus"}}`,
		`{"version":1,"layout":{"tabs":["Roll"],"active":"Roll"}}`,
		`{"version":1,"layout":{"tabs":[123],"active":"roll"}}`,
		`{"version":1,"layout":{"tabs":["roll","roll"],"active":"roll"}}`,
		`{"version":1,"layout":{"tabs":["roll"],"active":"roll","extra":1}}`,
		`{"version":1,"layout":{"tabs":["roll"],"active":"roll","active":"roll"}}`,
		`{"version":1,"layout":{"tabs":["roll"],"active":"roll","axis":"horizontal"}}`,
		`{"version":1,"layout":{"axis":"diagonal","ratio":5000,"first":{"tabs":["roll"],"active":"roll"},"second":{"tabs":["mixer"],"active":"mixer"}}}`,
		`{"version":1,"layout":{"axis":"horizontal","ratio":0,"first":{"tabs":["roll"],"active":"roll"},"second":{"tabs":["mixer"],"active":"mixer"}}}`,
		`{"version":1,"layout":{"axis":"horizontal","ratio":10000,"first":{"tabs":["roll"],"active":"roll"},"second":{"tabs":["mixer"],"active":"mixer"}}}`,
		`{"version":1,"layout":{"axis":"horizontal","ratio":-1,"first":{"tabs":["roll"],"active":"roll"},"second":{"tabs":["mixer"],"active":"mixer"}}}`,
		`{"version":1,"layout":{"axis":"horizontal","ratio":5000.0,"first":{"tabs":["roll"],"active":"roll"},"second":{"tabs":["mixer"],"active":"mixer"}}}`,
		`{"version":1,"layout":{"axis":"horizontal","ratio":"5000","first":{"tabs":["roll"],"active":"roll"},"second":{"tabs":["mixer"],"active":"mixer"}}}`,
		`{"version":1,"layout":{"axis":"horizontal","ratio":5000,"first":{"tabs":["roll"],"active":"roll"}}}`,
		`{"version":1,"layout":{"axis":"horizontal","ratio":5000,"ratio":5000,"first":{"tabs":["roll"],"active":"roll"},"second":{"tabs":["mixer"],"active":"mixer"}}}`,
		`{"version":1,"layout":{"axis":"horizontal","ratio":5000,"first":{"tabs":["roll"],"active":"roll"},"second":{"tabs":["roll"],"active":"roll"}}}`,
		`{"version":1,"layout":{"axis":"horizontal","ratio":5000,"first":{"tabs":["roll"],"active":"roll"},"second":{"tabs":["mixer"],"active":"mixer"},"extra":0}}`,
	}
	for input in bad_cases {
		w, err := ws.decode(transmute([]byte)input)
		testing.expectf(t, err != "" && !ws.valid(&w), "expected failure for %s", input)
	}

	// NUL byte and invalid UTF-8 rejected.
	nul := []byte{'{', '"', 'v', 'e', 'r', 's', 'i', 'o', 'n', '"', ':', '1', 0, '}'}
	_, nul_err := ws.decode(nul)
	testing.expect(t, nul_err != "")
	bad_utf8 := []byte{0xff, 0xfe, 0xfd}
	_, utf_err := ws.decode(bad_utf8)
	testing.expect(t, utf_err != "")

	// > 32 KiB rejected even with valid JSON structure.
	oversized := make([]byte, ws.MAX_PRESET_BYTES + 1)
	defer delete(oversized)
	prefix := `{"version":1,"layout":{"tabs":["roll"],"active":"roll"}}`
	copy(oversized, prefix)
	for i in len(prefix) ..< len(oversized) {oversized[i] = ' '}
	_, big_err := ws.decode(oversized)
	testing.expect(t, big_err != "")

	// Excessive nesting (> MAX_NODES) rejected cleanly without panic.
	deep: [100 * (ws.MAX_NODES + 3)]byte
	dn := 0
	push := proc(buf: []byte, n: ^int, s: string) {
		copy(buf[n^:], s)
		n^ += len(s)
	}
	push(deep[:], &dn, `{"version":1,"layout":`)
	for _ in 0 ..< ws.MAX_NODES + 2 {
		push(deep[:], &dn, `{"axis":"horizontal","ratio":5000,"first":`)
	}
	push(deep[:], &dn, `{"tabs":["roll"],"active":"roll"}`)
	for _ in 0 ..< ws.MAX_NODES + 2 {
		push(deep[:], &dn, `,"second":{"tabs":["mixer"],"active":"mixer"}}`)
	}
	push(deep[:], &dn, `}`)
	_, deep_err := ws.decode(deep[:dn])
	testing.expect(t, deep_err != "")

	// encode rejects invalid workspaces and boundary ratios 0 / 10000 without allocating.
	empty := ws.Workspace {
		root = ws.NONE,
	}
	out, eerr := ws.encode(&empty)
	testing.expect(t, out == nil && eerr != "")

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
		active = .Roll,
		tabs = {0 = .Roll},
	}
	out, eerr = ws.encode(&cyc)
	testing.expect(t, out == nil && eerr != "")

	zero_ratio := ws.default_workspace()
	testing.expect(t, ws.resize_split(&zero_ratio, zero_ratio.root, 0))
	out, eerr = ws.encode(&zero_ratio)
	testing.expect(t, out == nil && eerr != "")

	full_ratio := ws.default_workspace()
	testing.expect(t, ws.resize_split(&full_ratio, full_ratio.root, ws.RATIO_SCALE))
	out, eerr = ws.encode(&full_ratio)
	testing.expect(t, out == nil && eerr != "")
}

@(test)
custom_slot_ids_and_tab_management :: proc(t: ^testing.T) {
	testing.expect(t, ws.BUILTIN_COUNT == 8 && ws.CUSTOM_COUNT == 8 && ws.PANEL_COUNT == 16)
	for p in ws.Panel {
		index, ok := ws.custom_index(p)
		if int(p) < ws.BUILTIN_COUNT {
			testing.expect(t, !ok && index == ws.NONE)
		} else {
			testing.expect(
				t,
				ok && index == int(p) - ws.BUILTIN_COUNT && ws.custom_panel(index) == p,
			)
		}
	}
	for bad in ([2]int{-1, ws.CUSTOM_COUNT}) {
		p := ws.custom_panel(bad)
		index, ok := ws.custom_index(p)
		testing.expect(t, !ok && index == ws.NONE && ws.panel_name(p) == "")
	}
	for name in ([]string{"custom", "custom0", "custom01", "custom9", "custom11", "CUSTOM1", "custom1 "}) {
		_, ok := ws.parse_panel(name)
		testing.expect(t, !ok)
	}
	for bad in ([]string{`{"version":1,"layout":{"tabs":["custom9"],"active":"custom9"}}`, `{"version":1,"layout":{"tabs":["custom1","custom\u0031"],"active":"custom1"}}`, `{"version":1,"layout":{"tabs":["custom2"],"active":"custom1"}}`}) {
		_, why := ws.decode(transmute([]byte)bad)
		testing.expect(t, why != "")
	}
	w := ws.single(.Roll)
	testing.expect(t, ws.show(&w, .Custom8) && ws.show(&w, .Custom1))
	data, why := ws.encode(&w)
	if !testing.expect_value(t, why, "") {return}
	defer delete(data)
	testing.expect_value(
		t,
		string(data),
		`{"version":1,"layout":{"tabs":["roll","custom8","custom1"],"active":"custom1"}}`,
	)
	testing.expect(t, ws.dock(&w, .Custom1, .Roll, .Right))
	testing.expect(t, ws.show(&w, .Custom2))
	first, _, _ := ws.find(&w, .Custom1)
	second, _, _ := ws.find(&w, .Custom2)
	testing.expect(t, first == second && w.nodes[first].active == .Custom2)
	testing.expect(t, ws.reorder_tab(&w, .Custom2, 0) && ws.hide(&w, .Roll))
	expect_roundtrip(t, &w)
}
