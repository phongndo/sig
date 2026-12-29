package api

import "../model"
import "core:encoding/json"

// Keep the ranges, units and defaults in sync with model validation. Rules
// that cannot be expressed as a simple continuous interval are called out.
Effect_Schema :: struct {
	compressor, limiter, convolver, eq, custom_dsp: []model.Parameter_Info,
	builtin_impulses:                               [3]string,
	custom_dsp_modes:                               [7]string,
	max_effects, max_per_track, max_convolvers:     int,
	rules:                                          [6]string,
}

@(private)
effect_schema :: proc() -> Effect_Schema {
	return {
		compressor = model.effect_parameters("compressor"),
		limiter = model.effect_parameters("limiter"),
		convolver = model.effect_parameters("convolver"),
		eq = model.effect_parameters("eq"),
		custom_dsp = model.effect_parameters("custom_dsp"),
		builtin_impulses = {":studio", ":hall", ":plate"},
		custom_dsp_modes = {
			":soft_clip",
			":tape",
			":wavefold",
			":bitcrush",
			":ring_mod",
			":mid_side",
			"expr:<formula>",
		},
		max_effects = model.MAX_EFFECTS,
		max_per_track = model.MAX_TRACK_EFFECTS,
		max_convolvers = model.MAX_CONVOLVERS,
		rules = {
			"effect.insert requires track and asset. Use an empty track for master and an empty asset except for convolvers and custom_dsp.",
			"Convolver assets are built-in impulses or project sample IDs.",
			"custom_dsp assets are :soft_clip, :tape, :wavefold, :bitcrush, :ring_mod, :mid_side, or expr:<formula> (e.g. expr:tanh(x*drive)).",
			"A limiter must be the last active processor on its track, bus or master chain.",
			"true_peak accepts 0 or 1. detector_hp accepts 0 (off) or 20..500 Hz.",
			"effect.move uses a zero-based index within the owner chain.",
		},
	}
}

@(private)
effect_values :: proc(fx: ^model.Effect) -> json.Object {
	values := make(json.Object)
	for spec in model.effect_parameters(fx.kind) {
		values[spec.name] = model.effect_value(fx, spec.name)
	}
	return values
}
