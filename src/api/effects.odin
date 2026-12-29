package api

import "../model"
import "core:encoding/json"

// Keep the ranges, units and defaults in sync with model validation. Rules
// that cannot be expressed as a simple continuous interval are called out.
Effect_Schema :: struct {
	compressor, limiter, convolver:             []model.Parameter_Info,
	builtin_impulses:                           [3]string,
	max_effects, max_per_track, max_convolvers: int,
	rules:                                      [5]string,
}

@(private)
effect_schema :: proc() -> Effect_Schema {
	return {
		compressor = model.effect_parameters("compressor"),
		limiter = model.effect_parameters("limiter"),
		convolver = model.effect_parameters("convolver"),
		builtin_impulses = {":studio", ":hall", ":plate"},
		max_effects = model.MAX_EFFECTS,
		max_per_track = model.MAX_TRACK_EFFECTS,
		max_convolvers = model.MAX_CONVOLVERS,
		rules = {
			"effect.insert requires track and asset. Use an empty track for master and an empty asset except for convolvers.",
			"Convolver assets are built-in impulses or project sample IDs.",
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
