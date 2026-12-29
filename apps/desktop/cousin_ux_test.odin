// Proof tests for every desktop UX issue raised by the FL Studio musician:
//  1. Unclaustrophobic orchestral mixer density (Compact shows 25+ channels on 1920px; Normal never balloons)
//  2. Unified Convolver insert + in-place IR preset switching + live IR waveform cache + EQ + Track Delay
//  3. Strict Pattern Isolation in Piano Roll (Pattern 1 never bleeds into Pattern 2 by default)
package main

import "../../src/model"
import pref "../../src/preferences"
import "core:os"
import "core:testing"

@(test)
mixer_orchestral_compact_density_and_toggle :: proc(t: ^testing.T) {
	// On a 1920px screen with 64 orchestral tracks:
	// Compact density displays 25+ channels simultaneously (vs ~11 at old 130px).
	ml_compact := mixer_layout(1920, 120, 960, 64, 0, .Compact)
	ml_normal := mixer_layout(1920, 120, 960, 64, 0, .Normal)
	ml_wide := mixer_layout(1920, 120, 960, 64, 0, .Wide)
	testing.expectf(
		t,
		ml_compact.visible >= 25,
		"expected >=25 compact strips on 1920px, got %d",
		ml_compact.visible,
	)
	testing.expect(
		t,
		ml_compact.visible > ml_normal.visible && ml_normal.visible > ml_wide.visible,
	)
	// Even with only 4 tracks, Normal density never balloons into 284px "fat" strips!
	ml_four := mixer_layout(1920, 120, 960, 4, 0, .Normal)
	testing.expectf(
		t,
		ml_four.strip_w <= 150,
		"expected non-fat strips <= 150px, got %d",
		ml_four.strip_w,
	)
}

@(test)
unified_convolver_ir_switch_eq_and_track_delay_ui :: proc(t: ^testing.T) {
	dir, why := os.mkdir_temp("", "sig-cousin-ux-*", context.allocator)
	if !testing.expect(t, why == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)

	e.view = .Mixer
	e.space.focus = .Mixer
	dispatch(e, mix_button(.Inspect, 0))
	mix_page(&e.mix, .Add)
	ch := mix_channel(e)

	// Verify Add insert has ONE unified Convolver (not Convolver / Studio, Plate, Hall) + EQ!
	_, t0, _, _ := mix_choice(e, &ch, 0)
	_, t1, _, _ := mix_choice(e, &ch, 1)
	_, t2, _, _ := mix_choice(e, &ch, 2)
	_, t3, _, _ := mix_choice(e, &ch, 3)
	testing.expect_value(t, t0, "Compressor")
	testing.expect_value(t, t1, "Convolver")
	testing.expect_value(t, t2, "EQ")
	testing.expect_value(t, t3, "Limiter")

	// Insert unified Convolver -> switch IR preset in place (:studio -> :hall) without adding a 2nd insert!
	dispatch(e, mix_button(.Insert, 1))
	if !testing.expect(
		t,
		len(e.current.project.effects) == 1 && e.current.project.effects[0].kind == "convolver",
	) {return}
	testing.expect_value(t, e.current.project.effects[0].asset, ":studio")
	dispatch(e, mix_button(.Set_Asset, 2)) // Hall
	testing.expect_value(t, len(e.current.project.effects), 1)
	testing.expect_value(t, e.current.project.effects[0].asset, ":hall")

	// Insert native 4-band EQ!
	mix_page(&e.mix, .Add)
	dispatch(e, mix_button(.Insert, 2))
	testing.expect_value(t, len(e.current.project.effects), 2)
	testing.expect_value(t, e.current.project.effects[1].kind, "eq")

	// Set negative track delay (-80 ms) directly from the Mixer Inspector!
	mix_write(e, mix_button(.Track_Delay, 0), -80.0)
	testing.expect_value(
		t,
		model.track_delay_ms(e.current.project, e.current.project.tracks[0].id),
		-80.0,
	)
}

@(test)
piano_roll_strict_pattern_isolation_default :: proc(t: ^testing.T) {
	// Fresh defaults must isolate patterns strictly (no Pattern 1 notes bleeding into Pattern 2).
	cfg := pref.settings_default()
	testing.expect(t, !cfg.show_guides && cfg.guide_mode == .Off)

	e := new(Editor)
	defer free(e)
	p := model.Project {
		name = "Isolation",
	}
	slot := Snapshot {
		project = &p,
	}
	e.current = &slot
	e.settings.current = cfg
	e.hide_guides = !cfg.show_guides
	e.view = .Roll
	e.space.ready = true
	e.space.geometry.visible[.Roll] = true
	testing.expect(t, e.hide_guides && e.settings.current.guide_mode == .Off)

	// Cycling Guides: Off -> Pattern (same-pattern ghosts only) -> Arrangement (opt-in) -> Off.
	dispatch(e, {op = .Guides})
	testing.expect(t, !e.hide_guides && e.settings.current.guide_mode == .Pattern)
	dispatch(e, {op = .Guides})
	testing.expect(t, !e.hide_guides && e.settings.current.guide_mode == .Arrangement)
	dispatch(e, {op = .Guides})
	testing.expect(t, e.hide_guides && e.settings.current.guide_mode == .Off)
}
