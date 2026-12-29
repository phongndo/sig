// CLI front-end for portable .sigrack presets, articulation maps, macro
// control surfaces, persistent live plug-in slots, and multi-plugin graph renders.
#+feature dynamic-literals
package main

import "../../src/api"
import host "../../src/pluginhost"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

@(private = "file")
opt_f64 :: proc(opts: ^json.Object, key: string, fallback: f64) -> (f64, bool) {
	v, ok := opts^[key]
	if !ok {return fallback, true}
	delete_key(opts, key)
	#partial switch n in v {
	case f64:
		if math.is_nan(n) || math.is_inf(n, 0) {return 0, false}
		return n, true
	case i64:
		return f64(n), true
	case string:
		parsed, pok := strconv.parse_f64(n)
		if !pok || math.is_nan(parsed) || math.is_inf(parsed, 0) {return 0, false}
		return parsed, true
	}
	return 0, false
}

@(private = "file")
opt_int :: proc(opts: ^json.Object, key: string, fallback: int) -> (int, bool) {
	v, ok := opts^[key]
	if !ok {return fallback, true}
	delete_key(opts, key)
	#partial switch n in v {
	case i64:
		return int(n), true
	case string:
		parsed, pok := strconv.parse_int(n, 10)
		return parsed, pok
	}
	return 0, false
}

@(private = "file")
opt_str :: proc(opts: ^json.Object, key: string, fallback := "") -> string {
	v, ok := opts^[key]
	if !ok {return fallback}
	delete_key(opts, key)
	s, _ := v.(string)
	return s
}

@(private = "file")
opt_bool :: proc(opts: ^json.Object, key: string, fallback := false) -> bool {
	v, ok := opts^[key]
	if !ok {return fallback}
	delete_key(opts, key)
	b, _ := v.(bool)
	return b
}

rack_command :: proc(args: []string, options: json.Object, root: string, machine: bool) -> int {
	if len(args) < 2 {
		return usage(
			machine,
			"use sig rack save TRACK --output FILE.sigrack [--name NAME] | load TRACK FILE.sigrack",
		)
	}
	opts := options
	switch args[0] {
	case "save":
		if len(args) != 2 || "output" not_in opts {
			return usage(machine, "use sig rack save TRACK --output FILE.sigrack [--name NAME]")
		}
		opts["track"] = args[1]
		return execute_options(root, "rack_save", opts, machine)
	case "load":
		if len(args) != 3 {
			return usage(machine, "use sig rack load TRACK FILE.sigrack")
		}
		opts["track"] = args[1]
		opts["path"] = args[2]
		return execute_options(root, "rack_load", opts, machine)
	}
	return usage(machine, "use sig rack save|load ...")
}

articulation_command :: proc(
	args: []string,
	options: json.Object,
	root: string,
	machine: bool,
) -> int {
	if len(args) < 3 {
		return usage(
			machine,
			"use sig articulation set TRACK ID --name NAME [--channel N] [--keyswitch N] [--delay MS] | remove TRACK ID",
		)
	}
	opts := options
	batch := edit_batch(&opts)
	cmds := make(json.Array)
	switch args[0] {
	case "set":
		if len(args) != 3 {return usage(machine, "use sig articulation set TRACK ID ...")}
		name := opt_str(&opts, "name", args[2])
		ch, ok1 := opt_int(&opts, "channel", 0)
		ks, ok2 := opt_int(&opts, "keyswitch", -1)
		delay, ok3 := opt_f64(&opts, "delay", 0.0)
		if !ok1 || !ok2 || !ok3 || len(opts) != 0 {
			return usage(machine, "invalid articulation options")
		}
		append(
			&cmds,
			json.Object {
				"op" = "articulation.set",
				"track" = args[1],
				"id" = args[2],
				"name" = name,
				"midi_channel" = i64(ch),
				"keyswitch" = i64(ks),
				"delay_ms" = delay,
			},
		)
	case "remove":
		if len(args) != 3 || len(opts) != 0 {
			return usage(machine, "use sig articulation remove TRACK ID")
		}
		append(&cmds, json.Object{"op" = "articulation.remove", "track" = args[1], "id" = args[2]})
	case:
		return usage(machine, "use sig articulation set|remove ...")
	}
	batch["commands"] = cmds
	return execute_options(root, "apply", batch, machine)
}

macro_command :: proc(args: []string, options: json.Object, root: string, machine: bool) -> int {
	if len(args) < 2 {
		return usage(
			machine,
			"use sig macro set ID --name NAME [--track ID] [--value V] [--bipolar] | link MACRO --kind K ... | unlink MACRO --kind K ... | value ID V | remove ID",
		)
	}
	opts := options
	batch := edit_batch(&opts)
	cmds := make(json.Array)
	switch args[0] {
	case "set":
		if len(args) != 2 {return usage(machine, "use sig macro set ID ...")}
		name := opt_str(&opts, "name", args[1])
		track := opt_str(&opts, "track", "")
		val, ok := opt_f64(&opts, "value", 0.0)
		bipolar := opt_bool(&opts, "bipolar", false)
		if !ok || len(opts) != 0 {return usage(machine, "invalid macro set options")}
		append(
			&cmds,
			json.Object {
				"op" = "macro.set",
				"id" = args[1],
				"name" = name,
				"track" = track,
				"value" = val,
				"bipolar" = bipolar,
			},
		)
	case "value":
		if len(args) != 3 || len(opts) != 0 {return usage(machine, "use sig macro value ID 0..1")}
		val, ok := strconv.parse_f64(args[2])
		if !ok {return usage(machine, "expected numeric macro value 0..1")}
		append(&cmds, json.Object{"op" = "macro.value", "id" = args[1], "value" = val})
	case "link":
		if len(args) != 2 {return usage(machine, "use sig macro link MACRO --kind K ...")}
		kind := opt_str(&opts, "kind", "")
		track := opt_str(&opts, "track", "")
		target := opt_str(&opts, "target", "")
		param := opt_str(&opts, "param", "")
		curve := opt_str(&opts, "curve", "linear")
		min_v, ok1 := opt_f64(&opts, "min", 0.0)
		max_v, ok2 := opt_f64(&opts, "max", 1.0)
		if kind == "" || !ok1 || !ok2 || len(opts) != 0 {
			return usage(machine, "invalid macro link options")
		}
		append(
			&cmds,
			json.Object {
				"op" = "macro.link",
				"macro" = args[1],
				"kind" = kind,
				"track" = track,
				"target" = target,
				"param" = param,
				"min" = min_v,
				"max" = max_v,
				"curve" = curve,
			},
		)
	case "unlink":
		if len(args) != 2 {return usage(machine, "use sig macro unlink MACRO --kind K ...")}
		kind := opt_str(&opts, "kind", "")
		track := opt_str(&opts, "track", "")
		target := opt_str(&opts, "target", "")
		param := opt_str(&opts, "param", "")
		if kind == "" || len(opts) != 0 {return usage(machine, "invalid macro unlink options")}
		append(
			&cmds,
			json.Object {
				"op" = "macro.unlink",
				"macro" = args[1],
				"kind" = kind,
				"track" = track,
				"target" = target,
				"param" = param,
			},
		)
	case "remove":
		if len(args) != 2 || len(opts) != 0 {return usage(machine, "use sig macro remove ID")}
		append(&cmds, json.Object{"op" = "macro.remove", "id" = args[1]})
	case:
		return usage(machine, "use sig macro set|value|link|unlink|remove ...")
	}
	batch["commands"] = cmds
	return execute_options(root, "apply", batch, machine)
}

slot_command :: proc(args: []string, options: json.Object, root: string, machine: bool) -> int {
	if len(args) < 2 {
		return usage(
			machine,
			"use sig slot insert ID --role instrument|effect --format vst3|clap --class ID [--track ID] [--name NAME] [--module PATH] [--preset ID] [--bus N] | param ID PARAM VAL | bypass ID on|off | remove ID",
		)
	}
	opts := options
	batch := edit_batch(&opts)
	cmds := make(json.Array)
	switch args[0] {
	case "insert":
		if len(args) != 2 {return usage(machine, "use sig slot insert ID ...")}
		role := opt_str(&opts, "role", "")
		format := opt_str(&opts, "format", "")
		class_id := opt_str(&opts, "class", "")
		track := opt_str(&opts, "track", "")
		name := opt_str(&opts, "name", args[1])
		module_path := opt_str(&opts, "module", "")
		preset := opt_str(&opts, "preset", "")
		bus, ok := opt_int(&opts, "bus", 0)
		if role == "" || format == "" || class_id == "" || !ok || len(opts) != 0 {
			return usage(machine, "invalid slot insert options")
		}
		append(
			&cmds,
			json.Object {
				"op" = "plugin_slot.insert",
				"id" = args[1],
				"track" = track,
				"name" = name,
				"role" = role,
				"format" = format,
				"module_path" = module_path,
				"class_id" = class_id,
				"preset" = preset,
				"multi_out_bus" = i64(bus),
			},
		)
	case "param":
		if len(args) != 4 ||
		   len(opts) != 0 {return usage(machine, "use sig slot param ID PARAM VALUE")}
		val, ok := strconv.parse_f64(args[3])
		if !ok {return usage(machine, "expected numeric parameter value")}
		append(
			&cmds,
			json.Object {
				"op" = "plugin_slot.param",
				"slot" = args[1],
				"param" = args[2],
				"value" = val,
			},
		)
	case "bypass":
		if len(args) != 3 || (args[2] != "on" && args[2] != "off") || len(opts) != 0 {
			return usage(machine, "use sig slot bypass ID on|off")
		}
		append(
			&cmds,
			json.Object{"op" = "plugin_slot.bypass", "id" = args[1], "value" = args[2] == "on"},
		)
	case "remove":
		if len(args) != 2 || len(opts) != 0 {return usage(machine, "use sig slot remove ID")}
		append(&cmds, json.Object{"op" = "plugin_slot.remove", "id" = args[1]})
	case:
		return usage(machine, "use sig slot insert|param|bypass|remove ...")
	}
	batch["commands"] = cmds
	return execute_options(root, "apply", batch, machine)
}

plugin_render_graph :: proc(options: json.Object, root: string, machine: bool) -> int {
	opts := options
	output := opt_str(&opts, "output", "")
	rate, ok := opt_int(&opts, "rate", 48000)
	if !ok || output == "" || len(opts) != 0 {
		return usage(machine, "use sig plugin render-graph --output OUT.wav [--rate HZ]")
	}
	head, err := api.head(root)
	if err != "" {
		if machine {
			data, _ := api.failure("project", err)
			fmt.println(string(data))
		} else {
			fmt.eprintf("sig: %s\n", err)
		}
		return 1
	}
	pcm, report, rerr := host.render_graph(head.project, root, rate, output)
	if rerr != "" {
		if machine {
			data, _ := api.failure("audio", rerr, head.revision)
			fmt.println(string(data))
		} else {
			fmt.eprintf("sig: %s\n", rerr)
		}
		return 1
	}
	delete(pcm)
	if machine {
		data, _ := json.marshal(report, {sort_maps_by_key = true})
		fmt.println(string(data))
		return 0
	}
	fmt.printf(
		"Rendered live plug-in graph to %s (%d frames @ %d Hz, %d active / %d bypassed / %d missing, %d GUI handles, peak %.4f)\n",
		output,
		report.rendered_frames,
		report.sample_rate,
		report.active_slots,
		report.bypassed_slots,
		report.missing_slots,
		report.gui_handles,
		report.peak,
	)
	return 0
}

group_command :: proc(args: []string, options: json.Object, root: string, machine: bool) -> int {
	if len(args) < 2 {
		return usage(
			machine,
			"use sig group set ID --name NAME [--color '#RRGGBB'] [--tracks T1,T2] [--collapsed] | collapse ID on|off | remove ID",
		)
	}
	opts := options
	batch := edit_batch(&opts)
	cmds := make(json.Array)
	switch args[0] {
	case "set":
		if len(args) != 2 {return usage(machine, "use sig group set ID --name NAME ...")}
		name := opt_str(&opts, "name", args[1])
		color := opt_str(&opts, "color", "")
		collapsed := opt_bool(&opts, "collapsed", false)
		tracks_raw := opt_str(&opts, "tracks", "")
		if len(opts) != 0 {return usage(machine, "invalid group set options")}
		tracks := make(json.Array)
		if tracks_raw != "" && tracks_raw != "none" && tracks_raw != "-" {
			for part in strings.split(tracks_raw, ",") {append(&tracks, part)}
		}
		append(
			&cmds,
			json.Object {
				"op" = "group.set",
				"id" = args[1],
				"name" = name,
				"color" = color,
				"collapsed" = collapsed,
				"tracks" = tracks,
			},
		)
	case "collapse":
		if len(args) != 3 || (args[2] != "on" && args[2] != "off") || len(opts) != 0 {
			return usage(machine, "use sig group collapse ID on|off")
		}
		append(
			&cmds,
			json.Object{"op" = "group.collapse", "id" = args[1], "collapsed" = args[2] == "on"},
		)
	case "remove":
		if len(args) != 2 || len(opts) != 0 {return usage(machine, "use sig group remove ID")}
		append(&cmds, json.Object{"op" = "group.remove", "id" = args[1]})
	case:
		return usage(machine, "use sig group set|collapse|remove ...")
	}
	batch["commands"] = cmds
	return execute_options(root, "apply", batch, machine)
}
