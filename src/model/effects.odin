// Durable effects contract: parameter schemas, validation, and copy-on-write
// canonical overrides. Pure model layer with no DSP, file or UI dependencies.
package model

import "core:math"

MAX_EFFECTS :: 256
MAX_TRACK_EFFECTS :: 16
MAX_CONVOLVERS :: 16
MAX_EFFECT_PARAMS :: 16

Effect :: struct {
	id, track, kind, asset: string,
	bypassed:               bool,
	parameters:             []Parameter,
}

Parameter :: struct {
	name:  string,
	value: f64,
}

Parameter_Info :: struct {
	name, unit:                string,
	minimum, maximum, initial: f64,
}

// Static read-only schemas sorted canonically by parameter name.
// Ranges and defaults mirror the DSP kernels without importing src/dsp.
@(private = "file", rodata)
COMPRESSOR_PARAM_INFO := [8]Parameter_Info {
	{name = "attack_ms", unit = "ms", minimum = 0.05, maximum = 250.0, initial = 10.0},
	{name = "detector_hp", unit = "Hz", minimum = 0.0, maximum = 500.0, initial = 0.0},
	{name = "knee_db", unit = "dB", minimum = 0.0, maximum = 24.0, initial = 6.0},
	{name = "makeup_db", unit = "dB", minimum = -24.0, maximum = 24.0, initial = 0.0},
	{name = "mix", unit = "0..1", minimum = 0.0, maximum = 1.0, initial = 1.0},
	{name = "ratio", unit = ":1", minimum = 1.0, maximum = 100.0, initial = 4.0},
	{name = "release_ms", unit = "ms", minimum = 5.0, maximum = 2500.0, initial = 100.0},
	{name = "threshold_db", unit = "dB", minimum = -60.0, maximum = 0.0, initial = -18.0},
}

@(private = "file", rodata)
LIMITER_PARAM_INFO := [5]Parameter_Info {
	{name = "ceiling_db", unit = "dB", minimum = -24.0, maximum = 0.0, initial = -0.1},
	{name = "drive_db", unit = "dB", minimum = -24.0, maximum = 36.0, initial = 0.0},
	{name = "lookahead_ms", unit = "ms", minimum = 1.0, maximum = 5.0, initial = 4.0},
	{name = "release_ms", unit = "ms", minimum = 5.0, maximum = 2000.0, initial = 80.0},
	{name = "true_peak", unit = "bool", minimum = 0.0, maximum = 1.0, initial = 0.0},
}

@(private = "file", rodata)
CONVOLVER_PARAM_INFO := [15]Parameter_Info {
	{name = "dry", unit = "0..1", minimum = 0.0, maximum = 1.0, initial = 0.75},
	{name = "env1_x", unit = "0..1", minimum = 0.0, maximum = 1.0, initial = 0.0},
	{name = "env1_y", unit = "0..1", minimum = 0.0, maximum = 1.0, initial = 1.0},
	{name = "env2_x", unit = "0..1", minimum = 0.0, maximum = 1.0, initial = 0.0},
	{name = "env2_y", unit = "0..1", minimum = 0.0, maximum = 1.0, initial = 1.0},
	{name = "env3_x", unit = "0..1", minimum = 0.0, maximum = 1.0, initial = 0.0},
	{name = "env3_y", unit = "0..1", minimum = 0.0, maximum = 1.0, initial = 1.0},
	{name = "fade_in_ms", unit = "ms", minimum = 0.0, maximum = 2000.0, initial = 0.0},
	{name = "fade_out_ms", unit = "ms", minimum = 0.0, maximum = 5000.0, initial = 0.0},
	{name = "gain_db", unit = "dB", minimum = -24.0, maximum = 12.0, initial = 0.0},
	{name = "ir_end", unit = "0..1", minimum = 0.05, maximum = 1.0, initial = 1.0},
	{name = "ir_start", unit = "0..1", minimum = 0.0, maximum = 0.95, initial = 0.0},
	{name = "pre_delay_ms", unit = "ms", minimum = 0.0, maximum = 250.0, initial = 0.0},
	{name = "reverse", unit = "bool", minimum = 0.0, maximum = 1.0, initial = 0.0},
	{name = "wet", unit = "0..1", minimum = 0.0, maximum = 1.0, initial = 0.25},
}

@(private = "file", rodata)
EQ_PARAM_INFO := [12]Parameter_Info {
	{name = "band1_freq", unit = "Hz", minimum = 20.0, maximum = 500.0, initial = 80.0},
	{name = "band1_gain", unit = "dB", minimum = -18.0, maximum = 18.0, initial = 0.0},
	{name = "band2_freq", unit = "Hz", minimum = 60.0, maximum = 2000.0, initial = 320.0},
	{name = "band2_gain", unit = "dB", minimum = -18.0, maximum = 18.0, initial = 0.0},
	{name = "band2_q", unit = "Q", minimum = 0.3, maximum = 10.0, initial = 1.0},
	{name = "band3_freq", unit = "Hz", minimum = 300.0, maximum = 8000.0, initial = 1800.0},
	{name = "band3_gain", unit = "dB", minimum = -18.0, maximum = 18.0, initial = 0.0},
	{name = "band3_q", unit = "Q", minimum = 0.3, maximum = 10.0, initial = 1.0},
	{name = "band4_freq", unit = "Hz", minimum = 1500.0, maximum = 20000.0, initial = 8000.0},
	{name = "band4_gain", unit = "dB", minimum = -18.0, maximum = 18.0, initial = 0.0},
	{name = "high_pass_hz", unit = "Hz", minimum = 0.0, maximum = 500.0, initial = 0.0},
	{name = "output_db", unit = "dB", minimum = -24.0, maximum = 24.0, initial = 0.0},
}

@(private = "file", rodata)
CUSTOM_DSP_PARAM_INFO := [9]Parameter_Info {
	{name = "bias", unit = "-1..1", minimum = -1.0, maximum = 1.0, initial = 0.0},
	{name = "bits", unit = "bits", minimum = 2.0, maximum = 24.0, initial = 24.0},
	{name = "crush", unit = "x", minimum = 1.0, maximum = 64.0, initial = 1.0},
	{name = "drive", unit = "x", minimum = 0.1, maximum = 20.0, initial = 2.0},
	{name = "fold", unit = "x", minimum = 0.0, maximum = 10.0, initial = 1.0},
	{name = "mix", unit = "0..1", minimum = 0.0, maximum = 1.0, initial = 1.0},
	{name = "output_db", unit = "dB", minimum = -24.0, maximum = 24.0, initial = 0.0},
	{name = "tone_hz", unit = "Hz", minimum = 200.0, maximum = 20000.0, initial = 18000.0},
	{name = "width", unit = "0..2", minimum = 0.0, maximum = 2.0, initial = 1.0},
}

// Return the static read-only parameter table for a known effect kind, or nil.
effect_parameters :: proc(kind: string) -> []Parameter_Info {
	switch kind {
	case "compressor":
		return COMPRESSOR_PARAM_INFO[:]
	case "limiter":
		return LIMITER_PARAM_INFO[:]
	case "convolver":
		return CONVOLVER_PARAM_INFO[:]
	case "eq":
		return EQ_PARAM_INFO[:]
	case "custom_dsp":
		return CUSTOM_DSP_PARAM_INFO[:]
	}
	return nil
}

@(private = "file")
effect_param_index :: proc(specs: []Parameter_Info, name: string) -> int {
	for s, i in specs {
		if s.name == name {return i}
	}
	return -1
}

@(private = "file")
effect_finite :: proc(v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

@(private = "file")
effect_valid_value :: proc(kind: string, spec: Parameter_Info, value: f64) -> bool {
	if !effect_finite(value) {return false}
	if value < spec.minimum || value > spec.maximum {return false}
	if spec.unit == "bool" {
		return value == 0.0 || value == 1.0
	}
	if kind == "compressor" && spec.name == "detector_hp" {
		return value == 0.0 || value >= 20.0
	}
	if kind == "eq" && spec.name == "high_pass_hz" {
		return value == 0.0 || value >= 20.0
	}
	return true
}

@(private = "file")
effect_valid_builtin_ir :: proc(asset: string) -> bool {
	return asset == ":studio" || asset == ":hall" || asset == ":plate"
}

effect_valid_custom_dsp_asset :: proc(asset: string) -> bool {
	switch asset {
	case "", ":soft_clip", ":tape", ":wavefold", ":bitcrush", ":ring_mod", ":mid_side":
		return true
	}
	if len(asset) > 5 && asset[:5] == "expr:" && len(asset) <= 133 {
		for i in 5 ..< len(asset) {
			c := asset[i]
			if c < 32 || c > 126 {return false}
		}
		return true
	}
	return false
}

@(private = "file")
effect_norm_zero :: proc(v: f64) -> f64 {
	return 0.0 if v == 0.0 else v
}

// Return true if fx stores an explicit parameter override for name.
effect_has_param :: proc(fx: ^Effect, name: string) -> bool {
	if fx == nil {return false}
	for p in fx.parameters {
		if p.name == name {return true}
	}
	return false
}

// Read an effect parameter value, falling back to its schema initial default.
// Returns 0 for nil effects, unknown kinds, or unknown parameter names.
effect_value :: proc(fx: ^Effect, name: string) -> f64 {
	if fx == nil {return 0.0}
	specs := effect_parameters(fx.kind)
	idx := effect_param_index(specs, name)
	if idx < 0 {return 0.0}
	spec := specs[idx]
	for p in fx.parameters {
		if p.name == name {
			if effect_valid_value(fx.kind, spec, p.value) {
				return effect_norm_zero(p.value)
			}
			return spec.initial
		}
	}
	return spec.initial
}

// Replace fx.parameters with a fresh canonical sorted override slice (omitting
// values equal to schema defaults). Never mutates the previous slice backing
// memory, and leaves fx.parameters untouched on error.
set_parameter :: proc(fx: ^Effect, name: string, value: f64) -> string {
	if fx == nil {return "missing effect"}
	specs := effect_parameters(fx.kind)
	if len(specs) == 0 {return "unknown effect kind"}
	target := effect_param_index(specs, name)
	if target < 0 {return "unknown effect parameter"}
	if !effect_valid_value(fx.kind, specs[target], value) {
		return "effect parameter value out of range"
	}

	has: [MAX_EFFECT_PARAMS]bool
	vals: [MAX_EFFECT_PARAMS]f64
	for p in fx.parameters {
		idx := effect_param_index(specs, p.name)
		if idx < 0 {return "unknown effect parameter"}
		if has[idx] {return "duplicate effect parameter"}
		if !effect_valid_value(fx.kind, specs[idx], p.value) {
			return "effect parameter value out of range"
		}
		norm := effect_norm_zero(p.value)
		if norm != specs[idx].initial {
			has[idx] = true
			vals[idx] = norm
		}
	}

	norm_new := effect_norm_zero(value)
	if norm_new == specs[target].initial {
		has[target] = false
		vals[target] = 0.0
	} else {
		has[target] = true
		vals[target] = norm_new
	}

	count := 0
	for i in 0 ..< len(specs) {
		if has[i] {count += 1}
	}
	if count == 0 {
		fx.parameters = nil
		return ""
	}
	out := make([]Parameter, count)
	pos := 0
	for i in 0 ..< len(specs) {
		if has[i] {
			out[pos] = Parameter {
				name  = specs[i].name,
				value = vals[i],
			}
			pos += 1
		}
	}
	fx.parameters = out
	return ""
}

// Validate a durable effects chain against tracks (including buses) and samples.
validate_effects :: proc(tracks: []Track, samples: []Sample, effects: []Effect) -> string {
	if len(effects) > MAX_EFFECTS {return "too many effects"}
	if len(tracks) > MAX_ITEMS {return "too many tracks"}

	master_count := 0
	track_counts: [MAX_ITEMS]int
	convolver_count := 0
	seen_limiter: [MAX_ITEMS + 1]bool

	for fx, i in effects {
		if !valid_id(fx.id) {return "invalid effect ID"}
		for j in 0 ..< i {
			if effects[j].id == fx.id {return "duplicate effect ID"}
		}

		specs := effect_parameters(fx.kind)
		if len(specs) == 0 {return "unknown effect kind"}

		owner := MAX_ITEMS // master
		if fx.track == "" {
			master_count += 1
			if master_count > MAX_TRACK_EFFECTS {return "too many effects on master"}
		} else {
			ti := index(tracks, fx.track)
			if !valid_id(fx.track) || ti < 0 {return "effect refers to missing track"}
			owner = ti
			track_counts[ti] += 1
			if track_counts[ti] > MAX_TRACK_EFFECTS {return "too many effects on track"}
		}

		switch fx.kind {
		case "limiter":
			if fx.asset != "" {return "limiter does not accept an asset"}
		case "compressor":
			if fx.asset != "" {return "compressor does not accept an asset"}
		case "eq":
			if fx.asset != "" {return "eq does not accept an asset"}
		case "custom_dsp":
			if !effect_valid_custom_dsp_asset(fx.asset) {
				return(
					"custom_dsp requires :soft_clip, :tape, :wavefold, :bitcrush, :ring_mod, :mid_side, or expr:<formula>" \
				)
			}
		case "convolver":
			convolver_count += 1
			if convolver_count > MAX_CONVOLVERS {return "too many convolvers"}
			if fx.asset == "" {return "convolver requires an impulse asset"}
			if !effect_valid_builtin_ir(fx.asset) {
				si := index(samples, fx.asset)
				if !valid_id(fx.asset) || si < 0 {
					return "convolver refers to missing sample or unknown built-in IR"
				}
				if samples[si].kind != "" {return "convolver requires a WAV or built-in IR"}
			}
			tmp := fx
			if effect_value(&tmp, "ir_end") - effect_value(&tmp, "ir_start") < 0.009999 {
				return "convolver ir_end must exceed ir_start"
			}
		}

		if !fx.bypassed {
			if seen_limiter[owner] {
				return "active limiter must be the last active processor in its chain"
			}
			if fx.kind == "limiter" {
				seen_limiter[owner] = true
			}
		}

		seen_param: [MAX_EFFECT_PARAMS]bool
		for p in fx.parameters {
			idx := effect_param_index(specs, p.name)
			if idx < 0 {return "unknown effect parameter"}
			if seen_param[idx] {return "duplicate effect parameter"}
			seen_param[idx] = true
			if !effect_valid_value(fx.kind, specs[idx], p.value) {
				return "effect parameter value out of range"
			}
		}
	}
	return ""
}
