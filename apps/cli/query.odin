package main

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// Validate positional CLI form `sig query <kind>` and place kind into options.
prepare_query :: proc(pos: []string, options: ^json.Object) -> string {
	if len(pos) != 2 {
		return(
			"use sig query tracks|patterns|clips|blends|notes|expression|samples|routes|effects|automation|presets|freezes|prints|tempos|meters|track_delays|articulations|cc_fanout|macros|plugin_slots|track_colors|track_groups|note_details" \
		)
	}
	if "kind" in options^ {
		return "specify query kind positionally, not with --kind"
	}
	options^["kind"] = pos[1]
	return ""
}

// Render compact, dynamically aligned tabular output for `sig query` responses.
show_query :: proc(obj: json.Object) {
	kind, _ := obj["kind"].(string)
	rev, _ := obj["revision"].(i64)
	total, _ := obj["total"].(i64)
	offset, _ := obj["offset"].(i64)
	returned, _ := obj["returned"].(i64)
	has_more, _ := obj["has_more"].(bool)

	title := query_title(kind)
	if offset > 0 || has_more {
		suffix := ", more" if has_more else ""
		fmt.printf(
			"%s · revision %d · %d/%d (offset %d%s)\n",
			title,
			rev,
			returned,
			total,
			offset,
			suffix,
		)
	} else {
		fmt.printf("%s · revision %d · %d/%d\n", title, rev, returned, total)
	}

	fields_arr, has_fields := obj["fields"].(json.Array)
	items_arr, has_items := obj["items"].(json.Array)
	if !has_fields || !has_items || len(items_arr) == 0 {
		fmt.println("  (no matches)")
		return
	}

	cols := len(fields_arr)
	names := make([]string, cols)
	headers := make([]string, cols)
	widths := make([]int, cols)
	numeric := make([]bool, cols)
	for f, c in fields_arr {
		name := f.(string)
		names[c] = name
		switch name {
		case "frame_48k":
			headers[c] = "FRAME @ 48 kHz"
		case "tempo_milli":
			headers[c] = "BPM"
		case:
			headers[c] = strings.to_upper(name)
		}
		widths[c] = len(headers[c])
		numeric[c] = query_is_numeric_field(name)
	}

	cells := make([]string, len(items_arr) * cols)
	for item, r in items_arr {
		row := item.(json.Object)
		for c in 0 ..< cols {
			text := query_format_cell(names[c], row[names[c]])
			cells[r * cols + c] = text
			w := utf8.rune_count_in_string(text)
			if w > widths[c] {widths[c] = w}
		}
	}

	query_print_row(headers, widths, numeric)
	for r in 0 ..< len(items_arr) {
		query_print_row(cells[r * cols:(r + 1) * cols], widths, numeric)
	}
}

@(private = "file")
query_title :: proc(kind: string) -> string {
	switch kind {
	case "meters":
		return "Time signatures"
	case "tempos":
		return "Tempo map"
	case "automation":
		return "Automation points"
	case "presets":
		return "Plug-in presets"
	case "prints":
		return "Channel effect prints"
	case "freezes":
		return "Frozen instruments"
	case "effects":
		return "Effects"
	case "routes":
		return "Routes"
	case "tracks":
		return "Tracks"
	case "patterns":
		return "Patterns"
	case "blends":
		return "Take blends"
	case "clips":
		return "Clips"
	case "notes":
		return "Notes"
	case "expression":
		return "MIDI expression"
	case "samples":
		return "Samples"
	case "track_delays":
		return "Track delays"
	case "articulations":
		return "Articulations"
	case "cc_fanout":
		return "MIDI CC fan-out"
	case "macros":
		return "Macros"
	case "plugin_slots":
		return "Plug-in slots"
	case "track_colors":
		return "Track colors"
	case "track_groups":
		return "Track groups"
	case "note_details":
		return "Note details"
	}
	return kind
}

@(private = "file")
query_is_numeric_field :: proc(name: string) -> bool {
	switch name {
	case "index",
	     "tempo_milli",
	     "frame_48k",
	     "frames",
	     "value",
	     "gain_db",
	     "pan",
	     "length",
	     "notes",
	     "expression",
	     "midi_channel",
	     "clips",
	     "tick",
	     "start_tick",
	     "milliseconds",
	     "end_tick",
	     "key",
	     "velocity",
	     "duration",
	     "loop_start",
	     "loop_end",
	     "delay_ms",
	     "keyswitch",
	     "cc",
	     "multi_out_bus",
	     "fine_pitch":
		return true
	}
	return false
}

@(private = "file")
query_format_cell :: proc(field: string, v: json.Value) -> string {
	switch x in v {
	case string:
		return x
	case i64:
		if field == "tempo_milli" {return fmt.aprintf("%.3f", f64(x) / 1000)}
		if field == "gain_db" {return fmt.aprintf("%.1f", f64(x))}
		if field == "pan" {return fmt.aprintf("%.2f", f64(x))}
		return fmt.aprintf("%d", x)
	case f64:
		if field == "gain_db" {return fmt.aprintf("%.1f", x)}
		if field == "pan" {return fmt.aprintf("%.2f", x)}
		return fmt.aprintf("%g", x)
	case bool:
		return "true" if x else "false"
	case json.Object:
		text, _ := json.unparse(x, {sort_maps_by_key = true})
		return text
	case json.Null, json.Array:
		return ""
	}
	return ""
}

@(private = "file")
query_print_row :: proc(values: []string, widths: []int, numeric: []bool) {
	fmt.print("  ")
	for v, c in values {
		if c > 0 {fmt.print("  ")}
		pad := max(0, widths[c] - utf8.rune_count_in_string(v))
		if numeric[c] {
			for _ in 0 ..< pad {fmt.print(" ")}
			fmt.print(v)
		} else {
			fmt.print(v)
			if c + 1 < len(values) {
				for _ in 0 ..< pad {fmt.print(" ")}
			}
		}
	}
	fmt.println()
}
