package core_tests

import "../../src/api"
import "../../src/model"
import "../../src/session"
import "../../src/store"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
fx_fixture :: proc() -> ([]model.Track, []model.Sample) {
	tracks := make([]model.Track, 3)
	tracks[0] = {
		id   = "drums",
		name = "Drums",
	}
	tracks[1] = {
		id   = "bass",
		name = "Bass",
	}
	tracks[2] = {
		id   = "verb_bus",
		name = "Verb Bus",
	}
	samples := make([]model.Sample, 2)
	samples[0] = {
		id   = "kick",
		name = "Kick",
	}
	samples[1] = {
		id   = "room_ir",
		name = "Room IR",
	}
	return tracks, samples
}

@(test)
effects_parameter_schemas_static_and_defaults :: proc(t: ^testing.T) {
	comp := model.effect_parameters("compressor")
	lim := model.effect_parameters("limiter")
	conv := model.effect_parameters("convolver")
	eq := model.effect_parameters("eq")
	testing.expect_value(t, len(comp), 8)
	testing.expect_value(t, len(lim), 5)
	testing.expect_value(t, len(conv), 15)
	testing.expect_value(t, len(eq), 12)
	testing.expect(t, model.effect_parameters("unknown") == nil)
	testing.expect(t, model.effect_parameters("") == nil)

	// Calling twice returns the exact same static backing pointer (zero alloc).
	testing.expect(t, raw_data(comp) == raw_data(model.effect_parameters("compressor")))
	testing.expect(t, raw_data(lim) == raw_data(model.effect_parameters("limiter")))
	testing.expect(t, raw_data(conv) == raw_data(model.effect_parameters("convolver")))
	testing.expect(t, raw_data(eq) == raw_data(model.effect_parameters("eq")))

	// Verify sorted names, non-empty units, and defaults inside [minimum, maximum].
	for list in ([4][]model.Parameter_Info{comp, lim, conv, eq}) {
		for s, i in list {
			testing.expect(t, len(s.name) > 0 && len(s.unit) > 0)
			testing.expect(t, s.minimum <= s.initial && s.initial <= s.maximum)
			if i > 0 {testing.expect(t, list[i - 1].name < s.name)}
		}
	}

	// Verify defaults via effect_value on empty overrides.
	c_fx := model.Effect {
		id   = "c1",
		kind = "compressor",
	}
	testing.expect_value(t, model.effect_value(&c_fx, "threshold_db"), -18.0)
	testing.expect_value(t, model.effect_value(&c_fx, "ratio"), 4.0)
	testing.expect_value(t, model.effect_value(&c_fx, "knee_db"), 6.0)
	testing.expect_value(t, model.effect_value(&c_fx, "attack_ms"), 10.0)
	testing.expect_value(t, model.effect_value(&c_fx, "release_ms"), 100.0)
	testing.expect_value(t, model.effect_value(&c_fx, "makeup_db"), 0.0)
	testing.expect_value(t, model.effect_value(&c_fx, "mix"), 1.0)
	testing.expect_value(t, model.effect_value(&c_fx, "detector_hp"), 0.0)
	testing.expect_value(t, model.effect_value(&c_fx, "missing"), 0.0)
	testing.expect_value(t, model.effect_value(nil, "ratio"), 0.0)

	l_fx := model.Effect {
		id   = "l1",
		kind = "limiter",
	}
	testing.expect_value(t, model.effect_value(&l_fx, "ceiling_db"), -0.1)
	testing.expect_value(t, model.effect_value(&l_fx, "drive_db"), 0.0)
	testing.expect_value(t, model.effect_value(&l_fx, "release_ms"), 80.0)
	testing.expect_value(t, model.effect_value(&l_fx, "lookahead_ms"), 4.0)
	testing.expect_value(t, model.effect_value(&l_fx, "true_peak"), 0.0)

	r_fx := model.Effect {
		id    = "r1",
		kind  = "convolver",
		asset = ":hall",
	}
	testing.expect_value(t, model.effect_value(&r_fx, "wet"), 0.25)
	testing.expect_value(t, model.effect_value(&r_fx, "gain_db"), 0.0)
	testing.expect_value(t, model.effect_value(&r_fx, "pre_delay_ms"), 0.0)
}

@(test)
effects_set_parameter_copy_on_write_canonical_overrides :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	fx := model.Effect {
		id    = "c1",
		track = "drums",
		kind  = "compressor",
	}

	// Setting a default value stores no override.
	testing.expect_value(t, model.set_parameter(&fx, "ratio", 4.0), "")
	testing.expect_value(t, len(fx.parameters), 0)

	// Setting out-of-order params produces canonical alphabetical order.
	testing.expect_value(t, model.set_parameter(&fx, "threshold_db", -24.0), "")
	snap1 := fx.parameters
	testing.expect_value(t, len(snap1), 1)

	testing.expect_value(t, model.set_parameter(&fx, "attack_ms", 2.5), "")
	snap2 := fx.parameters
	testing.expect_value(t, len(snap2), 2)
	// Shared previous slice must not be mutated or aliased.
	testing.expect(t, raw_data(snap2) != raw_data(snap1))
	testing.expect_value(t, len(snap1), 1)
	testing.expect_value(t, snap1[0], model.Parameter{"threshold_db", -24.0})
	testing.expect_value(t, snap2[0], model.Parameter{"attack_ms", 2.5})
	testing.expect_value(t, snap2[1], model.Parameter{"threshold_db", -24.0})

	// Updating an existing override copies without mutating snap2.
	testing.expect_value(t, model.set_parameter(&fx, "threshold_db", -12.0), "")
	snap3 := fx.parameters
	testing.expect(t, raw_data(snap3) != raw_data(snap2))
	testing.expect_value(t, snap2[1].value, -24.0)
	testing.expect_value(t, snap3[1].value, -12.0)
	testing.expect_value(t, model.effect_value(&fx, "threshold_db"), -12.0)

	// Resetting back to default removes the override cleanly.
	testing.expect_value(t, model.set_parameter(&fx, "threshold_db", -18.0), "")
	testing.expect_value(t, len(fx.parameters), 1)
	testing.expect_value(t, fx.parameters[0], model.Parameter{"attack_ms", 2.5})
	testing.expect_value(t, model.set_parameter(&fx, "attack_ms", 10.0), "")
	testing.expect(t, fx.parameters == nil)

	// Invalid updates leave fx.parameters completely untouched.
	testing.expect_value(t, model.set_parameter(&fx, "detector_hp", 120.0), "")
	before := fx.parameters
	testing.expect(t, model.set_parameter(&fx, "detector_hp", 10.0) != "")
	testing.expect(t, model.set_parameter(&fx, "ratio", 0.5) != "")
	testing.expect(t, model.set_parameter(&fx, "ratio", math.nan_f64()) != "")
	testing.expect(t, model.set_parameter(&fx, "ratio", math.inf_f64(1)) != "")
	testing.expect(t, model.set_parameter(&fx, "unknown", 1.0) != "")
	testing.expect(t, model.set_parameter(nil, "ratio", 2.0) != "")
	testing.expect(t, raw_data(fx.parameters) == raw_data(before) && len(fx.parameters) == 1)
	testing.expect_value(t, fx.parameters[0], model.Parameter{"detector_hp", 120.0})

	// Negative zero normalizes to 0.0 and omits default override.
	neg_zero := -0.0
	testing.expect_value(t, model.set_parameter(&fx, "detector_hp", neg_zero), "")
	testing.expect(t, fx.parameters == nil)
}

@(test)
effects_validate_placement_limiter_assets_and_caps :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tracks, samples := fx_fixture()

	// Valid rich chain: compressor on track, convolver (sample + built-in) on bus/master,
	// active limiter last on master, bypassed effect after active limiter, and upstream
	// active track effect listed after master limiter in slice order.
	valid_chain := []model.Effect {
		{
			id = "c_drums",
			track = "drums",
			kind = "compressor",
			parameters = []model.Parameter{{"detector_hp", 80.0}, {"ratio", 6.0}},
		},
		{
			id = "ir_bus",
			track = "verb_bus",
			kind = "convolver",
			asset = "room_ir",
			parameters = []model.Parameter {
				{"gain_db", -3.0},
				{"pre_delay_ms", 25.0},
				{"wet", 0.4},
			},
		},
		{id = "ir_m", track = "", kind = "convolver", asset = ":plate"},
		{
			id = "lim_m",
			track = "",
			kind = "limiter",
			parameters = []model.Parameter{{"ceiling_db", -1.0}, {"true_peak", 1.0}},
		},
		{id = "c_m_off", track = "", kind = "compressor", bypassed = true},
		{id = "c_bass", track = "bass", kind = "compressor"},
	}
	testing.expect_value(t, model.validate_effects(tracks, samples, valid_chain), "")

	// All three built-in convolver IRs are accepted.
	for ir in ([3]string{":studio", ":hall", ":plate"}) {
		fx := []model.Effect{{id = "v1", track = "verb_bus", kind = "convolver", asset = ir}}
		testing.expect_value(t, model.validate_effects(tracks, samples, fx), "")
	}

	// Each owner can end its active chain with one limiter.
	testing.expect(
		t,
		model.validate_effects(
			tracks,
			samples,
			[]model.Effect {
				{id = "l1", track = "drums", kind = "limiter"},
				{id = "l2", kind = "limiter"},
			},
		) ==
		"",
	)
	testing.expect(
		t,
		model.validate_effects(
			tracks,
			samples,
			[]model.Effect {
				{id = "l1", track = "drums", kind = "limiter"},
				{id = "c", track = "drums", kind = "compressor"},
			},
		) !=
		"",
	)
	testing.expect(
		t,
		model.validate_effects(
			tracks,
			samples,
			[]model.Effect {
				{id = "l1", track = "", kind = "limiter"},
				{id = "c1", track = "", kind = "compressor"},
			},
		) !=
		"",
	)
	testing.expect(
		t,
		model.validate_effects(
			tracks,
			samples,
			[]model.Effect {
				{id = "l1", track = "", kind = "limiter"},
				{id = "l2", track = "", kind = "limiter"},
			},
		) !=
		"",
	)
	// Bypassed limiter before an active master compressor is permitted.
	testing.expect_value(
		t,
		model.validate_effects(
			tracks,
			samples,
			[]model.Effect {
				{id = "l1", track = "", kind = "limiter", bypassed = true},
				{id = "c1", track = "", kind = "compressor"},
			},
		),
		"",
	)

	// Asset rules: convolver requires valid sample or built-in; others require asset == "".
	bad_assets := []model.Effect {
		{id = "r1", track = "verb_bus", kind = "convolver", asset = ""},
		{id = "r2", track = "verb_bus", kind = "convolver", asset = ":cathedral"},
		{id = "r3", track = "verb_bus", kind = "convolver", asset = "missing_sample"},
		{id = "r4", track = "verb_bus", kind = "convolver", asset = "../bad"},
		{id = "c1", track = "drums", kind = "compressor", asset = "room_ir"},
		{id = "c2", track = "drums", kind = "compressor", asset = ":studio"},
		{id = "l1", track = "", kind = "limiter", asset = ":hall"},
	}
	for fx in bad_assets {
		testing.expectf(
			t,
			model.validate_effects(tracks, samples, []model.Effect{fx}) != "",
			"expected bad asset error for %s/%s",
			fx.kind,
			fx.asset,
		)
	}

	// ID and track reference checks.
	testing.expect(
		t,
		model.validate_effects(
			tracks,
			samples,
			[]model.Effect{{id = "Bad_ID", track = "", kind = "compressor"}},
		) !=
		"",
	)
	testing.expect(
		t,
		model.validate_effects(
			tracks,
			samples,
			[]model.Effect {
				{id = "dup", track = "drums", kind = "compressor"},
				{id = "dup", track = "bass", kind = "compressor"},
			},
		) !=
		"",
	)
	testing.expect(
		t,
		model.validate_effects(
			tracks,
			samples,
			[]model.Effect{{id = "c1", track = "ghost_track", kind = "compressor"}},
		) !=
		"",
	)
	testing.expect(
		t,
		model.validate_effects(
			tracks,
			samples,
			[]model.Effect{{id = "c1", track = "", kind = "flanger"}},
		) !=
		"",
	)

	// Cap: MAX_CONVOLVERS (even if one is bypassed).
	over_conv := make([]model.Effect, model.MAX_CONVOLVERS + 1)
	for &fx, i in over_conv {
		fx = {
			id       = fmt.aprintf("v%d", i),
			track    = "drums" if i % 2 == 0 else "bass",
			kind     = "convolver",
			asset    = ":studio" if i % 3 == 0 else ":hall" if i % 3 == 1 else ":plate",
			bypassed = i == model.MAX_CONVOLVERS,
		}
	}
	testing.expect(t, model.validate_effects(tracks, samples, over_conv) != "")

	// Cap: MAX_TRACK_EFFECTS per track and per master.
	over_track := make([]model.Effect, model.MAX_TRACK_EFFECTS + 1)
	for &fx, i in over_track {
		fx = {
			id    = fmt.aprintf("t%d", i),
			track = "drums",
			kind  = "compressor",
		}
	}
	testing.expect_value(
		t,
		model.validate_effects(tracks, samples, over_track[:model.MAX_TRACK_EFFECTS]),
		"",
	)
	testing.expect(t, model.validate_effects(tracks, samples, over_track) != "")

	over_master := make([]model.Effect, model.MAX_TRACK_EFFECTS + 1)
	for &fx, i in over_master {
		fx = {
			id    = fmt.aprintf("m%d", i),
			track = "",
			kind  = "compressor",
		}
	}
	testing.expect_value(
		t,
		model.validate_effects(tracks, samples, over_master[:model.MAX_TRACK_EFFECTS]),
		"",
	)
	testing.expect(t, model.validate_effects(tracks, samples, over_master) != "")

	// Cap: MAX_EFFECTS across tracks + master.
	many_tracks := make([]model.Track, model.MAX_EFFECTS / model.MAX_TRACK_EFFECTS + 1)
	for &tr, i in many_tracks {tr = {
			id   = fmt.aprintf("tr%d", i),
			name = "Track",
		}}
	over_total := make([]model.Effect, model.MAX_EFFECTS + 1)
	for &fx, i in over_total {
		tr :=
			"" if i < model.MAX_TRACK_EFFECTS else fmt.aprintf("tr%d", (i - model.MAX_TRACK_EFFECTS) / model.MAX_TRACK_EFFECTS)
		fx = {
			id    = fmt.aprintf("fx%d", i),
			track = tr,
			kind  = "compressor",
		}
	}
	testing.expect_value(
		t,
		model.validate_effects(many_tracks, samples, over_total[:model.MAX_EFFECTS]),
		"",
	)
	testing.expect(t, model.validate_effects(many_tracks, samples, over_total) != "")
}

@(test)
effects_validate_strict_units_duplicates_and_nonfinite :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tracks, samples := fx_fixture()
	nan := math.nan_f64()
	pinf := math.inf_f64(1)
	ninf := math.inf_f64(-1)

	bad_cases := []model.Effect {
		// Duplicate parameters.
		{
			id = "d1",
			track = "drums",
			kind = "compressor",
			parameters = []model.Parameter{{"ratio", 4.0}, {"ratio", 6.0}},
		},
		// Unknown parameter.
		{
			id = "u1",
			track = "drums",
			kind = "compressor",
			parameters = []model.Parameter{{"wet", 0.5}},
		},
		// Non-finite values.
		{
			id = "nf1",
			track = "drums",
			kind = "compressor",
			parameters = []model.Parameter{{"threshold_db", nan}},
		},
		{
			id = "nf2",
			track = "",
			kind = "limiter",
			parameters = []model.Parameter{{"drive_db", pinf}},
		},
		{
			id = "nf3",
			track = "verb_bus",
			kind = "convolver",
			asset = ":studio",
			parameters = []model.Parameter{{"gain_db", ninf}},
		},
		// Strict unit values: true_peak must be 0 or 1; detector_hp 0 or 20..500.
		{
			id = "tp1",
			track = "",
			kind = "limiter",
			parameters = []model.Parameter{{"true_peak", 0.5}},
		},
		{
			id = "tp2",
			track = "",
			kind = "limiter",
			parameters = []model.Parameter{{"true_peak", 2.0}},
		},
		{
			id = "hp1",
			track = "drums",
			kind = "compressor",
			parameters = []model.Parameter{{"detector_hp", 10.0}},
		},
		{
			id = "hp2",
			track = "drums",
			kind = "compressor",
			parameters = []model.Parameter{{"detector_hp", -1.0}},
		},
		{
			id = "hp3",
			track = "drums",
			kind = "compressor",
			parameters = []model.Parameter{{"detector_hp", 501.0}},
		},
		// Out-of-range bounds across all three kinds.
		{
			id = "r_lo",
			track = "drums",
			kind = "compressor",
			parameters = []model.Parameter{{"ratio", 0.99}},
		},
		{
			id = "r_hi",
			track = "drums",
			kind = "compressor",
			parameters = []model.Parameter{{"attack_ms", 0.01}},
		},
		{
			id = "lim_la",
			track = "",
			kind = "limiter",
			parameters = []model.Parameter{{"lookahead_ms", 0.5}},
		},
		{
			id = "lim_c",
			track = "",
			kind = "limiter",
			parameters = []model.Parameter{{"ceiling_db", 0.1}},
		},
		{
			id = "conv_g",
			track = "verb_bus",
			kind = "convolver",
			asset = ":hall",
			parameters = []model.Parameter{{"gain_db", 12.5}},
		},
		{
			id = "conv_pd",
			track = "verb_bus",
			kind = "convolver",
			asset = ":hall",
			parameters = []model.Parameter{{"pre_delay_ms", 251.0}},
		},
		{
			id = "conv_w",
			track = "verb_bus",
			kind = "convolver",
			asset = ":hall",
			parameters = []model.Parameter{{"wet", -0.01}},
		},
	}

	for fx in bad_cases {
		testing.expectf(
			t,
			model.validate_effects(tracks, samples, []model.Effect{fx}) != "",
			"expected validation failure for %s",
			fx.id,
		)
	}

	// Exact boundary values pass.
	boundary_ok := []model.Effect {
		{
			id = "c_ok",
			track = "drums",
			kind = "compressor",
			parameters = []model.Parameter {
				{"attack_ms", 0.05},
				{"detector_hp", 20.0},
				{"knee_db", 24.0},
				{"makeup_db", -24.0},
				{"mix", 0.0},
				{"ratio", 100.0},
				{"release_ms", 2500.0},
				{"threshold_db", -60.0},
			},
		},
		{
			id = "r_ok",
			track = "verb_bus",
			kind = "convolver",
			asset = ":studio",
			parameters = []model.Parameter {
				{"gain_db", -24.0},
				{"pre_delay_ms", 250.0},
				{"wet", 1.0},
			},
		},
		{
			id = "l_ok",
			track = "",
			kind = "limiter",
			parameters = []model.Parameter {
				{"ceiling_db", 0.0},
				{"drive_db", 36.0},
				{"lookahead_ms", 5.0},
				{"release_ms", 2000.0},
				{"true_peak", 1.0},
			},
		},
	}
	testing.expect_value(t, model.validate_effects(tracks, samples, boundary_ok), "")
}

@(test)
api_effect_commands_schema_and_decode :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	s := api.schemas()
	ins, has_ins := s["effect.insert"]
	rem, has_rem := s["effect.remove"]
	byp, has_byp := s["effect.bypass"]
	mov, has_mov := s["effect.move"]
	par, has_par := s["parameter.set"]
	testing.expect(t, has_ins && has_rem && has_byp && has_mov && has_par)
	testing.expect_value(t, ins["id"], "string")
	testing.expect_value(t, ins["track"], "string")
	testing.expect_value(t, ins["kind"], "string")
	testing.expect_value(t, ins["asset"], "string")
	testing.expect_value(t, rem["id"], "string")
	testing.expect_value(t, byp["id"], "string")
	testing.expect_value(t, byp["value"], "boolean")
	testing.expect_value(t, mov["id"], "string")
	testing.expect_value(t, mov["index"], "integer")
	testing.expect_value(t, par["effect"], "string")
	testing.expect_value(t, par["name"], "string")
	testing.expect_value(t, par["value"], "number")

	valid :=
		`{"version":1,"commands":[` +
		`{"op":"effect.insert","id":"c1","track":"drums","kind":"compressor","asset":""},` +
		`{"op":"effect.bypass","id":"c1","value":true},` +
		`{"op":"effect.move","id":"c1","index":0},` +
		`{"op":"parameter.set","effect":"c1","name":"ratio","value":6},` +
		`{"op":"parameter.set","effect":"c1","name":"threshold_db","value":-20.5},` +
		`{"op":"effect.remove","id":"c1"}` +
		`]}`
	parsed, p_err := json.parse(transmute([]byte)valid, .JSON, true)
	testing.expect(t, p_err == nil)
	b, b_err := api.batch(parsed.(json.Object), "test", false)
	testing.expect_value(t, b_err, "")
	if !testing.expect_value(t, len(b.commands), 6) {return}
	c0, ok0 := b.commands[0].(session.Effect_Insert)
	c1, ok1 := b.commands[1].(session.Effect_Bypass)
	c2, ok2 := b.commands[2].(session.Effect_Move)
	c3, ok3 := b.commands[3].(session.Parameter_Set)
	c4, ok4 := b.commands[4].(session.Parameter_Set)
	c5, ok5 := b.commands[5].(session.Effect_Remove)
	testing.expect(t, ok0 && ok1 && ok2 && ok3 && ok4 && ok5)
	testing.expect_value(t, c0, session.Effect_Insert{"c1", "drums", "compressor", ""})
	testing.expect_value(t, c1, session.Effect_Bypass{"c1", true})
	testing.expect_value(t, c2, session.Effect_Move{"c1", 0})
	testing.expect_value(t, c3, session.Parameter_Set{"c1", "ratio", 6.0})
	testing.expect_value(t, c4, session.Parameter_Set{"c1", "threshold_db", -20.5})
	testing.expect_value(t, c5, session.Effect_Remove{"c1"})

	bad_batches := []string {
		`{"version":1,"commands":[{"op":"effect.insert","id":"c1","track":"drums","kind":"compressor"}]}`,
		`{"version":1,"commands":[{"op":"effect.insert","id":"c1","track":"drums","kind":"compressor","asset":"","extra":1}]}`,
		`{"version":1,"commands":[{"op":"effect.remove","id":"c1","track":"drums"}]}`,
		`{"version":1,"commands":[{"op":"effect.bypass","id":"c1","value":1}]}`,
		`{"version":1,"commands":[{"op":"effect.move","id":"c1","index":"0"}]}`,
		`{"version":1,"commands":[{"op":"parameter.set","effect":"c1","name":"ratio","value":"4"}]}`,
		`{"version":1,"commands":[{"op":"parameter.set","effect":"c1","name":"ratio"}]}`,
	}
	for bad in bad_batches {
		v, e := json.parse(transmute([]byte)bad, .JSON, true)
		testing.expect(t, e == nil)
		_, why := api.batch(v.(json.Object), "test", false)
		testing.expectf(t, why != "", "bad batch accepted: %s", bad)
	}
}

@(test)
session_effects_transactions_reordering_and_history :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	owner_ids :: proc(effects: []model.Effect, owner: string) -> []string {
		out := make([dynamic]string)
		for fx in effects {if fx.track == owner {append(&out, fx.id)}}
		return out[:]
	}

	s := session.create("Effects")
	testing.expect_value(t, s.schema, session.SCHEMA)

	// Setup tracks, sample, interleaved track + master chains.
	testing.expect_value(
		t,
		session.apply(
			&s,
			{
				origin = "test",
				commands = []session.Command {
					session.Track_Create{"drums", "Drums"},
					session.Track_Create{"bus", "Bus"},
					session.Import{"room_ir", "Room IR"},
					session.Effect_Insert{"d1", "drums", "compressor", ""},
					session.Effect_Insert{"m1", "", "convolver", ":studio"},
					session.Effect_Insert{"d2", "drums", "convolver", "room_ir"},
					session.Effect_Insert{"m2", "", "limiter", ""},
					session.Effect_Insert{"d3", "drums", "compressor", ""},
					session.Parameter_Set{"d1", "threshold_db", -24.0},
					session.Parameter_Set{"d1", "attack_ms", 2.0},
					session.Parameter_Set{"m2", "true_peak", 1.0},
				},
			},
		),
		"",
	)
	testing.expect_value(t, len(s.project.effects), 5)
	testing.expect_value(t, len(s.project.effects[0].parameters), 2)
	testing.expect_value(t, s.project.effects[0].parameters[0], model.Parameter{"attack_ms", 2.0})
	testing.expect_value(
		t,
		s.project.effects[0].parameters[1],
		model.Parameter{"threshold_db", -24.0},
	)

	// Reorder within owner's chain without disturbing master chain.
	testing.expect_value(
		t,
		session.apply(
			&s,
			{
				origin = "test",
				commands = []session.Command {
					session.Effect_Move{"d3", 0},
					session.Effect_Bypass{"d2", true},
					session.Parameter_Set{"d1", "threshold_db", -12.0},
				},
			},
		),
		"",
	)
	drums_after := owner_ids(s.project.effects, "drums")
	master_after := owner_ids(s.project.effects, "")
	testing.expect_value(t, len(drums_after), 3)
	testing.expect_value(t, drums_after[0], "d3")
	testing.expect_value(t, drums_after[1], "d1")
	testing.expect_value(t, drums_after[2], "d2")
	testing.expect_value(t, len(master_after), 2)
	testing.expect_value(t, master_after[0], "m1")
	testing.expect_value(t, master_after[1], "m2")
	testing.expect_value(t, s.project.effects[4].bypassed, true)

	// Verify copy-on-write: previous undo snapshot parameter slice was NOT mutated.
	prev_d1 := s.undo[len(s.undo) - 1].project.effects[0]
	testing.expect_value(t, prev_d1.id, "d1")
	testing.expect_value(t, prev_d1.parameters[1], model.Parameter{"threshold_db", -24.0})
	curr_d1 := s.project.effects[2]
	testing.expect_value(t, curr_d1.id, "d1")
	testing.expect_value(t, curr_d1.parameters[1], model.Parameter{"threshold_db", -12.0})

	// Atomic multi-command batch: insert master compressor and move it before active limiter.
	testing.expect_value(
		t,
		session.apply(
			&s,
			{
				origin = "test",
				commands = []session.Command {
					session.Effect_Insert{"m0", "", "compressor", ""},
					session.Effect_Move{"m0", 1},
				},
			},
		),
		"",
	)
	master_reordered := owner_ids(s.project.effects, "")
	testing.expect_value(t, len(master_reordered), 3)
	testing.expect_value(t, master_reordered[0], "m1")
	testing.expect_value(t, master_reordered[1], "m0")
	testing.expect_value(t, master_reordered[2], "m2")

	// Dry run validates without changing revision or project.
	rev_before := s.revision
	testing.expect_value(
		t,
		session.apply(
			&s,
			{
				origin = "test",
				dry_run = true,
				commands = []session.Command{session.Effect_Remove{"d3"}},
			},
		),
		"",
	)
	testing.expect_value(t, s.revision, rev_before)
	testing.expect_value(t, len(s.project.effects), 6)

	// Invalid batches are rejected atomically, leaving revision and effects unchanged.
	invalid_batches := [][]session.Command {
		// Active compressor appended after active master limiter (not moved before it).
		{session.Effect_Insert{"m_after", "", "compressor", ""}},
		// Move active master limiter earlier than active master compressor.
		{session.Effect_Move{"m2", 0}},
		// A limiter followed by another active processor on the same bus.
		{
			session.Effect_Insert{"l_bad", "bus", "limiter", ""},
			session.Effect_Insert{"late", "bus", "compressor", ""},
		},
		// Compressor with asset; convolver missing/bad asset.
		{session.Effect_Insert{"c_bad", "bus", "compressor", ":studio"}},
		{session.Effect_Insert{"v_bad", "bus", "convolver", ""}},
		{session.Effect_Insert{"v_bad2", "bus", "convolver", "missing_ir"}},
		// Invalid convolver trim bounds (ir_start >= ir_end).
		{session.Parameter_Set{"v1", "ir_start", 0.9}, session.Parameter_Set{"v1", "ir_end", 0.8}},
		// Out-of-range move index.
		{session.Effect_Move{"d1", -1}},
		{session.Effect_Move{"d1", 3}},
		// Unknown effect/track/kind/param, duplicate ID, non-finite/out-of-range value.
		{session.Effect_Remove{"missing"}},
		{session.Effect_Bypass{"missing", true}},
		{session.Effect_Move{"missing", 0}},
		{session.Parameter_Set{"missing", "ratio", 2.0}},
		{session.Parameter_Set{"d1", "unknown", 2.0}},
		{session.Parameter_Set{"d1", "ratio", math.nan_f64()}},
		{session.Parameter_Set{"d1", "ratio", math.inf_f64(1)}},
		{session.Parameter_Set{"m2", "true_peak", 0.5}},
		{session.Effect_Insert{"d1", "bus", "compressor", ""}},
		{session.Effect_Insert{"x1", "ghost", "compressor", ""}},
		{session.Effect_Insert{"x2", "bus", "flanger", ""}},
		// Removing a track still owning effects fails atomically.
		{session.Track_Remove{"drums"}},
	}
	for cmds, idx in invalid_batches {
		testing.expectf(
			t,
			session.apply(&s, {origin = "test", commands = cmds}) != "",
			"invalid effect batch #%d accepted",
			idx,
		)
	}
	testing.expect_value(t, s.revision, rev_before)
	testing.expect_value(t, len(s.project.effects), 6)

	// Atomic track removal together with all its effects succeeds.
	testing.expect_value(
		t,
		session.apply(
			&s,
			{
				origin = "test",
				commands = []session.Command {
					session.Effect_Remove{"d1"},
					session.Effect_Remove{"d2"},
					session.Effect_Remove{"d3"},
					session.Track_Remove{"drums"},
				},
			},
		),
		"",
	)
	testing.expect_value(t, len(s.project.effects), 3)

	// Undo & redo restore and reapply exact chains and parameter overrides.
	testing.expect_value(t, session.travel(&s, false, nil, "test"), "")
	testing.expect_value(t, len(s.project.effects), 6)
	testing.expect_value(t, session.travel(&s, false, nil, "test"), "")
	testing.expect_value(t, len(s.project.effects), 5)
	testing.expect_value(t, session.travel(&s, false, nil, "test"), "")
	testing.expect_value(t, s.project.effects[0].id, "d1")
	testing.expect_value(
		t,
		s.project.effects[0].parameters[1],
		model.Parameter{"threshold_db", -24.0},
	)
	testing.expect_value(t, session.travel(&s, true, nil, "test"), "")
	testing.expect_value(
		t,
		s.project.effects[2].parameters[1],
		model.Parameter{"threshold_db", -12.0},
	)
	testing.expect_value(t, session.travel(&s, true, nil, "test"), "")
	testing.expect_value(t, len(s.project.effects), 6)
	testing.expect_value(t, session.travel(&s, true, nil, "test"), "")
	testing.expect_value(t, len(s.project.effects), 3)
}

@(test)
store_effect_roundtrip_detach_and_migrations :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, e := os.mkdir_temp("", "sig-schema7-*", context.allocator)
	testing.expect(t, e == nil)
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/fx.sigproj", tmp)
	testing.expect_value(t, store.create(root, "FX"), "")
	manifest_path := fmt.aprintf("%s/project.json", root)

	// Round-trip current schema across save, bit-identical encode, load, and Validated cache detach.
	b_arena: vm.Arena
	defer vm.arena_destroy(&b_arena)
	reloaded: ^session.State
	r_err: string
	{
		a1: vm.Arena
		defer vm.arena_destroy(&a1)
		context.allocator = vm.arena_allocator(&a1)

		s, l_err := store.load(root)
		testing.expect_value(t, l_err, "")
		if s == nil {return}
		testing.expect_value(t, s.schema, session.SCHEMA)
		testing.expect_value(
			t,
			session.apply(
				s,
				{
					origin = "test",
					commands = []session.Command {
						session.Track_Create{"drums", "Drums"},
						session.Track_Create{"bus", "Bus"},
						session.Mixer_Route{"drums", "bus"},
						session.Effect_Insert{"c1", "drums", "compressor", ""},
						session.Parameter_Set{"c1", "ratio", 8.0},
						session.Effect_Insert{"v1", "bus", "convolver", ":hall"},
						session.Parameter_Set{"v1", "wet", 0.5},
					},
				},
			),
			"",
		)
		testing.expect_value(
			t,
			session.apply(
				s,
				{
					origin = "test",
					commands = []session.Command {
						session.Effect_Insert{"l1", "", "limiter", ""},
						session.Effect_Bypass{"v1", true},
						session.Parameter_Set{"l1", "ceiling_db", -0.5},
					},
				},
			),
			"",
		)
		testing.expect_value(t, session.travel(s, false, nil, "test"), "")

		keep: store.Validated
		testing.expect_value(t, store.save(root, s, keep = &keep), "")
		raw, io_err := os.read_entire_file(manifest_path, context.allocator)
		testing.expect(t, io_err == nil)
		testing.expect(t, store.manifest(raw))
		ref_json, j_err := json.marshal(store.compress(s), {})
		testing.expect(t, j_err == nil)
		testing.expect_value(t, string(raw), string(ref_json))

		// Load via Validated cache into fresh arena b_arena, then destroy a1 before reading reloaded.
		context.allocator = vm.arena_allocator(&b_arena)
		reloaded, r_err = store.load(root, previous = &keep)
	}
	testing.expect_value(t, r_err, "")
	if reloaded == nil {return}
	testing.expect_value(t, reloaded.schema, session.SCHEMA)
	testing.expect_value(t, len(reloaded.project.effects), 2)
	testing.expect_value(t, reloaded.project.effects[0].id, "c1")
	testing.expect_value(
		t,
		reloaded.project.effects[0].parameters[0],
		model.Parameter{"ratio", 8.0},
	)
	testing.expect_value(t, reloaded.project.effects[1].id, "v1")
	testing.expect_value(t, reloaded.project.effects[1].asset, ":hall")
	testing.expect_value(t, reloaded.project.effects[1].bypassed, false)
	testing.expect_value(t, reloaded.project.effects[1].parameters[0], model.Parameter{"wet", 0.5})
	testing.expect_value(t, len(reloaded.redo), 1)
	testing.expect_value(t, len(reloaded.redo[0].project.effects), 3)
	testing.expect_value(t, reloaded.redo[0].project.effects[1].bypassed, true)
	testing.expect_value(t, reloaded.redo[0].project.effects[2].id, "l1")
	testing.expect_value(
		t,
		reloaded.redo[0].project.effects[2].parameters[0],
		model.Parameter{"ceiling_db", -0.5},
	)

	// Migrate legacy schemas 1..6 (head + undo + redo without effects) -> current schema with empty effects.
	legacy_manifests := []string {
		`{"schema":1,"revision":2,"project":{"name":"L1","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0}],"patterns":[],"clips":[],"samples":[]},"undo":[{"project":{"name":"L1","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":""}],"redo":[{"project":{"name":"L1","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":-3,"pan":0}],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":""}],"origin":"cli","request_id":""}`,
		`{"schema":2,"revision":1,"project":{"name":"L2","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[],"clips":[],"samples":[]},"undo":[{"project":{"name":"L2","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":""}],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":3,"revision":1,"project":{"name":"L3","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[{"id":"p","name":"P","length":3840,"notes":[{"id":"n","sample":"k","tick":0,"key":60,"velocity":100,"duration":0}]}],"clips":[{"id":"c","track":"a","pattern":"p","tick":0}],"samples":[{"id":"k","name":"K","loop_start":0,"loop_end":0}]},"undo":[{"project":{"name":"L3","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":""}],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":4,"revision":1,"project":{"name":"L4","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[],"clips":[],"samples":[]},"undo":[{"project":{"name":"L4","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":"","reuse":[]}],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":5,"revision":2,"project":{"name":"L5","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[{"id":"p","name":"P","length":3840,"notes":[]}],"clips":[{"id":"c","track":"a","pattern":"p","tick":0,"muted":false}],"samples":[]},"undo":[{"project":{"name":"L5","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":"","reuse":[]}],"redo":[{"project":{"name":"L5","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":"","reuse":[]}],"origin":"cli","request_id":""}`,
		`{"schema":6,"revision":2,"project":{"name":"L6","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0,"muted":false,"solo":false},{"id":"b","name":"B","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[],"clips":[],"samples":[],"routes":[{"source":"a","destination":"b","gain_db":0,"send":false}]},"undo":[{"project":{"name":"L6","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[],"clips":[],"samples":[],"routes":[]},"origin":"cli","request_id":"","reuse":[]}],"redo":[{"project":{"name":"L6","tempo_milli":120000,"tracks":[{"id":"a","name":"A","gain_db":0,"pan":0,"muted":false,"solo":false},{"id":"b","name":"B","gain_db":0,"pan":0,"muted":false,"solo":false}],"patterns":[],"clips":[],"samples":[],"routes":[{"source":"a","destination":"b","gain_db":-6,"send":true}]},"origin":"cli","request_id":"","reuse":[]}],"origin":"cli","request_id":""}`,
	}
	for m, idx in legacy_manifests {
		testing.expectf(
			t,
			store.manifest(transmute([]byte)m),
			"legacy v%d manifest rejected",
			idx + 1,
		)
		testing.expect(t, os.write_entire_file(manifest_path, m) == nil)
		loaded, err := store.load(root)
		testing.expectf(t, err == "", "legacy v%d load failed: %s", idx + 1, err)
		if loaded == nil {continue}
		testing.expect_value(t, loaded.schema, session.SCHEMA)
		testing.expect_value(t, len(loaded.project.effects), 0)
		for u in loaded.undo {testing.expect_value(t, len(u.project.effects), 0)}
		for r in loaded.redo {testing.expect_value(t, len(r.project.effects), 0)}
		if idx == 5 {
			testing.expect_value(t, len(loaded.project.routes), 1)
			testing.expect_value(t, loaded.project.routes[0], model.Route{"a", "b", 0, false})
			testing.expect_value(
				t,
				loaded.redo[0].project.routes[0],
				model.Route{"a", "b", -6, true},
			)
		}
	}

	// Reject mixed-version snapshots, missing/extra fields, bad effect/parameter shapes, schema 8.
	bad_manifests := []string {
		// Schema 6 with effects.
		`{"schema":6,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[],"effects":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 7 missing effects.
		`{"schema":7,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Schema 7 with effects but missing routes.
		`{"schema":7,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"effects":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Mixed schema 7 head with schema 6 undo.
		`{"schema":7,"revision":1,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[],"effects":[]},"undo":[{"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[]},"origin":"cli","request_id":"","reuse":[]}],"redo":[],"origin":"cli","request_id":""}`,
		// Mixed schema 7 head with schema 5 undo.
		`{"schema":7,"revision":1,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[],"effects":[]},"undo":[{"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":"","reuse":[]}],"redo":[],"origin":"cli","request_id":""}`,
		// Mixed schema 6 head with schema 7 undo.
		`{"schema":6,"revision":1,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[]},"undo":[{"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[],"effects":[]},"origin":"cli","request_id":"","reuse":[]}],"redo":[],"origin":"cli","request_id":""}`,
		// Mixed schema 6 head with schema 5 undo.
		`{"schema":6,"revision":1,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[]},"undo":[{"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[]},"origin":"cli","request_id":"","reuse":[]}],"redo":[],"origin":"cli","request_id":""}`,
		// Effect missing required field (asset) or null parameters.
		`{"schema":7,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[],"effects":[{"id":"c1","track":"","kind":"compressor","bypassed":false,"parameters":[]}]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":7,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[],"effects":[{"id":"c1","track":"","kind":"compressor","asset":"","bypassed":false,"parameters":null}]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Parameter missing value or extra field.
		`{"schema":7,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[],"effects":[{"id":"c1","track":"","kind":"compressor","asset":"","bypassed":false,"parameters":[{"name":"ratio"}]}]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		`{"schema":7,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[],"effects":[{"id":"c1","track":"","kind":"compressor","asset":"","bypassed":false,"parameters":[{"name":"ratio","value":4,"extra":1}]}]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
		// Unsupported future schema.
		`{"schema":9,"revision":0,"project":{"name":"A","tempo_milli":120000,"tracks":[],"patterns":[],"clips":[],"samples":[],"routes":[],"effects":[]},"undo":[],"redo":[],"origin":"cli","request_id":""}`,
	}
	for bad, i in bad_manifests {
		testing.expectf(t, !store.manifest(transmute([]byte)bad), "bad manifest #%d accepted", i)
		testing.expect(t, os.write_entire_file(manifest_path, bad) == nil)
		_, err := store.load(root)
		testing.expectf(t, err != "", "bad manifest #%d loaded", i)
	}

	// Length limits in store.expand and zero-alloc preflight rejection in store.encode.
	over_fx := make([]model.Effect, model.MAX_EFFECTS + 1)
	d_over_fx := store.Disk_State {
		schema = session.SCHEMA,
		project = {name = "Over", tempo_milli = 120000, effects = over_fx},
	}
	_, exp_err1 := store.expand(&d_over_fx)
	testing.expect(t, exp_err1 != "")

	over_params := make([]model.Parameter, model.MAX_EFFECT_PARAMS + 1)
	d_over_p := store.Disk_State {
		schema = session.SCHEMA,
		project = {
			name = "OverP",
			tempo_milli = 120000,
			effects = []model.Effect{{id = "c1", kind = "compressor", parameters = over_params}},
		},
	}
	_, exp_err2 := store.expand(&d_over_p)
	testing.expect(t, exp_err2 != "")

	huge := strings.repeat("x", store.MAX_ENCODE_BYTES + 1)
	tr: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tr, context.allocator)
	defer mem.tracking_allocator_destroy(&tr)
	got: []byte
	ok: bool
	{
		context.allocator = mem.tracking_allocator(&tr)
		got, ok = store.encode(
			{
				schema = session.SCHEMA,
				project = {
					name = "BigFX",
					tempo_milli = 120000,
					effects = []model.Effect {
						{
							id = "c1",
							kind = "compressor",
							parameters = []model.Parameter{{huge, 1.0}},
						},
					},
				},
			},
		)
	}
	testing.expect(t, !ok && got == nil && tr.total_allocation_count == 0)
}
