package api

import "../model"
import "../session"
import "core:encoding/json"
import "core:fmt"
import "core:reflect"
import "core:slice"

// The same closed registration list drives discovery and decoding. No JSON
// tags or transport names enter session.Command. Asset attachment stays local.
Registration :: struct {
	op:       string,
	template: session.Command,
}
registry :: proc() -> []Registration {
	return slice.clone(
		[]Registration {
			{"track.create", session.Track_Create{}},
			{"track.rename", session.Track_Rename{}},
			{"track.midi_channel", session.Track_MIDI_Channel{}},
			{"track.delay", session.Track_Delay{}},
			{"track.color", session.Track_Color_Set{}},
			{"track.cc_fanout", session.Track_CC_Fanout{}},
			{"track.remove", session.Track_Remove{}},
			{"group.set", session.Group_Set{}},
			{"group.remove", session.Group_Remove{}},
			{"group.collapse", session.Group_Collapse{}},
			{"articulation.set", session.Articulation_Set{}},
			{"articulation.remove", session.Articulation_Remove{}},
			{"pattern.create", session.Pattern_Create{}},
			{"pattern.clone", session.Pattern_Clone{}},
			{"pattern.rename", session.Pattern_Rename{}},
			{"pattern.resize", session.Pattern_Resize{}},
			{"pattern.remove", session.Pattern_Remove{}},
			{"expression.insert", session.Expression_Insert{}},
			{"expression.update", session.Expression_Update{}},
			{"expression.remove", session.Expression_Remove{}},
			{"note.insert", session.Note_Insert{}},
			{"note.update", session.Note_Update{}},
			{"note.patch", session.Note_Patch{}},
			{"note.articulation", session.Note_Articulation{}},
			{"note.detail", session.Note_Detail_Set{}},
			{"note.replace_sample", session.Note_Replace_Sample{}},
			{"note.quantize", session.Note_Quantize{}},
			{"note.transform", session.Note_Transform{}},
			{"note.phrase", session.Note_Phrase{}},
			{"note.remove", session.Note_Remove{}},
			{"note.duration", session.Note_Duration{}},
			{"sound.create", session.Sound_Create{}},
			{"sound.preset", session.Sound_Preset{}},
			{"lane.bypass", session.Lane_Bypass{}},
			{"lane.thaw", session.Lane_Thaw{}},
			{"print.bypass", session.Print_Bypass{}},
			{"print.remove", session.Print_Remove{}},
			{"sample.loop", session.Sample_Loop{}},
			{"clip.create", session.Clip_Create{}},
			{"clip.duplicate", session.Clip_Duplicate{}},
			{"clip.resize", session.Clip_Resize{}},
			{"clip.comp", session.Clip_Comp{}},
			{"clip.split", session.Clip_Split{}},
			{"clip.trim", session.Clip_Trim{}},
			{"clip.align", session.Clip_Align{}},
			{"clip.fade", session.Clip_Fade{}},
			{"clip.insert", session.Clip_Insert{}},
			{"clip.assign", session.Clip_Assign{}},
			{"clip.mute", session.Clip_Mute{}},
			{"clip.move", session.Clip_Move{}},
			{"clip.retrack", session.Clip_Retrack{}},
			{"clip.remove", session.Clip_Remove{}},
			{"arrangement.repeat", session.Arrangement_Repeat{}},
			{"project.tempo", session.Tempo{}},
			{"tempo.set", session.Tempo_Set{}},
			{"tempo.remove", session.Tempo_Remove{}},
			{"project.meter", session.Meter{}},
			{"meter.set", session.Meter_Set{}},
			{"meter.remove", session.Meter_Remove{}},
			{"mixer.set", session.Mixer_Set{}},
			{"mixer.mute", session.Mixer_Mute{}},
			{"mixer.solo", session.Mixer_Solo{}},
			{"mixer.route", session.Mixer_Route{}},
			{"mixer.output_gain", session.Mixer_Output_Gain{}},
			{"mixer.send", session.Mixer_Send{}},
			{"mixer.remove_send", session.Mixer_Remove_Send{}},
			{"automation.set", session.Automation_Set{}},
			{"automation.splice", session.Automation_Splice{}},
			{"automation.remove", session.Automation_Remove{}},
			{"automation.bypass", session.Automation_Bypass{}},
			{"preset.assign", session.Preset_Assign{}},
			{"preset.rename", session.Preset_Rename{}},
			{"preset.remove", session.Preset_Remove{}},
			{"effect.insert", session.Effect_Insert{}},
			{"effect.remove", session.Effect_Remove{}},
			{"effect.bypass", session.Effect_Bypass{}},
			{"effect.move", session.Effect_Move{}},
			{"effect.asset", session.Effect_Asset{}},
			{"parameter.set", session.Parameter_Set{}},
			{"macro.set", session.Macro_Set{}},
			{"macro.remove", session.Macro_Remove{}},
			{"macro.link", session.Macro_Link{}},
			{"macro.unlink", session.Macro_Unlink{}},
			{"macro.value", session.Macro_Value{}},
			{"plugin_slot.insert", session.Plugin_Slot_Insert{}},
			{"plugin_slot.remove", session.Plugin_Slot_Remove{}},
			{"plugin_slot.bypass", session.Plugin_Slot_Bypass{}},
			{"plugin_slot.param", session.Plugin_Slot_Param{}},
			{"plugin_slot.preset", session.Plugin_Slot_Preset{}},
		},
	)
}

Transform_Schema :: struct {
	modes:                        []session.Transform_Mode,
	max_notes, max_scanned_notes: int,
	selection, legato:            string,
}

@(private)
transform_schema :: proc() -> Transform_Schema {
	return {
		session.transform_modes(),
		session.MAX_TRANSFORM_IDS,
		session.MAX_NOTE_SCANS,
		"Use note.transform for unique IDs or note.phrase for onsets in [start_tick,end_tick) inside one pattern. Supply at least one target. Other chord tones stay untouched. Optional sample ID and inclusive key (0..127) and velocity (1..127) filters match query notes. The batch scan budget counts every pattern row for each phrase, or each explicit ID.",
		"Only selected onsets end preceding notes. The final chord ends at end_tick, defaulting to pattern length for explicit IDs. Only legato accepts end_tick with explicit IDs.",
	}
}

Schemas :: map[string]map[string]string
schemas :: proc() -> Schemas {
	out := make(Schemas)
	for r in registry() {
		fields := make(map[string]string)
		for f in reflect.struct_fields_zipped(reflect.union_variant_typeid(r.template)) {
			switch f.type.id {
			case string:
				fields[f.name] = "string"
			case []model.Automation_Point:
				fields[f.name] = "automation_point[]"
			case []string:
				fields[f.name] = "string[]"
			case []int:
				fields[f.name] = "integer[]"
			case Maybe(string):
				fields[f.name] = "string?"
			case Maybe(int):
				fields[f.name] = "integer?"
			case Maybe(bool):
				fields[f.name] = "boolean?"
			case int:
				fields[f.name] = "integer"
			case f64:
				fields[f.name] = "number"
			case bool:
				fields[f.name] = "boolean"
			case:
				panic("unsupported command field")
			}
		}
		out[r.op] = fields
	}
	return out
}

decode :: proc(obj: json.Object, entries: []Registration) -> (session.Command, string) {
	op, _ := obj["op"].(string)
	for item in entries {
		if op != item.op {continue}
		cmd := item.template
		dst := reflect.get_union_variant(any{&cmd, typeid_of(session.Command)})
		fields := reflect.struct_fields_zipped(dst.id)
		expected := 1
		for field in fields {
			if (field.type.id == Maybe(int) ||
				   field.type.id == Maybe(bool) ||
				   field.type.id == Maybe(string)) &&
			   !(field.name in obj) {continue}
			expected += 1
			target := reflect.struct_field_value(dst, field)
			value := obj[field.name]
			valid: bool
			switch target.id {
			case string:
				(^string)(target.data)^, valid = value.(string)
			case []model.Automation_Point:
				points, why := decode_points(op, value)
				if why != "" {return nil, why}
				(^[]model.Automation_Point)(target.data)^ = points
				valid = true
			case []string:
				arr, ok := value.(json.Array)
				if ok && len(arr) >= 1 && len(arr) <= session.MAX_TRANSFORM_IDS {
					out := make([]string, len(arr))
					valid = true
					for item, idx in arr {
						s, is_str := item.(string)
						if !is_str || s == "" {
							valid = false
							break
						}
						out[idx] = s
					}
					if valid {
						(^[]string)(target.data)^ = out
					} else {
						delete(out)
					}
				}
			case []int:
				arr, ok := value.(json.Array)
				if ok && len(arr) <= model.MAX_CC_FANOUT {
					out := make([]int, len(arr))
					valid = true
					for item, idx in arr {
						n, is_int := item.(i64)
						if !is_int {
							valid = false
							break
						}
						out[idx] = int(n)
					}
					if valid {
						(^[]int)(target.data)^ = out
					} else {
						delete(out)
					}
				}
			case Maybe(string):
				v, ok := value.(string)
				(^Maybe(string))(target.data)^, valid = v, ok
			case Maybe(int):
				v, ok := value.(i64)
				(^Maybe(int))(target.data)^, valid = int(v), ok
			case Maybe(bool):
				v, ok := value.(bool)
				(^Maybe(bool))(target.data)^, valid = v, ok
			case int:
				v, ok := value.(i64)
				(^int)(target.data)^, valid = int(v), ok
			case f64:
				if v, ok := value.(i64); ok {
					(^f64)(target.data)^, valid = f64(v), true
				} else {
					(^f64)(target.data)^, valid = value.(f64)
				}
			case bool:
				(^bool)(target.data)^, valid = value.(bool)
			}
			if !valid {return nil, fmt.aprintf("%s: missing or invalid %s", op, field.name)}
		}
		if len(obj) !=
		   expected {return nil, fmt.aprintf("%s: unexpected fields, see sig schema", op)}
		return cmd, ""
	}
	return nil, "unknown operation, see sig schema"
}

batch :: proc(obj: json.Object, origin: string, force_dry: bool) -> (session.Batch, string) {
	version, _ := obj["version"].(i64)
	if version != 1 {return {}, "expected command version 1"}
	values, _ := obj["commands"].(json.Array)
	if len(values) < 1 ||
	   len(values) > session.MAX_COMMANDS {return {}, "expected 1..4096 commands"}
	b := session.Batch {
		commands = make([]session.Command, len(values)),
		origin   = origin,
	}
	b.request_id, _ = obj["request_id"].(string)
	dry, _ := obj["dry_run"].(bool)
	b.dry_run = force_dry || dry
	entries := registry()
	submitted := 0
	for value, i in values {
		o, _ := value.(json.Object)
		if op, _ := o["op"].(string); op == "automation.set" || op == "automation.splice" {
			points, _ := o["points"].(json.Array)
			submitted += len(points)
			if submitted > session.MAX_AUTOMATION_BATCH_POINTS {
				return {}, fmt.aprintf("commands[%d]: at most %d automation points per transaction", i, session.MAX_AUTOMATION_BATCH_POINTS)
			}
		}
		cmd, err := decode(o, entries)
		if err != "" {return {}, fmt.aprintf("commands[%d]: %s", i, err)}
		b.commands[i] = cmd
	}
	return b, ""
}

// Parse a decimal tempo exactly in the project's thousandths of a BPM.
parse_tempo_milli :: proc(s: string) -> int {
	if len(s) < 1 || len(s) > 7 {return 0}
	whole, fraction, scale := 0, 0, 0
	for c, i in s {
		if c == '.' && scale == 0 && i > 0 && i + 1 < len(s) {
			scale = 1000
			continue
		}
		if c < '0' || c > '9' {return 0}
		digit := int(c - '0')
		if scale == 0 {
			whole = whole * 10 + digit
		} else {
			scale /= 10
			if scale == 0 {return 0}
			fraction += digit * scale
		}
	}
	return whole * 1000 + fraction
}
