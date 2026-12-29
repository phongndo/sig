package api

import "../model"

// Human timeline notation BAR[:BEAT[:TICK]]. Positions are absolute and
// use the same bar/beat numbering as the ruler. -1 indicates invalid input.
timeline_tick :: proc "contextless" (text: string) -> int {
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
			if number > 1 + model.MAX_TICK / model.BAR {return -1}
			digit = true
		}
	}
	if !digit {return -1}
	parts[field] = number
	return model.position(parts[0], parts[1], parts[2])
}
