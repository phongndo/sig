package main

import "core:encoding/json"
import "core:fmt"
import "core:slice"

@(private)
show_snapshot :: proc(name: string, entry: json.Object) {
	meter := entry["meter"].(json.Object)
	fmt.printf(
		"  %-10s %s   %g BPM   %d/%d   Tracks %d   Clips %d   Notes %d",
		name,
		entry["name"].(string),
		f64(entry["tempo_milli"].(i64)) / 1000,
		meter["numerator"].(i64),
		meter["denominator"].(i64),
		entry["tracks"].(i64),
		entry["clips"].(i64),
		entry["notes"].(i64),
	)
	if lanes := entry["automation_lanes"].(i64); lanes != 0 {fmt.printf("   Curves %d", lanes)}
	if prints := entry["prints"].(i64); prints != 0 {fmt.printf("   Prints %d", prints)}
	if blends := entry["blends"].(i64); blends != 0 {fmt.printf("   Blends %d", blends)}
	for key in ([2]string{"origin", "request_id"}) {
		if text := entry[key].(string); text != "" {fmt.printf("   %s", text)}
	}
	fmt.println()
}

show_history :: proc(obj: json.Object) {
	fmt.printf(
		"Revision %d   ·   %d undo   ·   %d redo\n",
		obj["revision"].(i64),
		len(obj["undo"].(json.Array)),
		len(obj["redo"].(json.Array)),
	)
	show_snapshot("Current", obj["current"].(json.Object))
	for side in ([2]string{"undo", "redo"}) {
		for row in obj[side].(json.Array) {
			entry := row.(json.Object)
			show_snapshot(fmt.tprintf("%s %d", side, entry["steps"].(i64)), entry)
		}
	}
}

@(private)
show_change :: proc(row: json.Object) {
	op := row["change"].(string)
	id, _ := row["id"].(string)
	if pattern, ok := row["pattern"].(string); ok {id = fmt.tprintf("%s/%s", pattern, id)}
	fmt.printf("  %-8s %s %s", op, row["kind"].(string), id)
	from, to := row["before_index"].(i64), row["after_index"].(i64)
	if from >= 0 && to >= 0 && from != to {fmt.printf("   index %d → %d", from, to)}
	before, _ := row["before"].(json.Object)
	after, _ := row["after"].(json.Object)
	fields := make([dynamic]string)
	for k in (before if from >= 0 else after) {
		if k != "id" {append(&fields, k)}
	}
	slice.sort(fields[:])
	for k in fields {
		a, _ := json.unparse(before[k], {sort_maps_by_key = true})
		b, _ := json.unparse(after[k], {sort_maps_by_key = true})
		if a == b {continue}
		if from < 0 || to < 0 {
			fmt.printf("   %s %s", k, a if to < 0 else b)
		} else {
			fmt.printf("   %s %s → %s", k, a, b)
		}
	}
	fmt.println()
}

show_diff :: proc(obj: json.Object) {
	target := obj["target"].(string)
	after := obj["after"].(json.Object)
	if target != "edits" {target = fmt.tprintf("%s %d", target, after["steps"].(i64))}
	count := obj["total"].(i64)
	fmt.printf(
		"Revision %d → %s   ·   %d %s",
		obj["revision"].(i64),
		target,
		count,
		"change" if count == 1 else "changes",
	)
	if id := after["request_id"].(string); id != "" {fmt.printf("   ·   %s", id)}
	fmt.println()
	if count > obj["returned"].(i64) {
		summary := obj["summary"].(json.Object)
		kinds := make([dynamic]string)
		for name in summary {append(&kinds, name)}
		slice.sort(kinds[:])
		for kind in kinds {
			total: i64
			for _, n in summary[kind].(json.Object) {total += n.(i64)}
			fmt.printf("  %s %d", kind, total)
		}
		fmt.println()
	}
	for row in obj["items"].(json.Array) {show_change(row.(json.Object))}
	if obj["has_more"].(bool) {
		fmt.printf(
			"  More at --offset %d --expected-revision %d\n",
			obj["offset"].(i64) + obj["returned"].(i64),
			obj["revision"].(i64),
		)
	}
}
