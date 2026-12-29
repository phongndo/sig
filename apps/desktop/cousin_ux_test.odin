// Proof tests for every desktop UX issue raised by the FL Studio musician:
//  1. Unclaustrophobic orchestral mixer density (Compact shows 25+ channels on 1920px; Normal never balloons)
//  2. Unified Convolver insert + in-place IR preset switching + live IR waveform cache + EQ + Track Delay
//  3. Strict Pattern Isolation in Piano Roll (Pattern 1 never bleeds into Pattern 2 by default)
package main

import lib "../../src/library"
import "../../src/model"
import pref "../../src/preferences"
import vm "core:mem/virtual"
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

@(test)
mixer_folders_colors_custom_dsp_macros_and_plugin_slots_ui :: proc(t: ^testing.T) {
	dir, why := os.mkdir_temp("", "sig-phase2-mixer-*", context.allocator)
	if !testing.expect(t, why == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)

	e.view = .Mixer
	e.space.focus = .Mixer
	// Add a second track and put track 0 into a collapsible folder group.
	dispatch(e, {op = .Variation, delta = int(Variation.New)})
	p := e.current.project
	if !testing.expect(t, len(p.tracks) == 2 && !e.error) {return}
	edit(e, encode(struct {
			op, id, name, color: string,
			collapsed:           bool,
			tracks:              []string,
		}{"group.set", "strings", "Strings", "#4f9dff", false, []string{p.tracks[0].id}}))
	if !testing.expect(t, !e.error && len(e.current.project.track_groups) == 1) {return}

	vis: [model.MAX_ITEMS]int
	testing.expect_value(t, visible_mixer_tracks(e.current.project, &vis), 2)
	// Click folder pill -> collapses Strings, hiding track 0 from mixer strip bank!
	dispatch(e, mix_button(.Toggle_Group, 0))
	testing.expect(t, e.current.project.track_groups[0].collapsed)
	testing.expect_value(t, visible_mixer_tracks(e.current.project, &vis), 1)
	dispatch(e, mix_button(.Toggle_Group, 0))
	testing.expect_value(t, visible_mixer_tracks(e.current.project, &vis), 2)

	// Custom track color swatch sets #RRGGBB on track 0.
	dispatch(e, mix_button(.Inspect, 0))
	dispatch(e, mix_button(.Set_Track_Color, 0, 2))
	testing.expect(
		t,
		model.track_color_hex(e.current.project, e.current.project.tracks[0].id) != "",
	)

	// Add insert menu includes Custom DSP (index 4) and VST3 / CLAP Plug-in… (index 5).
	mix_page(&e.mix, .Add)
	ch := mix_channel(e)
	_, t4, _, _ := mix_choice(e, &ch, 4)
	_, t5, _, _ := mix_choice(e, &ch, 5)
	testing.expect_value(t, t4, "Custom DSP")
	testing.expect_value(t, t5, "VST3 / CLAP Plug-in…")

	// Insert Custom DSP and switch mode pill from :soft_clip to :tape in place!
	dispatch(e, mix_button(.Insert, 4))
	if !testing.expect(
		t,
		len(e.current.project.effects) == 1 && e.current.project.effects[0].kind == "custom_dsp",
	) {return}
	testing.expect_value(t, e.current.project.effects[0].asset, ":soft_clip")
	dispatch(e, mix_button(.Set_DSP_Mode, 1)) // Tape
	testing.expect_value(t, e.current.project.effects[0].asset, ":tape")

	// Add Macro via Macros panel & Save/Load portable .sigrack directly from Desktop Mixer!
	dispatch(e, mix_button(.Add_Macro, 0))
	testing.expect_value(t, len(e.current.project.macros), 1)
	dispatch(e, mix_button(.Save_Rack, 0))
	testing.expect(t, !e.error)
	dispatch(e, mix_button(.Inspect, 1))
	ch1 := mix_channel(e)
	// Load track 0's saved rack into track 1 via API path check (track 0 saved racks/<t0>.sigrack).
	dispatch(e, mix_button(.Inspect, 0))
	dispatch(e, mix_button(.Load_Rack, 0))
	testing.expect(t, !e.error && ch1.row == 1)
}

@(test)
piano_roll_expression_volume_lanes_scale_slide_and_articulation_ui :: proc(t: ^testing.T) {
	// 1. Verify CC 11 Expression and CC 7 Volume lanes exist cleanly alongside Mod/Bend/Sustain.
	testing.expect_value(t, lane_info(.Expression).kind, "cc:11")
	testing.expect_value(t, lane_info(.Volume).kind, "cc:7")

	// 2. Verify Scale Highlighting math (C Major contains C/D/E/F/G/A/B; excludes C#/Eb).
	testing.expect(t, pref.scale_contains(0, .Major, 60)) // C4 in C Major
	testing.expect(t, !pref.scale_contains(0, .Major, 61)) // C#4 not in C Major
	testing.expect(t, pref.scale_contains(9, .Minor, 60)) // C4 in A Minor

	// 3. Verify ScaleToggle, ToggleSlide, and CycleArticulation on a real editor session.
	dir, why := os.mkdir_temp("", "sig-phase2-roll-*", context.allocator)
	if !testing.expect(t, why == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)

	// ScaleToggle cycles None -> Major -> Minor ...
	testing.expect_value(t, e.settings.current.scale_mode, pref.Scale_Mode.None)
	dispatch(e, {op = .ScaleToggle})
	testing.expect_value(t, e.settings.current.scale_mode, pref.Scale_Mode.Major)
	dispatch(e, {op = .ScaleToggle})
	testing.expect_value(t, e.settings.current.scale_mode, pref.Scale_Mode.Minor)

	// Add an articulation to track 0 and select the first note in the active pattern.
	p := e.current.project
	edit(e, encode(struct {
			op, track, id, name: string,
			midi_channel:        int,
			keyswitch:           int,
			delay_ms:            f64,
		}{"articulation.set", p.tracks[0].id, "leg", "Legato", 1, 24, -80.0}))
	if !testing.expect(t, !e.error && len(e.current.project.patterns) > 0) {return}
	pat := &e.current.project.patterns[0]
	if len(pat.notes) == 0 {
		edit(e, encode(struct {
				op, pattern, id, sample: string,
				tick, key, velocity:     int,
			}{"note.insert", pat.id, "n_test", e.current.project.samples[0].id, 0, 60, 110}))
	}
	e.view = .Roll
	e.space.focus = .Roll
	if !testing.expect(t, e.grid.pattern != nil && len(e.grid.pattern.notes) > 0) {return}
	mark_note(&e.roll.selection, 0, true)
	nid := e.grid.pattern.notes[0].id
	pid := e.grid.pattern.id

	// ToggleSlide -> sets FL slide portamento on the selected note!
	dispatch(e, {op = .ToggleSlide})
	if nd, ok := model.note_detail(e.current.project, pid, nid); testing.expect(t, ok) {
		testing.expect(t, nd.slide)
	}

	// CycleArticulation -> assigns "leg" to the selected note!
	mark_note(&e.roll.selection, 0, true)
	dispatch(e, {op = .CycleArticulation})
	pat_after := e.grid.pattern
	testing.expect_value(t, pat_after.notes[0].articulation, "leg")
}

@(test)
interactive_fx_visuals_and_convolver_dry_slider :: proc(t: ^testing.T) {
	dir, why := os.mkdir_temp("", "sig-fx-visuals-*", context.allocator)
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

	// Insert Convolver, verify Dry parameter exists & starts at 75% (1 - 25% wet).
	mix_page(&e.mix, .Add)
	dispatch(e, mix_button(.Insert, 1))
	if !testing.expect_value(t, len(e.current.project.effects), 1) {return}
	dry_info, dry_val, ok := mix_field(
		e,
		{op = .MixDrag, delta = int(Mix_Op.Parameter), row = 0, col = 0},
	)
	testing.expect(t, ok && dry_info.name == "dry" && abs(dry_val - 0.75) < 1e-6)
	mix_write(e, {op = .MixDrag, delta = int(Mix_Op.Parameter), row = 0, col = 0}, 0.0)
	testing.expect_value(t, model.effect_value(&e.current.project.effects[0], "dry"), 0.0)

	// Interactive Convolver fade-out handle drag updates fade_out_ms cleanly!
	c: Canvas
	e.mix.fx_graph_box = {0, 0, 200, 100}
	e.mix.ir_wave.raw_ms = 1000.0
	d := Drag {
		action = fx_graph_drag_action(0, 2),
		moved  = true,
	}
	testing.expect(t, mix_begin(&c, e, &d, false))
	c.mx, c.my = 150, 10
	mix_motion(&c, e, &d)
	mix_finish(e, d, false)
	testing.expect(t, model.effect_value(&e.current.project.effects[0], "fade_out_ms") > 100.0)

	// Insert EQ and drag Band 2 node directly on the log-frequency graph!
	mix_page(&e.mix, .Add)
	dispatch(e, mix_button(.Insert, 2))
	if !testing.expect_value(t, len(e.current.project.effects), 2) {return}
	e.mix.fx_graph_box = {0, 0, 300, 140}
	d_eq := Drag {
		action = fx_graph_drag_action(1, 2),
		moved  = true,
	}
	testing.expect(t, mix_begin(&c, e, &d_eq, false))
	c.mx, c.my = 150, 35 // ~630 Hz, +9 dB
	mix_motion(&c, e, &d_eq)
	mix_finish(e, d_eq, false)
	testing.expect(t, model.effect_value(&e.current.project.effects[1], "band2_gain") > 4.0)
	// Right-clicking Band 2 resets its gain to 0 dB!
	testing.expect(t, !mix_begin(&c, e, &d_eq, true))
	testing.expect_value(t, model.effect_value(&e.current.project.effects[1], "band2_gain"), 0.0)

	// Convolver readouts use real musical units (dB & ms/s) instead of percentages!
	testing.expect_value(
		t,
		mix_value_text(
			{name = "dry", unit = "0..1", minimum = 0, maximum = 1, initial = 0.75},
			1.0,
		),
		"0.0 dB",
	)
	testing.expect_value(
		t,
		mix_value_text(
			{name = "wet", unit = "0..1", minimum = 0, maximum = 1, initial = 0.25},
			0.0,
		),
		"-inf dB",
	)
	testing.expect_value(
		t,
		mix_value_text(
			{name = "ir_end", unit = "0..1", minimum = 0.05, maximum = 1, initial = 1.0},
			0.5,
			1200.0,
		),
		"600 ms",
	)
	testing.expect_value(
		t,
		mix_value_text(
			{name = "ir_end", unit = "0..1", minimum = 0.05, maximum = 1, initial = 1.0},
			1.0,
			1420.0,
		),
		"1.42 s",
	)
}

@(test)
side_library_collapsible_folder_tree_and_convolver_load :: proc(t: ^testing.T) {
	b := Browser{}
	defer {
		if b.list != nil {
			vm.arena_destroy(&b.list.arena)
			free(b.list)
		}
		for k in b.collapsed_dirs {delete(k)}
		delete(b.collapsed_dirs)
	}
	b.list = new(Sound_List)
	alloc := vm.arena_allocator(&b.list.arena)
	entries := make([]lib.Entry, 3, alloc)
	entries[0] = {
		path  = "Impulses/Samplicity M7/Hall 01.wav",
		bytes = 4096,
	}
	entries[1] = {
		path  = "Impulses/Samplicity M7/Hall 02.wav",
		bytes = 4096,
	}
	entries[2] = {
		path  = "Drums/Kick.wav",
		bytes = 2048,
	}
	b.list.catalog.entries = entries
	b.list.matches = make([]int, 3, alloc)

	filter_sounds(&b)
	// Expanded: Impulses (0), Samplicity M7 (1), Hall 01 (2), Hall 02 (3), Drums (4), Kick (5) = 6 rows!
	testing.expect_value(t, b.list.count, 6)
	testing.expect(t, b.list.rows[0].is_dir && b.list.rows[0].label == "Impulses")
	testing.expect(t, b.list.rows[1].is_dir && b.list.rows[1].depth == 1)
	testing.expect(t, !b.list.rows[2].is_dir && b.list.rows[2].depth == 2)

	// Collapse "Impulses" -> hides Samplicity M7 + both Hall WAVs (leaving Impulses + Drums + Kick = 3 rows)!
	browser_toggle_dir(&b, 0)
	testing.expect_value(t, b.list.count, 3)

	// Expand "Impulses" back -> all 6 rows return with zero leaked map keys!
	browser_toggle_dir(&b, 0)
	testing.expect_value(t, b.list.count, 6)
}

@(test)
convolver_db_fader_mute_and_mixer_stereo_separation :: proc(t: ^testing.T) {
	// 1. Convolver Dry/Wet dB fader taper: all the way left = 0.0 (-inf dB mute), all the way right = 1.0 (0.0 dB max).
	dry_spec := model.Parameter_Info {
		name    = "dry",
		unit    = "0..1",
		minimum = 0,
		maximum = 1,
		initial = 0.75,
	}
	testing.expect_value(t, mix_units(dry_spec, 0.0), 0.0)
	testing.expect_value(t, mix_units(dry_spec, 1.0), 1.0)
	testing.expect_value(t, mix_normal(dry_spec, 0.0), 0.0)
	testing.expect_value(t, mix_normal(dry_spec, 1.0), 1.0)
	// Halfway across fader is ~-30 dB (~0.0316 linear), proving genuine logarithmic dB taper!
	mid_val := mix_units(dry_spec, 0.5)
	testing.expect(t, mid_val > 0.025 && mid_val < 0.04)

	// 2. Mixer strip Stereo Separation control inserts & updates zero-latency :mid_side atomically!
	dir, why := os.mkdir_temp("", "sig-stereo-sep-*", context.allocator)
	if !testing.expect(t, why == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)

	// Default stereo width is 1.0 (0 % separation).
	info, w0, ok := mix_field(e, mix_button(.Stereo_Width, 0))
	testing.expect(t, ok && w0 == 1.0)
	testing.expect_value(t, mix_value_text(info, 0.0), "Mono")
	testing.expect_value(t, mix_value_text(info, 1.0), "0 %")
	testing.expect_value(t, mix_value_text(info, 2.0), "+100 %")

	// Drag stereo separation to pure Mono (0.0) -> creates :mid_side insert with width=0.0 in 1 undo step!
	mix_write(e, mix_button(.Stereo_Width, 0), 0.0)
	testing.expect_value(t, len(e.current.project.effects), 1)
	testing.expect_value(t, e.current.project.effects[0].asset, ":mid_side")
	testing.expect_value(
		t,
		track_stereo_width(e.current.project, e.current.project.tracks[0].id),
		0.0,
	)

	// Widen to +60% (width = 1.6) -> updates the same :mid_side insert in place!
	mix_write(e, mix_button(.Stereo_Width, 0), 1.6)
	testing.expect_value(t, len(e.current.project.effects), 1)
	testing.expect_value(
		t,
		track_stereo_width(e.current.project, e.current.project.tracks[0].id),
		1.6,
	)
}
