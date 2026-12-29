package main

import "../../src/api"
import "../../src/plugins"
import "core:encoding/json"
import "core:fmt"
import "core:unicode/utf8"

@(private = "file")
Plugin_Item :: struct {
	format:    string,
	kind:      string,
	name:      string,
	basename:  string,
	extension: string,
	path:      string,
	root:      string,
}

@(private = "file")
Plugin_Diag :: struct {
	kind:    string,
	path:    string,
	message: string,
}

@(private = "file")
Plugin_Reply :: struct {
	ok:               bool,
	count:            int,
	diagnostic_count: int,
	scanned:          int,
	truncated:        bool,
	roots:            []string,
	plugins:          []Plugin_Item,
	diagnostics:      []Plugin_Diag,
}

// Descriptor-only plugin discovery CLI handler for `sig plugin list [DIRECTORY]`.
// Expects args == pos[1:] (e.g. ["list"] or ["list", "DIRECTORY"]).
plugin_list :: proc(args: []string, machine: bool) -> int {
	if len(args) < 1 || len(args) > 2 || args[0] != "list" {
		return usage(machine, "use sig plugin list [DIRECTORY]")
	}
	explicit_dir := ""
	if len(args) == 2 {
		explicit_dir = args[1]
		if explicit_dir == "" {
			return usage(machine, "use sig plugin list [DIRECTORY]")
		}
	}

	cat: plugins.Catalog
	root_paths: []string
	if explicit_dir != "" {
		cat = plugins.scan_directory(explicit_dir)
		root_paths = make([]string, 1)
		root_paths[0] = explicit_dir
	} else {
		roots, why := plugins.user_roots()
		if why != "" {return preference_error(machine, why)}
		cat = plugins.scan(roots)
		root_paths = make([]string, len(roots))
		for r, i in roots {
			root_paths[i] = r.path
		}
	}

	// If an explicit directory itself failed to open (missing, symlink, invalid), fail with exit 1.
	if explicit_dir != "" && len(cat.items) == 0 && len(cat.diagnostics) == 1 {
		d := cat.diagnostics[0]
		#partial switch d.kind {
		case .Root_Invalid, .Root_Missing, .Root_Symlink, .Root_Unreadable:
			if machine {
				data, _ := api.failure("io", d.message)
				fmt.println(string(data))
			} else if d.path != "" {
				fmt.eprintf("sig: %s: %s\n", d.path, d.message)
			} else {
				fmt.eprintf("sig: %s\n", d.message)
			}
			return 1
		}
	}

	if machine {
		return emit_plugin_json(cat, root_paths)
	}
	show_plugins(cat)
	return 0
}

@(private = "file")
emit_plugin_json :: proc(cat: plugins.Catalog, root_paths: []string) -> int {
	items := make([]Plugin_Item, len(cat.items))
	for item, i in cat.items {
		items[i] = {
			format    = plugins.format_name(item.format),
			kind      = plugin_kind_name(item.kind),
			name      = item.name,
			basename  = item.basename,
			extension = item.extension,
			path      = item.path,
			root      = item.root,
		}
	}
	diags := make([]Plugin_Diag, len(cat.diagnostics))
	for d, i in cat.diagnostics {
		diags[i] = {
			kind    = plugin_diag_kind_name(d.kind),
			path    = d.path,
			message = d.message,
		}
	}
	reply := Plugin_Reply {
		ok               = true,
		count            = len(items),
		diagnostic_count = len(diags),
		scanned          = cat.scanned,
		truncated        = cat.truncated,
		roots            = root_paths,
		plugins          = items,
		diagnostics      = diags,
	}
	data, err := json.marshal(reply, {sort_maps_by_key = true})
	if err != nil {
		fail, _ := api.failure("internal", "cannot encode plugin catalog")
		fmt.println(string(fail))
		return 1
	}
	fmt.println(string(data))
	return 0
}

@(private = "file")
show_plugins :: proc(cat: plugins.Catalog) {
	diag_label := "diagnostic" if len(cat.diagnostics) == 1 else "diagnostics"
	trunc := " · truncated" if cat.truncated else ""
	fmt.printf(
		"Plugins · %d found · %d %s%s\n",
		len(cat.items),
		len(cat.diagnostics),
		diag_label,
		trunc,
	)
	if len(cat.items) == 0 {
		fmt.println("  (no plugins found)")
	} else {
		name_width := 16
		for item in cat.items {
			name_width = max(name_width, utf8.rune_count_in_string(item.name))
		}
		name_width = min(name_width, 36)

		formats := [3]plugins.Format{.AU, .VST3, .CLAP}
		for f in formats {
			count := 0
			for item in cat.items {
				if item.format == f {count += 1}
			}
			if count == 0 {continue}
			fmt.printf("\n%s (%d)\n", plugin_format_heading(f), count)
			for item in cat.items {
				if item.format != f {continue}
				fmt.print("  ")
				fmt.print(item.name)
				pad := max(2, name_width - utf8.rune_count_in_string(item.name) + 2)
				for _ in 0 ..< pad {fmt.print(" ")}
				fmt.printf("%-6s  %s\n", plugin_kind_name(item.kind), item.path)
			}
		}
	}

	if len(cat.diagnostics) > 0 {
		fmt.printf("\nDiagnostics (%d)\n", len(cat.diagnostics))
		shown := min(len(cat.diagnostics), 16)
		for d in cat.diagnostics[:shown] {
			if d.path != "" {
				fmt.printf("  %-16s  %s (%s)\n", plugin_diag_kind_name(d.kind), d.path, d.message)
			} else {
				fmt.printf("  %-16s  %s\n", plugin_diag_kind_name(d.kind), d.message)
			}
		}
		if len(cat.diagnostics) > shown {
			fmt.printf("  ... and %d more\n", len(cat.diagnostics) - shown)
		}
	}
}

@(private = "file")
plugin_format_heading :: proc(f: plugins.Format) -> string {
	switch f {
	case .AU:
		return "AU"
	case .VST3:
		return "VST3"
	case .CLAP:
		return "CLAP"
	}
	return ""
}

@(private = "file")
plugin_kind_name :: proc(k: plugins.Kind) -> string {
	switch k {
	case .Bundle:
		return "bundle"
	case .File:
		return "file"
	}
	return ""
}

@(private = "file")
plugin_diag_kind_name :: proc(k: plugins.Diagnostic_Kind) -> string {
	switch k {
	case .Root_Invalid:
		return "root_invalid"
	case .Root_Missing:
		return "root_missing"
	case .Root_Symlink:
		return "root_symlink"
	case .Root_Unreadable:
		return "root_unreadable"
	case .Symlink_Skipped:
		return "symlink_skipped"
	case .Malformed_Bundle:
		return "malformed_bundle"
	case .Invalid_Name:
		return "invalid_name"
	case .Depth_Limit:
		return "depth_limit"
	case .Entry_Limit:
		return "entry_limit"
	case .Result_Limit:
		return "result_limit"
	}
	return ""
}
