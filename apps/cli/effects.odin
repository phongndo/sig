#+feature dynamic-literals
package main

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

@(private = "file")
EFFECT_USAGE :: "use sig effect list [TRACK|@master] | insert OWNER KIND --id ID | asset ID ASSET | set ID --set KEY=VALUE,... | bypass ID on|off | move ID INDEX | remove ID"

// Every change, including all overrides on insert, is one ordinary apply batch.
effect_command :: proc(args: []string, options: json.Object, root: string, machine: bool) -> int {
	if len(args) == 0 {return usage(machine, EFFECT_USAGE)}
	opts := options
	if args[0] == "list" {
		if len(args) > 2 ||
		   len(opts) > 0 {return usage(machine, "use sig effect list [TRACK|@master]")}
		query := json.Object {
			"kind" = "effects",
		}
		if len(args) == 2 {query["track"] = args[1]}
		return execute_options(root, "query", query, machine)
	}

	batch := edit_batch(&opts)
	if len(args) < 2 {return usage(machine, EFFECT_USAGE)}
	commands := make(json.Array)
	id := args[1]
	switch args[0] {
	case "insert":
		if len(args) != 3 || args[1] == "" || "id" not_in opts {
			return usage(
				machine,
				"use sig effect insert TRACK|@master KIND --id ID [--asset IR] [--set KEY=VALUE,...]",
			)
		}
		id = opts["id"].(string)
		delete_key(&opts, "id")
		asset := opts["asset"].(string) or_else ""
		delete_key(&opts, "asset")
		if args[2] == "convolver" && asset == "" {asset = ":studio"}
		if args[2] == "custom_dsp" && asset == "" {asset = ":soft_clip"}
		append(
			&commands,
			json.Object {
				"op" = "effect.insert",
				"id" = id,
				"track" = "" if args[1] == "@master" else args[1],
				"kind" = args[2],
				"asset" = asset,
			},
		)
	case "asset":
		if len(args) != 3 || args[2] == "" {
			return usage(machine, "use sig effect asset ID ASSET")
		}
		append(&commands, json.Object{"op" = "effect.asset", "id" = id, "asset" = args[2]})
	case "set":
		if len(args) != 2 ||
		   "set" not_in opts {return usage(machine, "use sig effect set ID --set KEY=VALUE,...")}
	case "bypass":
		if len(args) != 3 || (args[2] != "on" && args[2] != "off") {
			return usage(machine, "use sig effect bypass ID on|off")
		}
		append(
			&commands,
			json.Object{"op" = "effect.bypass", "id" = id, "value" = args[2] == "on"},
		)
	case "move", "reorder":
		if len(args) != 3 {return usage(machine, "use sig effect move ID INDEX")}
		index, ok := strconv.parse_int(args[2], 10)
		if !ok ||
		   index < 0 ||
		   len(args[2]) > 16 {return usage(machine, "expected a zero-based index")}
		append(&commands, json.Object{"op" = "effect.move", "id" = id, "index" = i64(index)})
	case "remove":
		if len(args) != 2 {return usage(machine, "use sig effect remove ID")}
		append(&commands, json.Object{"op" = "effect.remove", "id" = id})
	case:
		return usage(machine, EFFECT_USAGE)
	}

	if raw, ok := opts["set"].(string); ok && (args[0] == "insert" || args[0] == "set") {
		delete_key(&opts, "set")
		seen := make(map[string]bool)
		for pair in strings.split(raw, ",") {
			eq := strings.index_byte(pair, '=')
			if eq <= 0 ||
			   eq == len(pair) - 1 {return usage(machine, "expected --set KEY=VALUE,...")}
			name, number := pair[:eq], pair[eq + 1:]
			if name in seen {return usage(machine, fmt.aprintf("duplicate parameter %q", name))}
			seen[name] = true
			value, valid := strconv.parse_f64(number)
			if !valid || len(number) > 32 || math.is_nan(value) || math.is_inf(value, 0) {
				return usage(machine, fmt.aprintf("expected a finite value for %q", name))
			}
			append(
				&commands,
				json.Object{"op" = "parameter.set", "effect" = id, "name" = name, "value" = value},
			)
		}
	}
	if len(opts) != 0 {return usage(machine, "unexpected option for effect")}
	batch["commands"] = commands
	return execute_options(root, "apply", batch, machine)
}
