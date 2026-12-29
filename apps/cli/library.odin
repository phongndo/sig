package main

import "core:encoding/json"
import "core:fmt"

@(private = "file")
LIBRARY_USAGE :: "use sig library list [--search TEXT] [--offset N] [--limit N] | add FILE [--as REL] | save ID [--as REL] | use REL --id ID"

library_command :: proc(args: []string, options: json.Object, root: string, machine: bool) -> int {
	if len(args) == 0 {return usage(machine, LIBRARY_USAGE)}
	opts := options
	action := args[0]
	if action == "list" {
		if len(args) != 1 {return usage(machine, LIBRARY_USAGE)}
		return execute_options(root, "library_list", opts, machine)
	}
	if len(args) != 2 || args[1] == "" {return usage(machine, LIBRARY_USAGE)}
	if rev, ok := opts["expected-revision"]; ok {
		opts["expected_revision"] = rev
		delete_key(&opts, "expected-revision")
	}
	if name, ok := opts["as"]; ok && (action == "add" || action == "save") {
		key := "destination" if action == "add" else "path"
		opts[key] = name
		delete_key(&opts, "as")
	}
	switch action {
	case "add":
		opts["path"] = args[1]
	case "save":
		if "id" in opts {return usage(machine, "use sig library save ID [--as REL]")}
		opts["id"] = args[1]
	case "use":
		if "id" not_in opts {return usage(machine, "use sig library use REL --id ID")}
		opts["path"] = args[1]
	case:
		return usage(machine, LIBRARY_USAGE)
	}
	return execute_options(root, fmt.aprintf("library_%s", action), opts, machine)
}

show_library :: proc(obj: json.Object) {
	fmt.printf(
		"Sample library · %v/%v (offset %v)\n",
		obj["returned"],
		obj["total"],
		obj["offset"],
	)
	for item in obj["items"].(json.Array) {
		entry := item.(json.Object)
		fmt.printf("  %9d bytes  %q\n", entry["bytes"].(i64), entry["path"].(string))
	}
	if obj["truncated"].(bool) {fmt.println("  Scan limit reached. Results are incomplete.")}
	if obj["has_more"].(bool) {
		fmt.printf(
			"  More results with --offset %d\n",
			obj["offset"].(i64) + obj["returned"].(i64),
		)
	}
}
