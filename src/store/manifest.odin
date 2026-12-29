package store

import "../model"
import "../session"
import "../wire"
import "core:encoding/json"
import "core:reflect"

// Odin's general JSON decoder also accepts quoted numbers, integral floats
// for integers and null for scalars. Check required fields, unique keys and
// exact types for each schema. Walk the bounded token stream before
// allocating arrays. Intersect the versions allowed by each object so
// schema may appear anywhere and a mixed head/history cannot pass.
manifest :: proc(data: []byte) -> bool {
	#assert(session.SCHEMA == 19)
	if !wire.safe(data) {return false}
	t := json.make_tokenizer(string(data), .JSON, true)
	ms := Manifest_State {
		oldest = 1,
		newest = session.SCHEMA,
	}
	if !matches(&t, next(&t), Disk_State, &ms) || next(&t).kind != .EOF {return false}
	return ms.schema >= ms.oldest && ms.schema <= ms.newest
}

@(private)
Manifest_State :: struct {
	schema, oldest, newest:               int,
	automation_points, expression_events: int,
}

@(private)
next :: proc(t: ^json.Tokenizer) -> json.Token {
	token, err := json.get_token(t)
	if err != nil && err != .EOF {return {}}
	return token
}

@(private)
matches :: proc(t: ^json.Tokenizer, v: json.Token, id: typeid, ms: ^Manifest_State) -> bool {
	switch id {
	case int:
		return v.kind == .Integer
	case f64:
		return v.kind == .Integer || v.kind == .Float
	case bool:
		return v.kind == .True || v.kind == .False
	case string:
		return v.kind == .String && len(v.text) <= 2 + 6 * 128
	}
	if elem := reflect.typeid_elem(id); elem != id {
		if v.kind != .Open_Bracket {return false}
		item := next(t)
		if item.kind == .Close_Bracket {return true}
		// Reject oversized envelopes before the general decoder allocates
		// point arrays. A project owns its own budget, including in history.
		for count := 1;; count += 1 {
			if elem == model.Meter_Point && count > model.MAX_METER_POINTS {return false}
			if elem == model.Tempo_Point && count > model.MAX_TEMPO_POINTS {return false}
			if elem == model.Channel_Print && count > model.MAX_PRINTS {return false}
			if elem == model.Blend && count > model.MAX_BLENDS {return false}
			if elem == model.Frozen_Lane && count > model.MAX_FREEZES {return false}
			if elem == model.Plugin_Preset && count > model.MAX_PLUGIN_PRESETS {return false}
			if elem == model.Macro && count > model.MAX_MACROS {return false}
			if elem == model.Macro_Target && count > model.MAX_MACRO_TARGETS {return false}
			if elem == model.Plugin_Slot && count > model.MAX_PLUGIN_SLOTS {return false}
			if elem == model.Track_Delay && count > model.MAX_ITEMS {return false}
			if elem == model.Articulation && count > model.MAX_ARTICULATIONS {return false}
			if elem == model.CC_Fanout && count > model.MAX_CC_FANOUT {return false}
			if elem == model.Track_Color && count > model.MAX_ITEMS {return false}
			if elem == model.Track_Group && count > model.MAX_TRACK_GROUPS {return false}
			if elem == model.Note_Detail && count > model.MAX_NOTE_DETAILS {return false}
			if elem == model.Automation_Lane && count > model.MAX_AUTOMATION_LANES {return false}
			if elem == model.Expression_Event {
				ms.expression_events += 1
				if ms.expression_events > model.MAX_EXPRESSION_EVENTS {return false}
			}
			if elem == model.Automation_Point {
				ms.automation_points += 1
				if count > model.MAX_LANE_POINTS ||
				   ms.automation_points > model.MAX_AUTOMATION_POINTS {return false}
			}
			if !matches(t, item, elem, ms) {return false}
			sep := next(t)
			if sep.kind == .Close_Bracket {return true}
			if sep.kind != .Comma {return false}
			item = next(t)
		}
	}
	if v.kind != .Open_Brace {return false}
	if id == model.Project {ms.automation_points, ms.expression_events = 0, 0}
	names := reflect.struct_field_names(id)
	types := reflect.struct_field_types(id)
	count := len(names)
	if count == 0 || count > 64 {return false}
	seen: u64
	tok := next(t)
	if tok.kind != .Close_Brace {
		for {
			if tok.kind != .String || len(tok.text) < 2 || next(t).kind != .Colon {return false}
			name := tok.text[1:len(tok.text) - 1]
			idx := -1
			for candidate, i in names {
				if candidate == name {idx = i; break}
			}
			if idx < 0 || id == model.Tempo_Point && name == "elapsed" {return false}
			bit := u64(1) << uint(idx)
			if seen & bit != 0 {return false}
			seen |= bit
			val := next(t)
			if id == Disk_State && name == "schema" {
				if val.kind != .Integer {return false}
				switch val.text {
				case "1":
					ms.schema = 1
				case "2":
					ms.schema = 2
				case "3":
					ms.schema = 3
				case "4":
					ms.schema = 4
				case "5":
					ms.schema = 5
				case "6":
					ms.schema = 6
				case "7":
					ms.schema = 7
				case "8":
					ms.schema = 8
				case "9":
					ms.schema = 9
				case "10":
					ms.schema = 10
				case "11":
					ms.schema = 11
				case "12":
					ms.schema = 12
				case "13":
					ms.schema = 13
				case "14":
					ms.schema = 14
				case "15":
					ms.schema = 15
				case "16":
					ms.schema = 16
				case "17":
					ms.schema = 17
				case "18":
					ms.schema = 18
				case "19":
					ms.schema = 19
				case:
					return false
				}
			} else if id == model.Audio_Clip && name == "origin_frame" {
				// Before v15 all anchors had to fall inside the recording.
				// Apply the constraint to every snapshot, in any key order.
				if val.kind != .Integer {return false}
				if val.text[0] == '-' && val.text != "-0" {ms.oldest = max(ms.oldest, 15)}
			} else if (id == model.Plugin_Preset || id == model.Plugin_Slot) &&
			   name == "class_id" {
				// CLAP IDs can exceed normal name limits. Allow JSON escapes
				// here and check the decoded UTF-8 byte length in the model.
				if val.kind != .String || len(val.text) > 2 + 6 * model.MAX_PLUGIN_CLASS_BYTES {
					return false
				}
			} else if id == model.Plugin_Slot && name == "module_path" {
				if val.kind != .String || len(val.text) > 2 + 6 * 4096 {
					return false
				}
			} else if !matches(t, val, types[idx].id, ms) {
				return false
			}
			sep := next(t)
			if sep.kind == .Close_Brace {break}
			if sep.kind != .Comma {return false}
			tok = next(t)
		}
	}
	all := (u64(1) << uint(count)) - 1
	if id == model.Tempo_Point || id == model.Meter_Point {
		// Never accept a derived seek index from a file.
		for name, i in names {
			if name == "elapsed" || name == "bar" {all &~= u64(1) << uint(i)}
		}
		return seen == all
	}
	if id == model.Project {
		// A declared optional array, even empty, needs its feature version.
		for name, i in names {
			if name != "prints" &&
			   name != "tempo_points" &&
			   name != "meter_points" &&
			   name != "track_delays" &&
			   name != "articulations" &&
			   name != "cc_fanout" &&
			   name != "macros" &&
			   name != "plugin_slots" &&
			   name != "track_colors" &&
			   name != "track_groups" &&
			   name != "note_details" {continue}
			bit := u64(1) << uint(i)
			since :=
				19 if (name == "track_delays" || name == "articulations" || name == "cc_fanout" || name == "macros" || name == "plugin_slots" || name == "track_colors" || name == "track_groups" || name == "note_details") else 18 if name == "meter_points" else 17 if name == "tempo_points" else 16
			if seen & bit != 0 {ms.oldest = max(ms.oldest, since)}
			seen &~= bit
			all &~= bit
		}
		if seen == all {
			ms.oldest = max(ms.oldest, 16)
			return true
		}
		for name, i in names {
			if name == "blends" {all &~= u64(1) << uint(i)}
		}
		ms.newest = min(ms.newest, 15)
		if seen == all {
			ms.oldest = max(ms.oldest, 15)
			return true
		}
		for name, i in names {
			if name == "freezes" {all &~= u64(1) << uint(i)}
		}
		ms.newest = min(ms.newest, 14)
		if seen == all {
			ms.oldest = max(ms.oldest, 12)
			return true
		}
		for name, i in names {
			if name == "plugin_presets" {all &~= u64(1) << uint(i)}
		}
		ms.newest = min(ms.newest, 11)
		if seen == all {
			ms.oldest = max(ms.oldest, 11)
			return true
		}
		for name, i in names {
			if name == "automation" {all &~= u64(1) << uint(i)}
		}
		ms.newest = min(ms.newest, 10)
		if seen == all {
			ms.oldest = max(ms.oldest, 10)
			return true
		}
		for name, i in names {
			if name == "meter" {all &~= u64(1) << uint(i)}
		}
		ms.newest = min(ms.newest, 9)
		if seen == all {
			ms.oldest = max(ms.oldest, 9)
			return true
		}
		for name, i in names {
			if name == "audio_clips" {all &~= u64(1) << uint(i)}
		}
		ms.newest = min(ms.newest, 8)
		if seen == all {
			ms.oldest = max(ms.oldest, 7)
			return true
		}
		v6, legacy := all, all
		for name, i in names {
			bit := u64(1) << uint(i)
			if name == "effects" {
				v6 &~= bit
				legacy &~= bit
			} else if name == "routes" {
				legacy &~= bit
			}
		}
		if seen == v6 {
			ms.oldest = max(ms.oldest, 6)
			ms.newest = min(ms.newest, 6)
			return true
		}
		if seen == legacy {
			ms.newest = min(ms.newest, 5)
			return true
		}
		return false
	}
	since: int
	switch id {
	case model.Pattern:
		if seen == all {
			ms.oldest = max(ms.oldest, 14)
			return true
		}
		for name, i in names {
			if name == "expression" {all &~= u64(1) << uint(i)}
		}
		return seen == all
	case model.Track:
		// Assignments are optional only from v14 onward. If present, the
		// rest of the track must have the full shape, including in history.
		for name, i in names {
			if name != "midi_channel" {continue}
			bit := u64(1) << uint(i)
			if seen & bit != 0 {
				ms.oldest = max(ms.oldest, 14)
				return seen == all
			}
			all &~= bit
		}
		// v8 added a primary output attenuator. Earlier tracks default
		// to unity. Intersect every track including those in undo/redo.
		if seen == all {
			ms.oldest = max(ms.oldest, 8)
			return true
		}
		for name, i in names {
			if name == "output_gain_db" {all &~= u64(1) << uint(i)}
		}
		ms.newest = min(ms.newest, 7)
		since = 2
	case model.Sample:
		// An assigned preset requires a complete virtual sound in v14.
		// Check first so field order cannot hide a v14 row in older history.
		for name, i in names {
			if name != "preset" {continue}
			bit := u64(1) << uint(i)
			if seen & bit != 0 {
				ms.oldest = max(ms.oldest, 14)
				return seen == all
			}
			all &~= bit
		}
		// From v13, a sample can name a virtual sound. WAV rows still have the
		// same shape as v3, even alongside virtual sounds in history.
		for name, i in names {
			if name == "kind" {
				bit := u64(1) << uint(i)
				if seen & bit != 0 {
					ms.oldest = max(ms.oldest, 13)
					return seen == all
				}
				all &~= bit
			}
		}
		since = 3
	case model.Note:
		for name, i in names {
			if name != "articulation" {continue}
			bit := u64(1) << uint(i)
			if seen & bit != 0 {
				ms.oldest = max(ms.oldest, 19)
				return seen == all
			}
			all &~= bit
		}
		since = 3
	case Disk_Snapshot:
		since = 4
	case model.Clip:
		since = 5
	case:
		return seen == all
	}
	if seen == all {
		ms.oldest = max(ms.oldest, since)
		return true
	}
	legacy := all
	for name, i in names {
		if (id == model.Track && (name == "muted" || name == "solo")) ||
		   (id == model.Note && name == "duration") ||
		   (id == Disk_Snapshot && name == "reuse") ||
		   (id == model.Clip && name == "muted") ||
		   (id == model.Sample && (name == "loop_start" || name == "loop_end")) {
			legacy &~= u64(1) << uint(i)
		}
	}
	ms.newest = min(ms.newest, since - 1)
	return seen == legacy
}
