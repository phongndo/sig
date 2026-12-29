package session

import "../model"

Effect_Insert :: struct {
	id, track, kind, asset: string,
}
Effect_Remove :: struct {
	id: string,
}
Effect_Bypass :: struct {
	id:    string,
	value: bool,
}
Effect_Move :: struct {
	id:    string,
	index: int,
}
Effect_Asset :: struct {
	id, asset: string,
}
Parameter_Set :: struct {
	effect, name: string,
	value:        f64,
}

@(private)
edit_effect_insert :: proc(d: ^Draft, c: Effect_Insert) -> string {
	if !model.valid_id(c.id) {return "invalid effect ID"}
	if model.index(d.effects[:], c.id) >= 0 {return "duplicate effect ID"}
	if len(model.effect_parameters(c.kind)) == 0 {return "unknown effect kind"}
	if c.track != "" && model.index(d.tracks[:], c.track) < 0 {return "unknown track"}
	append(&d.effects, model.Effect{id = c.id, track = c.track, kind = c.kind, asset = c.asset})
	return ""
}

@(private)
edit_effect_remove :: proc(d: ^Draft, c: Effect_Remove) -> string {
	i := model.index(d.effects[:], c.id)
	if i < 0 {return "unknown effect"}
	ordered_remove(&d.effects, i)
	for &m in d.macros {
		if len(m.targets) == 0 {continue}
		kept := make([dynamic]model.Macro_Target, 0, len(m.targets))
		for tgt in m.targets {
			if tgt.kind == "effect.param" && tgt.target == c.id {continue}
			append(&kept, tgt)
		}
		m.targets = kept[:] if len(kept) > 0 else nil
	}
	return ""
}

@(private)
edit_effect_bypass :: proc(d: ^Draft, c: Effect_Bypass) -> string {
	i := model.index(d.effects[:], c.id)
	if i < 0 {return "unknown effect"}
	d.effects[i].bypassed = c.value
	return ""
}

@(private)
edit_effect_move :: proc(d: ^Draft, c: Effect_Move) -> string {
	i := model.index(d.effects[:], c.id)
	if i < 0 {return "unknown effect"}
	owner := d.effects[i].track
	slots := make([dynamic]int, 0, model.MAX_TRACK_EFFECTS)
	pos := -1
	for fx, idx in d.effects {
		if fx.track == owner {
			if idx == i {pos = len(slots)}
			append(&slots, idx)
		}
	}
	if c.index < 0 || c.index >= len(slots) {return "effect index out of range"}
	if pos == c.index {return ""}
	moved := d.effects[slots[pos]]
	if c.index < pos {
		for k := pos; k > c.index; k -= 1 {
			d.effects[slots[k]] = d.effects[slots[k - 1]]
		}
	} else {
		for k := pos; k < c.index; k += 1 {
			d.effects[slots[k]] = d.effects[slots[k + 1]]
		}
	}
	d.effects[slots[c.index]] = moved
	return ""
}

@(private)
edit_effect_asset :: proc(d: ^Draft, c: Effect_Asset) -> string {
	i := model.index(d.effects[:], c.id)
	if i < 0 {return "unknown effect"}
	kind := d.effects[i].kind
	if kind != "convolver" && kind != "custom_dsp" {
		return "only convolver and custom_dsp support switching assets"
	}
	if kind == "convolver" && c.asset == "" {return "convolver requires an impulse asset"}
	if kind == "custom_dsp" && !model.effect_valid_custom_dsp_asset(c.asset) {
		return "invalid custom_dsp mode or formula"
	}
	d.effects[i].asset = c.asset
	return ""
}

@(private)
edit_parameter_set :: proc(d: ^Draft, c: Parameter_Set) -> string {
	i := model.index(d.effects[:], c.effect)
	if i < 0 {return "unknown effect"}
	return model.set_parameter(&d.effects[i], c.name, c.value)
}
