package api

import "../model"
import "core:encoding/json"

// Human timeline notation BAR[:BEAT[:TICK]]. Positions are absolute and
// use the same bar/beat numbering as the ruler. -1 indicates invalid input.
timeline_tick :: proc "contextless" (text: string, meter := model.Meter_Map{}) -> int {
	parts := [3]int{0, 1, 0}
	field, number := 0, 0
	digit := false
	if len(text) > 16 {return -1}
	for i in 0 ..< len(text) {
		c := text[i]
		if c == ':' {
			if !digit || field == 2 {return -1}
			parts[field] = number
			field += 1
			digit = false
			number = 0
		} else {
			if c < '0' || c > '9' {return -1}
			number = number * 10 + int(c - '0')
			if number > model.MAX_TICK {return -1}
			digit = true
		}
	}
	if !digit {return -1}
	parts[field] = number
	return model.grid_tick(meter, parts[0], parts[1], parts[2])
}

// Resolve bar notation against the same immutable snapshot as the DSP,
// including any proposed meter change in an audition.
@(private)
timeline_range :: proc(
	meter: model.Meter_Map,
	obj: json.Object,
) -> (
	start, end: int,
	why: string,
) {
	if "from" in obj || "to" in obj {
		if "start_tick" in obj ||
		   "end_tick" in obj {return 0, 0, "choose musical positions or ticks"}
		start = timeline_tick(obj["from"].(string) or_else "", meter)
		end = timeline_tick(obj["to"].(string) or_else "", meter)
		if start < 0 || end <= start {
			return 0, 0, "use BAR[:BEAT[:TICK]] in the project meter and a later end position"
		}
	} else if "start_tick" in obj || "end_tick" in obj {
		start, end = number(obj, "start_tick", -1), number(obj, "end_tick", -1)
		if start < 0 || end <= start || end > model.MAX_TICK {
			return 0, 0, "supply start_tick and a later end_tick within the arrangement"
		}
	}
	return
}
