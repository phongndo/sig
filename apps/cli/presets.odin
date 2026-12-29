#+feature dynamic-literals
package main

import "core:encoding/json"

@(private = "file")
PRESET_USAGE :: "use sig preset import FILE --id ID | export ID --output FILE | list | rename ID NAME | assign ID TRACK | detach ID | remove ID"

preset_command :: proc(args: []string, settings: json.Object, root: string, machine: bool) -> int {
	if len(args) == 0 {return usage(machine, PRESET_USAGE)}
	options := settings
	op := args[0]
	switch op {
	case "import", "export", "list":
		if revision, ok := options["expected-revision"]; ok {
			options["expected_revision"] = revision
			delete_key(&options, "expected-revision")
		}
		if op == "list" {
			if len(args) != 1 || "kind" in options {return usage(machine, PRESET_USAGE)}
			options["kind"] = "presets"
			return execute_options(root, "query", options, machine)
		}
		if len(args) != 2 {return usage(machine, PRESET_USAGE)}
		if op == "import" {
			if "id" not_in options {return usage(machine, "preset import requires --id ID")}
			options["path"] = args[1]
			return execute_options(root, "preset_import", options, machine)
		}
		if "id" in options || "output" not_in options {return usage(machine, PRESET_USAGE)}
		options["id"] = args[1]
		return execute_options(root, "preset_export", options, machine)
	case "rename", "assign", "detach", "remove":
		pair := op == "rename" || op == "assign"
		if len(args) != 2 + int(pair) {return usage(machine, PRESET_USAGE)}
		batch := edit_batch(&options)
		if len(options) != 0 {return usage(machine, "unexpected option for preset edit")}
		cmd := json.Object {
			"id" = args[1],
		}
		if op == "rename" {
			cmd["op"], cmd["name"] = "preset.rename", args[2]
		} else if op == "remove" {
			cmd["op"] = "preset.remove"
		} else {
			cmd["op"] = "preset.assign"
			cmd["track"] = args[2] if op == "assign" else ""
		}
		batch["commands"] = json.Array{cmd}
		return execute_options(root, "apply", batch, machine)
	}
	return usage(machine, PRESET_USAGE)
}
