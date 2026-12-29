// Portable reusable Rack Preset (.sigrack) save and load.
// Bundles a track's MIDI channel, negative/positive delay, CC fan-out,
// articulation map, native FX chain (EQ/Convolver/Compressor/Limiter),
// persistent live plug-in slots, and macro control surface into one portable
// JSON preset that can be recalled into any project in one undoable edit.
package api

import "../files"
import "../model"
import "../session"
import "../wire"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

MAX_RACK_PRESET_BYTES :: 1 << 20

// Export a track's complete signal/event/macro rack to a portable .sigrack file.
rack_save :: proc(p: ^model.Project, track_id, output, name: string) -> string {
	if p == nil {return "missing project"}
	ti := model.index(p.tracks, track_id)
	if ti < 0 {return "unknown track"}
	if output == "" {return "missing output path"}
	if os.exists(output) {return "destination already exists"}

	t := p.tracks[ti]
	ccs: [dynamic]int
	for cf in p.cc_fanout {
		if cf.track == track_id {append(&ccs, cf.cc)}
	}
	arts: [dynamic]model.Articulation
	for art in p.articulations {
		if art.track == track_id {
			copy_art := art
			copy_art.track = ""
			append(&arts, copy_art)
		}
	}
	effects: [dynamic]model.Effect
	for fx in p.effects {
		if fx.track == track_id {
			copy_fx := fx
			copy_fx.track = ""
			append(&effects, copy_fx)
		}
	}
	slots: [dynamic]model.Plugin_Slot
	for sl in p.plugin_slots {
		if sl.track == track_id {
			copy_sl := sl
			copy_sl.track = ""
			append(&slots, copy_sl)
		}
	}
	macros: [dynamic]model.Macro
	for m in p.macros {
		if m.track == track_id {
			copy_m := m
			copy_m.track = ""
			tgts := make([]model.Macro_Target, len(m.targets))
			for tgt, i in m.targets {
				tgts[i] = tgt
				if tgts[i].track == track_id {tgts[i].track = ""}
			}
			copy_m.targets = tgts
			append(&macros, copy_m)
		}
	}
	preset := model.Rack_Preset {
		version       = 1,
		name          = name if name != "" else t.name,
		midi_channel  = t.midi_channel,
		delay_ms      = model.track_delay_ms(p, track_id),
		cc_fanout     = ccs[:],
		articulations = arts[:],
		effects       = effects[:],
		plugin_slots  = slots[:],
		macros        = macros[:],
	}
	data, merr := json.marshal(preset, {pretty = true})
	if merr != nil {return "cannot encode rack preset"}
	return files.publish(output, data, false)
}

// Decode a .sigrack file and generate an atomic command batch targeting track_id.
rack_load_commands :: proc(
	p: ^model.Project,
	track_id, input_path: string,
) -> (
	[]session.Command,
	string,
) {
	if p == nil {return nil, "missing project"}
	if model.index(p.tracks, track_id) < 0 {return nil, "unknown track"}
	data, err := files.read(input_path, MAX_RACK_PRESET_BYTES)
	if err != "" {return nil, err}
	if !wire.safe(data) {return nil, "malformed rack preset"}
	preset: model.Rack_Preset
	if json.unmarshal(
		   data,
		   &preset,
		   .JSON,
		   flags = {.Disallow_Unknown_Fields, .Disallow_Integer_Wrap},
	   ) !=
	   nil {
		return nil, "invalid rack preset JSON"
	}
	if preset.version != 1 {return nil, "unsupported rack preset version"}

	cmds: [dynamic]session.Command
	if preset.midi_channel != 0 {
		append(&cmds, session.Track_MIDI_Channel{id = track_id, channel = preset.midi_channel})
	}
	if preset.delay_ms != 0 {
		append(&cmds, session.Track_Delay{id = track_id, delay_ms = preset.delay_ms})
	}
	if len(preset.cc_fanout) > 0 {
		append(&cmds, session.Track_CC_Fanout{id = track_id, ccs = preset.cc_fanout})
	}
	for art in preset.articulations {
		append(
			&cmds,
			session.Articulation_Set {
				track = track_id,
				id = art.id,
				name = art.name,
				midi_channel = art.midi_channel,
				keyswitch = art.keyswitch,
				delay_ms = art.delay_ms,
			},
		)
	}
	// Remap effect & plug-in slot IDs if they collide with existing project IDs.
	fx_map := make(map[string]string)
	for fx in preset.effects {
		new_id := fx.id
		if model.index(p.effects, new_id) >= 0 {
			for n in 1 ..= 999 {
				cand := fmt.aprintf("%s_%d", fx.id, n)
				if model.index(p.effects, cand) < 0 && !(cand in fx_map) {
					new_id = cand
					break
				}
			}
		}
		fx_map[fx.id] = new_id
		asset := fx.asset
		if fx.kind == "convolver" &&
		   !strings.has_prefix(asset, ":") &&
		   model.index(p.samples, asset) < 0 {
			// Fall back cleanly to built-in :hall if an external WAV IR isn't in the target project.
			asset = ":hall"
		}
		append(
			&cmds,
			session.Effect_Insert{id = new_id, track = track_id, kind = fx.kind, asset = asset},
		)
		if fx.bypassed {
			append(&cmds, session.Effect_Bypass{id = new_id, value = true})
		}
		for param in fx.parameters {
			append(
				&cmds,
				session.Parameter_Set{effect = new_id, name = param.name, value = param.value},
			)
		}
	}
	slot_map := make(map[string]string)
	for sl in preset.plugin_slots {
		new_id := sl.id
		if model.index(p.plugin_slots, new_id) >= 0 {
			for n in 1 ..= 999 {
				cand := fmt.aprintf("%s_%d", sl.id, n)
				if model.index(p.plugin_slots, cand) < 0 && !(cand in slot_map) {
					new_id = cand
					break
				}
			}
		}
		slot_map[sl.id] = new_id
		linked_preset :=
			sl.preset if (sl.preset != "" && model.index(p.plugin_presets, sl.preset) >= 0) else ""
		append(
			&cmds,
			session.Plugin_Slot_Insert {
				id = new_id,
				track = track_id,
				name = sl.name,
				role = sl.role,
				format = sl.format,
				module_path = sl.module_path,
				class_id = sl.class_id,
				preset = linked_preset,
				multi_out_bus = sl.multi_out_bus,
			},
		)
		if sl.bypassed {
			append(&cmds, session.Plugin_Slot_Bypass{id = new_id, value = true})
		}
		for param in sl.parameters {
			append(
				&cmds,
				session.Plugin_Slot_Param{slot = new_id, param = param.name, value = param.value},
			)
		}
	}
	for m in preset.macros {
		new_id := m.id
		if model.index(p.macros, new_id) >= 0 {
			for n in 1 ..= 999 {
				cand := fmt.aprintf("%s_%d", m.id, n)
				if model.index(p.macros, cand) < 0 {new_id = cand; break}
			}
		}
		append(
			&cmds,
			session.Macro_Set {
				id = new_id,
				name = m.name,
				track = track_id,
				value = m.value,
				bipolar = m.bipolar,
			},
		)
		for tgt in m.targets {
			mapped_track := track_id if tgt.track == "" else tgt.track
			mapped_target := tgt.target
			if tgt.kind == "effect.param" {
				if remapped, ok := fx_map[tgt.target]; ok {mapped_target = remapped}
			} else if tgt.kind == "plugin.param" {
				if remapped, ok := slot_map[tgt.target]; ok {mapped_target = remapped}
			}
			append(
				&cmds,
				session.Macro_Link {
					macro = new_id,
					kind = tgt.kind,
					track = mapped_track,
					target = mapped_target,
					param = tgt.param,
					min = tgt.min,
					max = tgt.max,
					curve = tgt.curve,
				},
			)
		}
	}
	if len(cmds) == 0 {return nil, "rack preset contains no settings"}
	return cmds[:], ""
}
