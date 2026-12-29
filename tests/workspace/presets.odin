package workspace_test

import ws "../../src/workspace"
import "core:testing"

@(private = "file")
sensible_mins :: proc() -> [ws.Panel]ws.Size {
	return {
		.Arrangement = {360, 140},
		.Sequencer = {360, 180},
		.Roll = {360, 180},
		.Mixer = {360, 180},
		.Sounds = {180, 110},
		.Spectrum = {180, 80},
		.Keyboard = {180, 56},
		.Custom1 ..= .Custom8 = {140, 80},
		.Inspector = {180, 100},
	}
}

@(private = "file")
check_strict_layout :: proc(
	t: ^testing.T,
	w: ^ws.Workspace,
	bounds: ws.Rect,
	mins: [ws.Panel]ws.Size,
	gap: int,
) -> ws.Layout {
	testing.expect(t, ws.valid(w))
	l := ws.arrange(w, bounds, mins, gap)
	safe := ws.Rect{max(0, bounds.x), max(0, bounds.y), max(0, bounds.w), max(0, bounds.h)}
	testing.expect_value(t, l.bounds, safe)
	rects: [ws.MAX_NODES]ws.Rect
	count, area := 0, 0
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
			a, b := rects[i], rects[j]
			overlap :=
				a.w > 0 &&
				a.h > 0 &&
				b.w > 0 &&
				b.h > 0 &&
				a.x < b.x + b.w &&
				b.x < a.x + a.w &&
				a.y < b.y + b.h &&
				b.y < a.y + a.h
			testing.expect(t, !overlap)
		}
	}
	return l
}

@(test)
preset_names_and_proportions :: proc(t: ^testing.T) {
	testing.expect_value(t, ws.preset_name(.Studio), "Studio")
	testing.expect_value(t, ws.preset_name(.Compose), "Compose")
	testing.expect_value(t, ws.preset_name(.Mix), "Mix")
	testing.expect_value(t, ws.preset_name(.Arrange), "Arrange")

	viewports := [?]ws.Rect {
		{0, 60, 1060, 598},
		{0, 60, 1280, 638},
		{0, 60, 1440, 818},
		{0, 60, 1708, 982},
		{0, 0, 1920, 1080},
		{0, 0, 320, 240}, // below min sum: must still tile strictly with non-negative coords
	}
	mins := sensible_mins()

	for p in ws.Preset {
		w := ws.preset(p)
		testing.expect(t, ws.valid(&w))
		// All split ratios stay within strict format bounds (1..9999).
		for nd in w.nodes {
			if nd.kind == .Split {
				testing.expect(t, nd.ratio >= 1 && nd.ratio <= ws.RATIO_SCALE - 1)
			}
		}
		for vp in viewports {
			l := check_strict_layout(t, &w, vp, mins, 1)
			if vp.w >= 1060 && vp.h >= 598 {
				for panel in ws.Panel {
					if l.visible[panel] {
						r := l.panel_rects[panel]
						testing.expect(t, r.w >= mins[panel].w && r.h >= mins[panel].h)
					}
				}
			}
		}
	}

	// Verify exact Studio proportions on 1440x1000 viewport (zero gap for exact ratio checks).
	studio := ws.preset(.Studio)
	sl := check_strict_layout(t, &studio, {0, 0, 1440, 1000}, mins, 0)
	for panel in ws.Panel {testing.expect_value(t, sl.visible[panel], int(panel) < ws.BUILTIN_COUNT)}
	testing.expect(t, abs(sl.panel_rects[.Sounds].w - 245) <= 2) // ~17% of 1440 = 244.8
	testing.expect(t, abs(sl.panel_rects[.Sounds].h - 450) <= 2) // 45%
	testing.expect(t, abs(sl.panel_rects[.Spectrum].h - 190) <= 2) // 19%
	testing.expect(t, abs(sl.panel_rects[.Keyboard].h - 120) <= 2) // 12%
	testing.expect(t, abs(sl.panel_rects[.Inspector].h - 240) <= 2) // 24%
	testing.expect(t, abs(sl.panel_rects[.Arrangement].h - 460) <= 2) // 46%
	testing.expect_value(t, sl.panel_rects[.Sequencer], sl.panel_rects[.Roll])
	testing.expect_value(t, sl.panel_rects[.Sequencer], sl.panel_rects[.Mixer])
	ni, _, ok := ws.find(&studio, .Sequencer)
	testing.expect(t, ok && studio.nodes[ni].active == .Sequencer)
	testing.expect_value(t, studio.nodes[ni].tab_count, 3)

	// Verify Compose foreground Roll + Sounds + Inspector + Arrangement.
	compose := ws.preset(.Compose)
	cl := check_strict_layout(t, &compose, {0, 60, 1440, 818}, mins, 1)
	testing.expect(
		t,
		cl.visible[.Roll] &&
		cl.visible[.Sounds] &&
		cl.visible[.Inspector] &&
		cl.visible[.Arrangement],
	)
	testing.expect(t, !cl.visible[.Mixer] && !cl.visible[.Sequencer])
	testing.expect(t, cl.panel_rects[.Roll].w * cl.panel_rects[.Roll].h > (1440 * 818) / 2)

	// Verify Mix foreground Mixer + Spectrum.
	mix := ws.preset(.Mix)
	ml := check_strict_layout(t, &mix, {0, 60, 1440, 818}, mins, 1)
	testing.expect(t, ml.visible[.Mixer] && ml.visible[.Spectrum])
	testing.expect(t, !ml.visible[.Arrangement] && !ml.visible[.Roll])
	testing.expect(t, ml.panel_rects[.Mixer].w > ml.panel_rects[.Spectrum].w * 2)
	testing.expect_value(t, ml.panel_rects[.Mixer].h, 818)

	// Verify Arrange foreground Arrangement + Sounds + Inspector.
	arr := ws.preset(.Arrange)
	al := check_strict_layout(t, &arr, {0, 60, 1440, 818}, mins, 1)
	testing.expect(t, al.visible[.Arrangement] && al.visible[.Sounds] && al.visible[.Inspector])
	testing.expect(t, !al.visible[.Mixer] && !al.visible[.Roll])
	testing.expect(
		t,
		al.panel_rects[.Arrangement].w > 1100 && al.panel_rects[.Arrangement].h == 818,
	)
}

@(test)
show_behavior_and_subset_tabs :: proc(t: ^testing.T) {
	mins := sensible_mins()
	vp := ws.Rect{0, 60, 1440, 818}

	// Invalid workspace and invalid panel never crash or mutate.
	bad := ws.Workspace {
		root = ws.NONE,
	}
	testing.expect(t, !ws.show(&bad, .Mixer))
	w0 := ws.single(.Arrangement)
	testing.expect(t, !ws.show(&w0, ws.Panel(99)))

	// Subset tabbing: showing .Roll or .Sequencer inside .Mix tabs into Mixer's large pane
	// and activates the requested panel without shrinking Spectrum.
	mix := ws.preset(.Mix)
	l_before := ws.arrange(&mix, vp, mins, 1)
	testing.expect(t, ws.show(&mix, .Roll))
	testing.expect(t, ws.valid(&mix))
	l_after := check_strict_layout(t, &mix, vp, mins, 1)
	testing.expect_value(t, l_after.panel_rects[.Roll], l_before.panel_rects[.Mixer])
	testing.expect_value(t, l_after.panel_rects[.Spectrum], l_before.panel_rects[.Spectrum])
	rn, _, rok := ws.find(&mix, .Roll)
	testing.expect(t, rok && mix.nodes[rn].active == .Roll && mix.nodes[rn].tab_count == 2)

	// Showing already-present .Mixer activates it in-place without changing structure.
	testing.expect(t, ws.show(&mix, .Mixer))
	testing.expect_value(t, mix.nodes[rn].active, ws.Panel.Mixer)
	testing.expect_value(t, mix.nodes[rn].tab_count, 2)

	// Showing hidden sidebar panel (.Sounds) in .Mix attaches beside .Spectrum, preserving Mixer's full width.
	testing.expect(t, ws.show(&mix, .Sounds))
	l_sb := check_strict_layout(t, &mix, vp, mins, 1)
	testing.expect(
		t,
		l_sb.visible[.Sounds] &&
		l_sb.visible[.Spectrum] &&
		l_sb.visible[.Mixer] &&
		l_sb.visible[.Roll],
	)
	testing.expect_value(t, l_sb.panel_rects[.Mixer].w, l_before.panel_rects[.Mixer].w)

	// From EVERY single-panel seed (missing all preferred targets!), showing every other panel
	// always succeeds, preserves all previously visible panels, activates the new panel, and tiles strictly.
	for seed in ws.Panel {
		w := ws.single(seed)
		expected: [ws.Panel]bool
		expected[seed] = true
		for p in ws.Panel {
			testing.expect(t, ws.show(&w, p))
			expected[p] = true
			testing.expect(t, ws.valid(&w))
			ni, _, ok := ws.find(&w, p)
			testing.expect(t, ok && w.nodes[ni].active == p)
			for prev in ws.Panel {
				if expected[prev] {
					_, _, still_ok := ws.find(&w, prev)
					testing.expect(t, still_ok)
				}
			}
			check_strict_layout(t, &w, {0, 0, 1060, 680}, mins, 1)
		}
	}

	// Preset round-trip with format encode/decode stays valid and identical in arrangement.
	for p in ws.Preset {
		w := ws.preset(p)
		data, enc_err := ws.encode(&w)
		testing.expect_value(t, enc_err, "")
		decoded, dec_err := ws.decode(data)
		testing.expect_value(t, dec_err, "")
		testing.expect(t, ws.valid(&decoded))
		delete(data)
		l1 := ws.arrange(&w, vp, mins, 1)
		l2 := ws.arrange(&decoded, vp, mins, 1)
		for panel in ws.Panel {
			testing.expect_value(t, l1.visible[panel], l2.visible[panel])
			testing.expect_value(t, l1.panel_rects[panel], l2.panel_rects[panel])
		}
	}
}
