#+feature dynamic-literals
package config

import "../blocks"
import "../luavm"
import pref "../preferences"
import ws "../workspace"
import "core:encoding/json"
import "core:strings"
import "core:time"

// Build the catalog from the same native IDs and bounds used by the
// compiler. It is available even if the installed script is malformed.
schema :: proc() -> json.Object {
	actions := make(json.Array, 0, len(pref.Key_Command))
	for cmd in pref.Key_Command {
		info := pref.key_info(cmd)
		label: pref.Key_Label
		append(
			&actions,
			json.Object {
				"id" = info.id,
				"title" = info.title,
				"group" = info.group,
				"default" = strings.clone(pref.key_text(info.default, &label, true)),
				"fixed" = pref.key_fixed(cmd),
			},
		)
	}
	panels := make(json.Array, 0, ws.BUILTIN_COUNT)
	for i in 0 ..< ws.BUILTIN_COUNT {append(&panels, ws.panel_name(ws.Panel(i)))}
	layouts := make(json.Array, 0, len(ws.Preset))
	for id in ws.Preset {append(&layouts, ws.preset_name(id))}
	colors := make(json.Array, 0, pref.SCALAR_COLORS + 2)
	for i in 0 ..< pref.SCALAR_COLORS {append(&colors, pref.color_name(i))}
	append(&colors, "tracks", "samples")
	bases := make(json.Array, 0, pref.THEME_COUNT)
	for i in 0 ..< pref.THEME_COUNT {append(&bases, strings.to_lower(pref.theme_name(i)))}
	readouts := make(json.Array, 0, len(blocks.Source))
	for source, id in blocks.SOURCE_NAMES {if id != .Master {append(&readouts, source)}}
	ui := json.Array{"panel"}
	for name in blocks.KIND_NAMES {append(&ui, name)}
	tones := make(json.Array, 0, len(blocks.Tone))
	for name in blocks.TONE_NAMES {append(&tones, name)}
	fields := make(json.Array, 0, len(FIELDS))
	for field in FIELDS {append(&fields, field)}
	settings := new(pref.Settings); settings^ = pref.settings_default()
	defaults_map := pref.settings_object(settings)
	delete_key(&defaults_map, "version")
	return json.Object {
		"ok" = true,
		"version" = i64(VERSION),
		"fields" = fields,
		"helpers" = json.Object {
			"sig" = json.Array{"config", "version"},
			"sig.ui" = ui,
			"sig.layout" = json.Array{"tabs", "horizontal", "vertical"},
		},
		"sources" = json.Object {
			"readout" = readouts,
			"meter" = json.Array{"master", "track"},
			"control" = json.Array{"tempo", "track.gain", "track.pan"},
		},
		"panels" = panels,
		"workspaces" = layouts,
		"actions" = actions,
		"shortcuts" = json.Object {
			"clear" = "",
			"modifiers" = json.Array{"Mod", "Shift", "Alt"},
			"examples" = json.Array{"Mod+Shift+Y", "F6"},
			"rule" = "Mod plus letter or digit, or F2 through F12. Fixed and reserved chords are protected.",
		},
		"settings" = defaults_map,
		"constraints" = json.Object {
			"buffer_frames" = json.Array{i64(64), i64(128), i64(256), i64(512), i64(1024)},
			"recording_count_in_bars" = json.Array{i64(0), i64(1), i64(2)},
			"recording_offset_frames" = json.Array {
				i64(-pref.MAX_RECORDING_OFFSET),
				i64(pref.MAX_RECORDING_OFFSET),
			},
			"preview_gain_db" = json.Array{i64(-60), i64(0)},
			"new_velocity" = json.Array{i64(1), i64(127)},
			"on_launch" = json.Array{"resume", "sketchpad", "example"},
			"clip_snap" = json.Array{"bar", "beat", "step", "off"},
			"wheel_glide" = json.Array{"normal", "short", "off"},
			"mixer_density" = json.Array{"normal", "compact", "wide"},
			"guide_mode" = json.Array{"off", "pattern", "arrangement"},
			"scale_mode" = json.Array {
				"none",
				"major",
				"minor",
				"dorian",
				"phrygian",
				"lydian",
				"mixolydian",
				"pentatonic",
				"blues",
				"harmonic_minor",
			},
			"scale_root" = json.Array{i64(0), i64(11)},
			"sample_library" = "absolute directory or empty",
			"plugin_folder" = "absolute directory or empty",
			"audio_output" = "device name or empty",
			"midi_input" = "device name or empty",
			"identifier" = "lowercase letters, digits, underscores and hyphens. Start with a letter or digit. Avoid reserved names.",
			"split_ratio" = json.Array {
				f64(ws.MIN_RATIO) / ws.RATIO_SCALE,
				f64(ws.MAX_RATIO) / ws.RATIO_SCALE,
			},
			"weight" = json.Array{i64(1), i64(12)},
			"padding" = json.Array{i64(0), i64(32)},
			"gap" = json.Array{i64(0), i64(24)},
			"height" = json.Array{i64(16), i64(128)},
			"space_divider_height" = json.Array{i64(1), i64(128)},
			"tone" = tones,
		},
		"theme" = json.Object {
			"bases" = bases,
			"fields" = colors,
			"color" = "#RRGGBB",
			"palette_length" = i64(8),
		},
		"limits" = json.Object {
			"source_bytes" = i64(MAX_BYTES),
			"memory_bytes" = i64(luavm.MAX_LIVE_BYTES),
			"instructions" = i64(luavm.MAX_INSTRUCTIONS),
			"time_ms" = i64(luavm.MAX_TIME / time.Millisecond),
			"custom_panels" = i64(ws.CUSTOM_COUNT),
			"custom_workspaces" = i64(MAX_LAYOUTS),
			"identifier_bytes" = i64(pref.MAX_SLUG),
			"blocks_per_panel" = i64(blocks.MAX_NODES),
			"block_depth" = i64(blocks.MAX_DEPTH),
			"text_bytes" = i64(blocks.MAX_TEXT),
		},
	}
}
