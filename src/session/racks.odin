// Session commands for track negative/positive delay, articulation maps,
// MIDI CC fan-out, macro control surfaces, and persistent live plug-in slots.
package session

import "../model"
import "core:slice"

Track_Delay :: struct {
	id:       string,
	delay_ms: f64,
}

Track_CC_Fanout :: struct {
	id:  string,
	ccs: []int,
}

Articulation_Set :: struct {
	track, id, name: string,
	midi_channel:    int,
	keyswitch:       int,
	delay_ms:        f64,
}

Articulation_Remove :: struct {
	track, id: string,
}

Note_Articulation :: struct {
	pattern, id, articulation: string,
}

Macro_Set :: struct {
	id, name, track: string,
	value:           f64,
	bipolar:         bool,
}

Macro_Remove :: struct {
	id: string,
}

Macro_Link :: struct {
	macro, kind, track, target, param, curve: string,
	min, max:                                 f64,
}

Macro_Unlink :: struct {
	macro, kind, track, target, param: string,
}

Macro_Value :: struct {
	id:    string,
	value: f64,
}

Plugin_Slot_Insert :: struct {
	id, track, name, role, format, module_path, class_id, preset: string,
	multi_out_bus:                                                int,
}

Plugin_Slot_Remove :: struct {
	id: string,
}

Plugin_Slot_Bypass :: struct {
	id:    string,
	value: bool,
}

Plugin_Slot_Param :: struct {
	slot, param: string,
	value:       f64,
}

Plugin_Slot_Preset :: struct {
	id, preset: string,
}

Track_Color_Set :: struct {
	id, color: string,
}

Group_Set :: struct {
	id, name, color: string,
	collapsed:       bool,
	tracks:          []string,
}

Group_Remove :: struct {
	id: string,
}

Group_Collapse :: struct {
	id:        string,
	collapsed: bool,
}

Note_Detail_Set :: struct {
	pattern, id: string,
	pan:         f64,
	fine_pitch:  f64,
	slide:       bool,
}

@(private)
edit_track_delay :: proc(d: ^Draft, c: Track_Delay) -> string {
	if model.index(d.tracks[:], c.id) < 0 {return "unknown track"}
	if !model.valid_delay_ms(c.delay_ms) {return "track delay must be -500..500 ms"}
	found := -1
	for existing, i in d.track_delays {
		if existing.track == c.id {found = i; break}
	}
	if c.delay_ms == 0 {
		if found >= 0 {ordered_remove(&d.track_delays, found)}
		return ""
	}
	entry := model.Track_Delay {
		track    = c.id,
		delay_ms = c.delay_ms,
	}
	if found >= 0 {
		d.track_delays[found] = entry
	} else {
		append(&d.track_delays, entry)
	}
	return ""
}

@(private)
edit_track_cc_fanout :: proc(d: ^Draft, c: Track_CC_Fanout) -> string {
	if model.index(d.tracks[:], c.id) < 0 {return "unknown track"}
	// Replace all CC fanout entries for this track.
	for k := len(d.cc_fanout) - 1; k >= 0; k -= 1 {
		if d.cc_fanout[k].track == c.id {ordered_remove(&d.cc_fanout, k)}
	}
	for cc in c.ccs {
		append(&d.cc_fanout, model.CC_Fanout{track = c.id, cc = cc})
	}
	return model.validate_cc_fanout(d.tracks[:], d.cc_fanout[:])
}

@(private)
edit_articulation_set :: proc(d: ^Draft, c: Articulation_Set) -> string {
	if model.index(d.tracks[:], c.track) < 0 {return "unknown track"}
	art := model.Articulation {
		track        = c.track,
		id           = c.id,
		name         = c.name,
		midi_channel = c.midi_channel,
		keyswitch    = c.keyswitch,
		delay_ms     = 0.0 if c.delay_ms == 0 else c.delay_ms,
	}
	found := -1
	for existing, i in d.articulations {
		if existing.track == c.track && existing.id == c.id {found = i; break}
	}
	if found >= 0 {
		d.articulations[found] = art
	} else {
		append(&d.articulations, art)
	}
	return model.validate_articulations(d.tracks[:], d.articulations[:])
}

@(private)
edit_articulation_remove :: proc(d: ^Draft, c: Articulation_Remove) -> string {
	if model.index(d.tracks[:], c.track) < 0 {return "unknown track"}
	found := -1
	for existing, i in d.articulations {
		if existing.track == c.track && existing.id == c.id {found = i; break}
	}
	if found < 0 {return "unknown articulation"}
	ordered_remove(&d.articulations, found)
	return ""
}

@(private)
edit_note_articulation :: proc(d: ^Draft, c: Note_Articulation) -> string {
	l := d.lanes[c.pattern]
	if l == nil {return "unknown pattern"}
	i, exists := l.by_id[c.id]
	if !exists {return "unknown note"}
	if c.articulation != "" && !model.valid_id(c.articulation) {
		return "invalid articulation ID"
	}
	l.notes[i].articulation = c.articulation
	return ""
}

@(private)
apply_macro_targets :: proc(d: ^Draft, m: model.Macro) -> string {
	for tgt in m.targets {
		mapped := model.eval_macro_target(m.value, tgt)
		switch tgt.kind {
		case "track.gain":
			ti := model.index(d.tracks[:], tgt.track)
			if ti < 0 {return "macro target refers to missing track"}
			d.tracks[ti].gain_db = clamp(mapped, -120.0, 12.0)
		case "track.pan":
			ti := model.index(d.tracks[:], tgt.track)
			if ti < 0 {return "macro target refers to missing track"}
			d.tracks[ti].pan = clamp(mapped, -1.0, 1.0)
		case "track.delay":
			if err := edit_track_delay(
				d,
				{
					id = tgt.track,
					delay_ms = clamp(mapped, -model.MAX_TRACK_DELAY_MS, model.MAX_TRACK_DELAY_MS),
				},
			); err != "" {
				return err
			}
		case "effect.param":
			ei := model.index(d.effects[:], tgt.target)
			if ei < 0 {return "macro target refers to missing effect"}
			if err := model.set_parameter(&d.effects[ei], tgt.param, mapped); err != "" {
				return err
			}
		case "plugin.param":
			if err := edit_plugin_slot_param(
				d,
				{slot = tgt.target, param = tgt.param, value = mapped},
			); err != "" {
				return err
			}
		case "midi.cc":
		// Evaluated dynamically by the MIDI / live plug-in scheduler and control surface.
		}
	}
	return ""
}

@(private)
edit_macro_set :: proc(d: ^Draft, c: Macro_Set) -> string {
	if !model.valid_id(c.id) {return "invalid macro ID"}
	if !model.valid_name(c.name) {return "invalid macro name"}
	if c.track != "" && model.index(d.tracks[:], c.track) < 0 {return "unknown track"}
	if c.value < 0.0 || c.value > 1.0 {return "macro value must be 0..1"}
	i := model.index(d.macros[:], c.id)
	if i >= 0 {
		d.macros[i].name = c.name
		d.macros[i].track = c.track
		d.macros[i].value = c.value
		d.macros[i].bipolar = c.bipolar
		return apply_macro_targets(d, d.macros[i])
	}
	append(
		&d.macros,
		model.Macro {
			id = c.id,
			name = c.name,
			track = c.track,
			value = c.value,
			bipolar = c.bipolar,
		},
	)
	return ""
}

@(private)
edit_macro_remove :: proc(d: ^Draft, c: Macro_Remove) -> string {
	i := model.index(d.macros[:], c.id)
	if i < 0 {return "unknown macro"}
	ordered_remove(&d.macros, i)
	return ""
}

@(private)
edit_macro_link :: proc(d: ^Draft, c: Macro_Link) -> string {
	mi := model.index(d.macros[:], c.macro)
	if mi < 0 {return "unknown macro"}
	curve := c.curve if c.curve != "" else "linear"
	tgt := model.Macro_Target {
		kind   = c.kind,
		track  = c.track,
		target = c.target,
		param  = c.param,
		min    = c.min,
		max    = c.max,
		curve  = curve,
	}
	targets := slice.clone_to_dynamic(d.macros[mi].targets)
	replaced := false
	for &existing in targets {
		if existing.kind == tgt.kind &&
		   existing.track == tgt.track &&
		   existing.target == tgt.target &&
		   existing.param == tgt.param {
			existing = tgt
			replaced = true
			break
		}
	}
	if !replaced {append(&targets, tgt)}
	d.macros[mi].targets = targets[:]
	return apply_macro_targets(d, d.macros[mi])
}

@(private)
edit_macro_unlink :: proc(d: ^Draft, c: Macro_Unlink) -> string {
	mi := model.index(d.macros[:], c.macro)
	if mi < 0 {return "unknown macro"}
	targets := slice.clone_to_dynamic(d.macros[mi].targets)
	found := -1
	for existing, i in targets {
		if existing.kind == c.kind &&
		   existing.track == c.track &&
		   existing.target == c.target &&
		   existing.param == c.param {
			found = i
			break
		}
	}
	if found < 0 {return "unknown macro target"}
	ordered_remove(&targets, found)
	d.macros[mi].targets = targets[:] if len(targets) > 0 else nil
	return ""
}

@(private)
edit_macro_value :: proc(d: ^Draft, c: Macro_Value) -> string {
	mi := model.index(d.macros[:], c.id)
	if mi < 0 {return "unknown macro"}
	if c.value < 0.0 || c.value > 1.0 {return "macro value must be 0..1"}
	d.macros[mi].value = 0.0 if c.value == 0 else c.value
	return apply_macro_targets(d, d.macros[mi])
}

@(private)
edit_plugin_slot_insert :: proc(d: ^Draft, c: Plugin_Slot_Insert) -> string {
	if !model.valid_id(c.id) {return "invalid plug-in slot ID"}
	if model.index(d.plugin_slots[:], c.id) >= 0 {return "duplicate plug-in slot ID"}
	if c.track != "" && model.index(d.tracks[:], c.track) < 0 {return "unknown track"}
	append(
		&d.plugin_slots,
		model.Plugin_Slot {
			id = c.id,
			track = c.track,
			name = c.name,
			role = c.role,
			format = c.format,
			module_path = c.module_path,
			class_id = c.class_id,
			preset = c.preset,
			multi_out_bus = c.multi_out_bus,
		},
	)
	return ""
}

@(private)
edit_plugin_slot_remove :: proc(d: ^Draft, c: Plugin_Slot_Remove) -> string {
	i := model.index(d.plugin_slots[:], c.id)
	if i < 0 {return "unknown plug-in slot"}
	ordered_remove(&d.plugin_slots, i)
	// Prune macro links referencing the removed slot.
	for &m in d.macros {
		if len(m.targets) == 0 {continue}
		kept := make([dynamic]model.Macro_Target, 0, len(m.targets))
		for tgt in m.targets {
			if tgt.kind == "plugin.param" && tgt.target == c.id {continue}
			append(&kept, tgt)
		}
		m.targets = kept[:] if len(kept) > 0 else nil
	}
	return ""
}

@(private)
edit_plugin_slot_bypass :: proc(d: ^Draft, c: Plugin_Slot_Bypass) -> string {
	i := model.index(d.plugin_slots[:], c.id)
	if i < 0 {return "unknown plug-in slot"}
	d.plugin_slots[i].bypassed = c.value
	return ""
}

@(private)
edit_plugin_slot_param :: proc(d: ^Draft, c: Plugin_Slot_Param) -> string {
	i := model.index(d.plugin_slots[:], c.slot)
	if i < 0 {return "unknown plug-in slot"}
	params := slice.clone_to_dynamic(d.plugin_slots[i].parameters)
	replaced := false
	val := 0.0 if c.value == 0 else c.value
	for &p in params {
		if p.name == c.param {
			p.value = val
			replaced = true
			break
		}
	}
	if !replaced {append(&params, model.Parameter{name = c.param, value = val})}
	d.plugin_slots[i].parameters = params[:]
	return ""
}

@(private)
edit_plugin_slot_preset :: proc(d: ^Draft, c: Plugin_Slot_Preset) -> string {
	i := model.index(d.plugin_slots[:], c.id)
	if i < 0 {return "unknown plug-in slot"}
	if c.preset != "" && model.index(d.plugin_presets[:], c.preset) < 0 {
		return "unknown project preset"
	}
	d.plugin_slots[i].preset = c.preset
	return ""
}

@(private)
edit_track_color :: proc(d: ^Draft, c: Track_Color_Set) -> string {
	if model.index(d.tracks[:], c.id) < 0 {return "unknown track"}
	found := -1
	for existing, i in d.track_colors {
		if existing.track == c.id {found = i; break}
	}
	if c.color == "" {
		if found >= 0 {ordered_remove(&d.track_colors, found)}
		return ""
	}
	if !model.valid_hex_color(c.color) {return "track color must be #RRGGBB hex"}
	entry := model.Track_Color {
		track = c.id,
		color = c.color,
	}
	if found >= 0 {d.track_colors[found] = entry} else {append(&d.track_colors, entry)}
	return ""
}

@(private)
edit_group_set :: proc(d: ^Draft, c: Group_Set) -> string {
	if !model.valid_id(c.id) {return "invalid track group ID"}
	if !model.valid_name(c.name) {return "invalid track group name"}
	if c.color != "" &&
	   !model.valid_hex_color(c.color) {return "track group color must be #RRGGBB hex"}
	tracks := make([]string, len(c.tracks))
	copy(tracks, c.tracks)
	entry := model.Track_Group {
		id        = c.id,
		name      = c.name,
		color     = c.color,
		collapsed = c.collapsed,
		tracks    = tracks,
	}
	found := -1
	for existing, i in d.track_groups {
		if existing.id == c.id {found = i; break}
	}
	if found >= 0 {d.track_groups[found] = entry} else {append(&d.track_groups, entry)}
	return model.validate_track_groups(d.tracks[:], d.track_groups[:])
}

@(private)
edit_group_remove :: proc(d: ^Draft, c: Group_Remove) -> string {
	found := -1
	for existing, i in d.track_groups {
		if existing.id == c.id {found = i; break}
	}
	if found < 0 {return "unknown track group"}
	ordered_remove(&d.track_groups, found)
	return ""
}

@(private)
edit_group_collapse :: proc(d: ^Draft, c: Group_Collapse) -> string {
	for &existing in d.track_groups {
		if existing.id == c.id {
			existing.collapsed = c.collapsed
			return ""
		}
	}
	return "unknown track group"
}

@(private)
edit_note_detail :: proc(d: ^Draft, c: Note_Detail_Set) -> string {
	l := d.lanes[c.pattern]
	if l == nil {return "unknown pattern"}
	if _, exists := l.by_id[c.id]; !exists {return "unknown note"}
	found := -1
	for existing, i in d.note_details {
		if existing.pattern == c.pattern && existing.note == c.id {found = i; break}
	}
	pan := 0.0 if c.pan == 0 else c.pan
	pitch := 0.0 if c.fine_pitch == 0 else c.fine_pitch
	if pan == 0 && pitch == 0 && !c.slide {
		if found >= 0 {ordered_remove(&d.note_details, found)}
		return ""
	}
	entry := model.Note_Detail {
		pattern    = c.pattern,
		note       = c.id,
		pan        = pan,
		fine_pitch = pitch,
		slide      = c.slide,
	}
	if found >= 0 {d.note_details[found] = entry} else {append(&d.note_details, entry)}
	return ""
}
