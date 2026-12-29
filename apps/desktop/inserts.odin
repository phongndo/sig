package main

import "../../src/audio"
import "../../src/model"
import pref "../../src/preferences"
import "core:fmt"
import "core:math"
import s "vendor:sdl3"

// Never retain a borrowed string from a snapshot after an edit.
@(private)
Mixer_Id :: struct {
	data: [64]byte,
	n:    int,
}

@(private)
mix_id :: proc(id: string) -> Mixer_Id {
	key: Mixer_Id
	key.n = copy(key.data[:], id)
	return key
}

@(private)
Mixer_Page :: enum {
	Channel,
	Loudness,
	Source,
	Effect,
	Add,
	Impulse,
	Output,
	Send,
	Macros,
	Plugins,
}

IR_Wave_Cache :: struct {
	asset:  Mixer_Id,
	shape:  audio.Convolver_Shape,
	peaks:  [128]f32,
	raw_ms: f64,
	valid:  bool,
}

Mixer_State :: struct {
	choices:                        Route_Choices,
	first, visible:                 int,
	selected, open, wide, keyboard: bool,
	list_area:                      Box,
	list_step:                      int,
	list:                           List_Scroll,
	bank_area:                      Box,
	bank:                           Row_Axis,
	horizontal:                     bool,
	track, effect:                  Mixer_Id,
	page:                           Mixer_Page,
	offset, rows, count:            int,
	field:                          int,
	ir_wave:                        IR_Wave_Cache,
	fx_graph_box:                   Box,
	fx_drag_kind:                   FX_Drag_Kind,
	fx_drag_fx:                     int,
	fx_drag_sub:                    int,
	fx_drag_x, fx_drag_y:           f64,
	dyn_hist:                       [96]f32,
	dyn_pos:                        int,
	dyn_last_tick:                  u64,
}

@(private)
Mix_Op :: enum {
	Inspect,
	Measure,
	Source,
	Close,
	Page,
	Bank,
	Pick,
	Insert,
	Open,
	Power,
	Remove,
	Move,
	Set_Asset,
	Set_DSP_Mode,
	Import_IR,
	Density,
	Toggle_Group,
	Set_Track_Color,
	Macro_Value,
	Add_Macro,
	Remove_Macro,
	Save_Rack,
	Load_Rack,
	Slot_Insert,
	Slot_Bypass,
	Slot_Remove,
	Slot_Open_GUI,
	Output_Picker,
	New_Bus,
	Parallel,
	Output_Level,
	Track_Delay,
	Stereo_Width,
	Set_Output,
	Set_Send,
	Remove_Send,
	Parameter,
	Send_Level,
	FX_Graph,
}

@(private)
Mixer_Channel :: struct {
	row:        int, // -1 for master
	id, name:   string,
	stages:     [model.MAX_TRACK_EFFECTS]int,
	count:      int,
	output:     int,
	sends:      [model.MAX_ITEMS]int,
	send_count: int,
}

@(private)
impulse_count :: proc(p: ^model.Project) -> (n: int) {
	for sample in p.samples {if sample.kind == "" {n += 1}}
	return
}

@(private)
mix_channel :: proc(e: ^Editor) -> Mixer_Channel {
	p := e.current.project
	m := &e.mix
	ch := Mixer_Channel {
		row    = -1,
		name   = "Master",
		output = -1,
	}
	if m.selected {
		ch.row = model.index(p.tracks, string(m.track.data[:m.track.n]))
	} else if e.grid.track != nil {
		ch.row = model.index(p.tracks, e.grid.track.id)
	} else if len(p.tracks) > 0 {
		ch.row = 0
	}
	if ch.row >= 0 {
		ch.id = p.tracks[ch.row].id
		ch.name = p.tracks[ch.row].name
		for r, i in p.routes {
			if r.source != ch.id {continue}
			if r.send {
				ch.sends[ch.send_count] = i
				ch.send_count += 1
			} else {
				ch.output = model.index(p.tracks, r.destination)
			}
		}
	}
	for stage, i in p.effects {
		if stage.track == ch.id {
			ch.stages[ch.count] = i
			ch.count += 1
		}
	}
	return ch
}

@(private)
mix_page :: proc(m: ^Mixer_State, page: Mixer_Page) {
	m.page = page
	m.keyboard = false
	m.offset, m.count, m.field = 0, 0, 0
	m.list_area, m.list = {}, {}
	m.open = true
}

@(private)
mix_focus :: proc(e: ^Editor, row: int) {
	p := e.current.project
	m := &e.mix
	if row < -1 || row >= len(p.tracks) {return}
	m.selected = true
	m.track = {}
	if row >= 0 {
		m.track = mix_id(p.tracks[row].id)
		if m.bank.step > 0 {
			mixer_stop(m)
			bind_rows(&m.bank, m.first, len(p.tracks), m.bank.step, m.bank.span)
			reveal_row(&m.bank, row)
			m.first = row_goal(&m.bank)
		} else if row < m.first ||
		   row >= m.first + max(1, m.visible) {m.first = max(0, row - max(1, m.visible) + 1)}
	}
	mix_page(m, .Channel)
}

@(private)
mix_stage :: proc(e: ^Editor, ch: ^Mixer_Channel) -> int {
	key := &e.mix.effect
	for i in ch.stages[:ch.count] {
		if e.current.project.effects[i].id == string(key.data[:key.n]) {return i}
	}
	return -1
}

@(private)
mix_add :: proc(e: ^Editor, ch: ^Mixer_Channel, kind, asset: string) {
	p := e.current.project
	if ch.count >= model.MAX_TRACK_EFFECTS || len(p.effects) >= model.MAX_EFFECTS {return}
	id := fresh_id(p.effects, "fx", e.current.revision)
	cmd := encode(struct {
		op, id, track, kind, asset: string,
	}{"effect.insert", id, ch.id, kind, asset})
	// Insert before a final active limiter in the same atomic transaction.
	for i, j in ch.stages[:ch.count] {
		if fx := p.effects[i]; fx.kind == "limiter" && !fx.bypassed {
			move := encode(struct {
				op, id: string,
				index:  int,
			}{"effect.move", id, j})
			cmd = fmt.tprintf("%s,%s", cmd, move)
			break
		}
	}
	edit_after(e, cmd, mix_id(id), mix_add_done)
}

@(private)
mix_add_done :: proc(e: ^Editor, id: Mixer_Id) {
	mix_page(&e.mix, .Effect)
	e.mix.effect = id
}

@(private)
mix_step :: proc(info: model.Parameter_Info, value: f64) -> f64 {
	switch info.unit {
	case "bool", "Hz":
		return 1
	case "0..1":
		return 0.01
	case "ms":
		if info.name == "attack_ms" && value < 1 {return 0.01}
		if value >= 100 {return 1}
	}
	return 0.1
}

@(private)
mix_normal :: proc(info: model.Parameter_Info, value: f64) -> f64 {
	// Keep two thirds of a routing fader for the top 24 dB. The lower
	// third still reaches the full attenuation range.
	if info.name == "send" || info.name == "output" {
		return 1 + value / 36 if value >= -24 else (value + 120) / 288
	}
	// Convolver Dry/Wet use a real dB fader taper: 0 (-inf dB mute) to 1 (0.0 dB max).
	if info.name == "dry" || info.name == "wet" {
		if value <= 1e-4 {return 0}
		return clamp((20.0 * math.log10(value) + 60.0) / 60.0, 0, 1)
	}
	if info.minimum > 0 && info.maximum / info.minimum > 10 {
		return math.ln(value / info.minimum) / math.ln(info.maximum / info.minimum)
	}
	return (value - info.minimum) / (info.maximum - info.minimum)
}

@(private)
mix_units :: proc(info: model.Parameter_Info, norm: f64) -> f64 {
	if info.name == "dry" || info.name == "wet" {
		if norm <= 0.005 {return 0.0}
		if norm >= 0.995 {return 1.0}
		db := -60.0 + 60.0 * clamp(norm, 0, 1)
		return clamp(math.round(math.pow(10.0, db / 20.0) * 10000.0) / 10000.0, 0.0, 1.0)
	}
	raw := info.minimum + norm * (info.maximum - info.minimum)
	if info.name == "send" || info.name == "output" {
		raw = 36 * (norm - 1) if norm >= 1.0 / 3.0 else 288 * norm - 120
	} else if info.minimum > 0 && info.maximum / info.minimum > 10 {
		raw = info.minimum * math.pow(info.maximum / info.minimum, norm)
	}
	if (info.name == "detector_hp" || info.name == "high_pass_hz") && raw < 20 {return 0}
	step := mix_step(info, raw)
	return clamp(math.round(raw / step) * step, info.minimum, info.maximum)
}

@(private)
SEND_INFO :: model.Parameter_Info{"send", "dB", -120, 0, -12}
@(private)
DELAY_INFO :: model.Parameter_Info {
	"track_delay",
	"ms",
	-model.MAX_TRACK_DELAY_MS,
	model.MAX_TRACK_DELAY_MS,
	0,
}
@(private)
STEREO_INFO :: model.Parameter_Info{"stereo_width", "0..2", 0.0, 2.0, 1.0}

@(private)
track_stereo_stage :: proc(p: ^model.Project, track_id: string) -> int {
	for fx, i in p.effects {
		if fx.track == track_id && fx.kind == "custom_dsp" && fx.asset == ":mid_side" {return i}
	}
	return -1
}

@(private)
track_stereo_width :: proc(p: ^model.Project, track_id: string) -> f64 {
	if i := track_stereo_stage(p, track_id); i >= 0 {
		return model.effect_value(&p.effects[i], "width")
	}
	return 1.0
}

@(private)
mix_field :: proc(e: ^Editor, a: Action) -> (info: model.Parameter_Info, value: f64, ok: bool) {
	p := e.current.project
	if Mix_Op(a.delta) == .Output_Level {
		if a.row < 0 || a.row >= len(p.tracks) {return {}, 0, false}
		return {"output", "dB", -120, 0, 0}, p.tracks[a.row].output_gain_db, true
	}
	if Mix_Op(a.delta) == .Track_Delay {
		if a.row < 0 || a.row >= len(p.tracks) {return {}, 0, false}
		return DELAY_INFO, model.track_delay_ms(p, p.tracks[a.row].id), true
	}
	if Mix_Op(a.delta) == .Stereo_Width {
		if a.row < 0 || a.row >= len(p.tracks) {return {}, 0, false}
		return STEREO_INFO, track_stereo_width(p, p.tracks[a.row].id), true
	}
	if Mix_Op(a.delta) == .Macro_Value {
		if a.row < 0 || a.row >= len(p.macros) {return {}, 0, false}
		return MACRO_INFO, p.macros[a.row].value, true
	}
	if Mix_Op(a.delta) == .Send_Level {
		if a.row < 0 || a.row >= len(p.routes) || !p.routes[a.row].send {return {}, 0, false}
		send := SEND_INFO
		if e.mix.page == .Output {send.initial = 0}
		return send, p.routes[a.row].gain_db, true
	}
	if a.row < 0 || a.row >= len(p.effects) {return {}, 0, false}
	fx := &p.effects[a.row]
	specs := model.effect_parameters(fx.kind)
	if a.col < 0 || a.col >= len(specs) {return {}, 0, false}
	spec := specs[a.col]
	val := model.effect_value(fx, spec.name)
	if fx.kind == "convolver" && spec.name == "dry" && !model.effect_has_param(fx, "dry") {
		val = 1.0 - model.effect_value(fx, "wet")
	}
	return spec, val, true
}

@(private)
mix_write :: proc(e: ^Editor, a: Action, requested: f64) {
	value := requested
	info, current, ok := mix_field(e, a)
	if !ok {return}
	p := e.current.project
	value = clamp(value, info.minimum, info.maximum)
	if (info.name == "detector_hp" || info.name == "high_pass_hz") && value < 20 {
		value = 20 if value > current else 0
	}
	if abs(current - value) < 1e-10 {return}
	if info.name == "output" {
		edit(e, encode(struct {
				op, track: string,
				gain_db:   f64,
			}{"mixer.output_gain", p.tracks[a.row].id, value}))
	} else if info.name == "track_delay" {
		edit(e, encode(struct {
				op, id:   string,
				delay_ms: f64,
			}{"track.delay", p.tracks[a.row].id, value}))
	} else if info.name == "stereo_width" {
		tid := p.tracks[a.row].id
		if idx := track_stereo_stage(p, tid); idx >= 0 {
			edit(e, encode(struct {
					op, effect, name: string,
					value:            f64,
				}{"parameter.set", p.effects[idx].id, "width", value}))
		} else {
			if len(p.effects) >= model.MAX_EFFECTS {return}
			id := fresh_id(p.effects, "stereo", e.current.revision)
			ins := encode(struct {
				op, id, track, kind, asset: string,
			}{"effect.insert", id, tid, "custom_dsp", ":mid_side"})
			set := encode(struct {
				op, effect, name: string,
				value:            f64,
			}{"parameter.set", id, "width", value})
			edit(e, fmt.tprintf("%s,%s", ins, set))
		}
	} else if info.name == "macro" {
		edit(e, encode(struct {
				op, id: string,
				value:  f64,
			}{"macro.value", p.macros[a.row].id, value}))
	} else if info.name == "send" {
		r := p.routes[a.row]
		edit(e, encode(struct {
				op, track, output: string,
				gain_db:           f64,
			}{"mixer.send", r.source, r.destination, value}))
	} else {
		edit(e, encode(struct {
				op, effect, name: string,
				value:            f64,
			}{"parameter.set", p.effects[a.row].id, info.name, value}))
	}
}

MIX_RESOLUTION :: 1000000

mix_begin :: proc(c: ^Canvas, e: ^Editor, d: ^Drag, right: bool) -> bool {
	if Mix_Op(d.action.delta) == .FX_Graph {return fx_graph_begin(c, e, d, right)}
	info, value, ok := mix_field(e, d.action)
	if !ok {return false}
	if Mix_Op(d.action.delta) == .Parameter || e.mix.page == .Output {e.mix.field = d.action.col}
	if right {mix_write(e, d.action, info.initial); return false}
	if info.unit == "bool" {mix_write(e, d.action, 1 - value); return false}
	d.initial = int(math.round(mix_normal(info, value) * MIX_RESOLUTION))
	d.value = d.initial
	return true
}

mix_motion :: proc(c: ^Canvas, e: ^Editor, d: ^Drag) {
	if Mix_Op(d.action.delta) == .FX_Graph {fx_graph_motion(c, e, d); return}
	d.value = clamp(
		d.initial + ((c.mx - d.x) - (c.my - d.y)) * MIX_RESOLUTION / 240,
		0,
		MIX_RESOLUTION,
	)
}

mix_finish :: proc(e: ^Editor, d: Drag, cancel: bool) {
	if Mix_Op(d.action.delta) == .FX_Graph {fx_graph_finish(e, d, cancel); return}
	if cancel || !d.moved || d.initial == d.value {return}
	info, _, ok := mix_field(e, d.action)
	if ok {mix_write(e, d.action, mix_units(info, f64(d.value) / MIX_RESOLUTION))}
}

mix_action :: proc(e: ^Editor, a: Action) {
	m := &e.mix
	p := e.current.project
	ch := mix_channel(e)
	switch Mix_Op(a.delta) {
	case .Inspect:
		mix_focus(e, a.row)
	case .Source:
		if ch.row >= 0 && ch.row == a.col {source_action(e, &ch, Source_Action(a.row))}
	case .Measure:
		measurement_action(e, Measure_Action(a.row))
	case .Close:
		mix_page(m, .Channel)
		m.open = false
	case .Page:
		mix_page(m, Mixer_Page(a.row))
		if m.page == .Output {m.field = ch.output + 1}
	case .Bank:
		m.first = clamp(m.first + a.row, 0, max(0, len(p.tracks) - max(1, m.visible)))
		m.bank = {}
	case .Pick:
		r := mixer_list(m)
		if r.v != nil {
			scroll_direct(r.v, r.v.painted + f64(a.row * r.step), rows_limit(r))
			m.offset = rows_first(r)
		}
	case .Open, .Power, .Remove, .Move:
		if a.row < 0 || a.row >= len(p.effects) {return}
		fx := p.effects[a.row]
		if fx.track != ch.id {return}
		#partial switch Mix_Op(a.delta) {
		case .Open:
			m.effect = mix_id(fx.id)
			mix_page(m, .Effect)
		case .Power:
			edit(e, encode(struct {
					op, id: string,
					value:  bool,
				}{"effect.bypass", fx.id, !fx.bypassed}))
		case .Remove:
			edit(e, encode(struct {
					op, id: string,
				}{"effect.remove", fx.id}))
			mix_page(m, .Channel)
		case .Move:
			edit(e, encode(struct {
					op, id: string,
					index:  int,
				}{"effect.move", fx.id, a.col}))
		}
	case .Insert:
		if m.page == .Impulse {
			if a.row >= 0 && a.row < len(p.samples) && p.samples[a.row].kind == "" {
				stage_idx := mix_stage(e, &ch)
				if stage_idx >= 0 && p.effects[stage_idx].kind == "convolver" {
					edit(e, encode(struct {
							op, id, asset: string,
						}{"effect.asset", p.effects[stage_idx].id, p.samples[a.row].id}))
					mix_page(m, .Effect)
				} else {
					mix_add(e, &ch, "convolver", p.samples[a.row].id)
				}
			}
		} else {
			switch a.row {
			case 0:
				mix_add(e, &ch, "compressor", "")
			case 1:
				mix_add(e, &ch, "convolver", ":studio")
			case 2:
				mix_add(e, &ch, "eq", "")
			case 3:
				mix_add(e, &ch, "limiter", "")
			case 4:
				mix_add(e, &ch, "custom_dsp", ":soft_clip")
			case 5:
				if e.plugin.catalog == nil || len(e.plugin.catalog.catalog.items) == 0 {
					plugin_scan(e)
				}
				mix_page(m, .Plugins)
			}
		}
	case .Set_Asset:
		stage_idx := mix_stage(e, &ch)
		if stage_idx < 0 || p.effects[stage_idx].kind != "convolver" {return}
		rooms := [3]string{":studio", ":plate", ":hall"}
		if a.row >= 0 && a.row < len(rooms) {
			edit(e, encode(struct {
					op, id, asset: string,
				}{"effect.asset", p.effects[stage_idx].id, rooms[a.row]}))
		}
	case .Set_DSP_Mode:
		stage_idx := mix_stage(e, &ch)
		if stage_idx < 0 || p.effects[stage_idx].kind != "custom_dsp" {return}
		modes := [6]string {
			":soft_clip",
			":tape",
			":wavefold",
			":bitcrush",
			":ring_mod",
			":mid_side",
		}
		if a.row >= 0 && a.row < len(modes) {
			edit(e, encode(struct {
					op, id, asset: string,
				}{"effect.asset", p.effects[stage_idx].id, modes[a.row]}))
		}
	case .Import_IR:
		// Open WAV import dialog so user can import an IR sample and pick it directly.
		dispatch(e, {op = .Import})
	case .Density:
		e.settings.current.mixer_density = pref.Mixer_Density(
			(int(e.settings.current.mixer_density) + 1) % len(pref.Mixer_Density),
		)
		m.bank = {}
	case .Toggle_Group:
		if a.row >= 0 && a.row < len(p.track_groups) {
			g := p.track_groups[a.row]
			edit(e, encode(struct {
					op, id:    string,
					collapsed: bool,
				}{"group.collapse", g.id, !g.collapsed}))
			m.bank = {}
		}
	case .Set_Track_Color:
		tracks_palette := e.settings.theme.tracks
		if a.row >= 0 && a.row < len(p.tracks) && a.col >= 0 && a.col < len(tracks_palette) {
			rgb := tracks_palette[a.col]
			if rgb == 0 {rgb = pref.theme_default().tracks[a.col]}
			hex := format_hex_rgb(rgb)
			edit(e, encode(struct {
					op, id, color: string,
				}{"track.color", p.tracks[a.row].id, hex}))
		}
	case .Add_Macro:
		mix_add_default_macro(e, &ch)
	case .Remove_Macro:
		if a.row >= 0 && a.row < len(p.macros) {
			edit(e, encode(struct {
					op, id: string,
				}{"macro.remove", p.macros[a.row].id}))
		}
	case .Save_Rack:
		mix_rack_save_action(e, &ch)
	case .Load_Rack:
		mix_rack_load_action(e, &ch)
	case .Slot_Insert:
		mix_slot_insert_from_catalog(e, &ch, a.row)
	case .Slot_Bypass:
		if a.row >= 0 && a.row < len(p.plugin_slots) {
			sl := p.plugin_slots[a.row]
			edit(e, encode(struct {
					op, id: string,
					value:  bool,
				}{"plugin_slot.bypass", sl.id, !sl.bypassed}))
		}
	case .Slot_Remove:
		if a.row >= 0 && a.row < len(p.plugin_slots) {
			edit(e, encode(struct {
					op, id: string,
				}{"plugin_slot.remove", p.plugin_slots[a.row].id}))
		}
	case .Slot_Open_GUI:
		if a.row >= 0 && a.row < len(p.plugin_slots) {
			sl := p.plugin_slots[a.row]
			plugin_open_for_slot(e, sl.module_path, sl.class_id)
		} else {
			dispatch(e, {op = .Plugin})
		}
	case .Output_Picker:
		if a.row < 0 || a.row >= len(p.tracks) {return}
		mix_focus(e, a.row)
		mix_page(m, .Output)
		m.field = mix_channel(e).output + 1
	case .New_Bus:
		mix_new_bus(e, &ch)
	case .Set_Output, .Set_Send, .Parallel:
		mix_route(e, &ch, a.row, Mix_Op(a.delta))
	case .Remove_Send:
		if a.row < 0 || a.row >= len(p.routes) {return}
		r := p.routes[a.row]
		if r.send && r.source == ch.id {edit(e, encode(struct {
					op, track, output: string,
				}{"mixer.remove_send", r.source, r.destination}))}
	case .Parameter,
	     .Send_Level,
	     .Output_Level,
	     .Track_Delay,
	     .Stereo_Width,
	     .Macro_Value,
	     .FX_Graph:
	}
}

mixer_help :: proc(a: Action) -> string {
	#partial switch Mix_Op(a.delta) {
	case .Stereo_Width:
		return(
			"Stereo separation (−100% Mono · 0% Original · +100% Wide)   ·   Drag to adjust   ·   Right click to reset" \
		)
	case .Track_Delay:
		return(
			"Track latency / delay (−500..+500 ms with auto PDC)   ·   Drag to adjust   ·   Right click to reset" \
		)
	case .Parameter, .Send_Level, .Output_Level, .Macro_Value, .FX_Graph:
		return(
			"Drag up or right to increase    ·    Release to apply    ·    Right click to reset" \
		)
	case .Set_Asset:
		return "Switch convolver impulse response preset in place"
	case .Set_DSP_Mode:
		return(
			"Switch Custom DSP sandbox mode (Soft Clip / Tape / Wavefold / Bitcrush / Ring / M-S)" \
		)
	case .Toggle_Group:
		return "Collapse or expand this orchestral folder group in the mixer"
	case .Set_Track_Color:
		return "Set track color for visual section grouping"
	case .Save_Rack:
		return(
			"Save this channel's full rack (delay, articulations, FX, slots, macros) as .sigrack" \
		)
	case .Load_Rack:
		return "Recall this channel's saved .sigrack preset atomically"
	case .Slot_Insert:
		return "Insert persistent live VST3/CLAP plug-in slot on this channel"
	case .Slot_Bypass:
		return "Toggle live VST3/CLAP plug-in slot bypass"
	case .Slot_Remove:
		return "Remove live VST3/CLAP plug-in slot"
	case .Slot_Open_GUI:
		return "Open plug-in controls and native GUI window"
	case .Import_IR:
		return "Import a WAV impulse response into this project"
	case .Density:
		return "Cycle mixer strip density (Compact / Normal / Wide)"
	case .Source:
		return source_help(Source_Action(a.row))
	case .Measure:
		return measurement_help(Measure_Action(a.row))
	case .Inspect:
		return "Inspect channel    ·    I  Insert    ·    O  Output    ·    D  Send"
	case .Power:
		return "Toggle processor bypass"
	case .Move:
		return "Move this insert in the processing chain"
	case .New_Bus:
		return "Insert an empty bus before the current output   ·   Keep all parallel feeds"
	case .Output_Picker:
		return "Choose main and parallel outputs   ·   O  Outputs   ·   N  New bus"
	case .Parallel:
		return(
			"Add a feed at 0 dB   ·   Click an active Feed again to remove it   ·   Shift Enter" \
		)
	case .Set_Output:
		return "Choose the main output   ·   Existing parallel feeds stay connected"
	case .Set_Send:
		return "Send this channel after the fader at −12 dB"
	case .Remove_Send:
		return "Remove this send"
	case .Remove:
		return "Remove this processor"
	}
	return "Channel inserts and routing"
}

// Keep musical typing and global commands available while editing inserts.
mixer_key :: proc(e: ^Editor, event: s.KeyboardEvent) -> bool {
	if e.space.focus != .Mixer ||
	   e.typing ||
	   e.menu ||
	   e.drag.action.op != .None ||
	   event.mod & (s.KMOD_CTRL | s.KMOD_ALT | s.KMOD_GUI) != {} {return false}
	m := &e.mix
	p := e.current.project
	ch := mix_channel(e)
	k := event.key
	direction := 1 if k == s.K_RIGHT || k == s.K_DOWN else -1
	vertical := k == s.K_UP || k == s.K_DOWN
	horizontal := k == s.K_LEFT || k == s.K_RIGHT
	confirm := k == s.K_RETURN || k == s.K_KP_ENTER
	if vertical || horizontal || confirm || k == s.K_ESCAPE {mixer_stop(m)}
	if k == s.K_ESCAPE {
		if m.page == .Loudness && measuring(e) {
			measurement_invalidate(e)
			return true
		}
		if m.page != .Channel {
			mix_page(m, .Add if m.page == .Impulse else .Channel)
		} else if m.open {
			m.open, m.keyboard = false, false
		} else {return false}
		return true
	}
	switch m.page {
	case .Source:
		command: Source_Action
		switch k {
		case s.K_B:
			command = .Bypass
		case s.K_DELETE, s.K_BACKSPACE:
			command = .Remove
		case s.K_RETURN, s.K_KP_ENTER:
			command = .Plugins
		case:
			return false
		}
		if !event.repeat && ch.row >= 0 {source_action(e, &ch, command)}
		return true
	case .Loudness:
		if confirm {
			if !event.repeat && can_measure(e) {
				job := e.measurement
				loop := job != nil && job.cut.last > 0 && selection(&e.rt).last > 0
				measurement_action(e, .Loop if loop else .Mix)
			}
			return true
		}
	case .Effect:
		index := mix_stage(e, &ch)
		if index < 0 {mix_page(m, .Channel); return false}
		n := len(model.effect_parameters(p.effects[index].kind))
		if vertical {m.field = (m.field + n + direction) % n; return true}
		if k == s.K_B {
			if !event.repeat {mix_action(e, mix_button(.Power, index))}
			return true
		}
		if horizontal || k == s.K_BACKSPACE || confirm {
			a := mix_button(.Parameter, index, m.field)
			info, current, ok := mix_field(e, a)
			if !ok {return false}
			if horizontal {
				factor := 10 if event.mod & s.KMOD_SHIFT != {} else 1
				step := mix_step(info, current)
				if info.name == "attack_ms" && current == 1 && direction < 0 {step = 0.01}
				mix_write(e, a, current + f64(direction * factor) * step)
			} else if k == s.K_BACKSPACE {
				mix_write(e, a, info.initial)
			} else if info.unit == "bool" {mix_write(e, a, 1 - current)}
			return true
		}
	case .Channel:
		if k == s.K_P && ch.row >= 0 {if !event.repeat {mix_page(m, .Source)}; return true}
		if horizontal {
			row := ch.row if ch.row >= 0 else len(p.tracks)
			if ch.row >= 0 && m.bank.step > 0 {
				// Transpose the same clipped-row rule used by the pickers.
				r := List_Rows {
					view = {h = m.bank.span},
					step = m.bank.step,
					v = &m.bank.motion,
				}
				row = rows_key_target(r, row, direction)
			} else {row += direction}
			row = clamp(row, 0, len(p.tracks))
			mix_focus(e, row if row < len(p.tracks) else -1)
			return true
		}
		if k == s.K_I || k == s.K_O || k == s.K_D {
			if k == s.K_I {
				if ch.count < model.MAX_TRACK_EFFECTS &&
				   len(p.effects) < model.MAX_EFFECTS {mix_page(m, .Add)}
			} else if ch.row >= 0 {
				mix_page(m, .Output if k == s.K_O else .Send)
				if m.page == .Output {m.field = ch.output + 1; m.keyboard = true}
			}
			return true
		}
		if vertical && ch.count > 0 {
			m.field = (m.field + ch.count + direction) % ch.count
			m.keyboard, m.open = true, true
			return true
		}
		if ch.count > 0 && (confirm || k == s.K_B) {
			i := ch.stages[clamp(m.field, 0, ch.count - 1)]
			if !event.repeat {mix_action(e, mix_button(.Open if confirm else .Power, i))}
			return true
		}
		if confirm && ch.count == 0 {mix_page(m, .Add); return true}
	case .Macros, .Plugins:
		return false
	case .Output, .Send, .Impulse, .Add:
		if m.page == .Output && k == s.K_N {
			if !event.repeat {mix_new_bus(e, &ch)}
			return true
		}
		if m.count <= 0 {return false}
		if vertical {
			m.keyboard = true
			r := mixer_list(m)
			m.field = (rows_key_target(r, m.field, direction) + m.count) % m.count
			rows_reveal(r, m.field)
			return true
		}
		if confirm || m.page == .Output && (horizontal || k == s.K_BACKSPACE) {
			rows_reveal(mixer_list(m), m.field)
		}
		if m.page == .Output {
			dst := m.field - 1
			if confirm && event.mod & s.KMOD_SHIFT != {} {
				if !event.repeat {mix_route(e, &ch, dst, .Parallel)}
				return true
			}
			if horizontal || k == s.K_BACKSPACE {
				m.keyboard = true
				action := mix_button(.Output_Level, ch.row)
				if dst != ch.output {action = mix_button(.Send_Level, mix_send_index(p, &ch, dst))}
				info, current, ok := mix_field(e, action)
				if ok {
					step := 1.0 if event.mod & s.KMOD_SHIFT != {} else 0.1
					mix_write(
						e,
						action,
						info.initial if k == s.K_BACKSPACE else current + step * f64(direction),
					)
				}
				return true
			}
		}
		if confirm && !event.repeat {
			choice, _, enabled, _ := mix_choice(e, &ch, clamp(m.field, 0, m.count - 1))
			if enabled {mix_action(e, choice)}
			return true
		}
	}
	return false
}
