package audio

import "../model"

// Half-open absolute playback frame range [start, end).
Region :: struct {
	start, end: int,
}

// Validate tick bounds and convert them to an absolute frame region within plan.length.
region :: proc "contextless" (plan: ^Plan, start_tick, end_tick: int) -> (Region, string) {
	if plan == nil {
		return {}, "missing plan"
	}
	if start_tick < 0 || end_tick <= start_tick || end_tick > model.MAX_TICK {
		return {}, "invalid region tick bounds"
	}
	start := model.frame(start_tick, plan.tempo_milli, plan.rate)
	end := model.frame(end_tick, plan.tempo_milli, plan.rate)
	if start < 0 || end < 0 {
		return {}, "invalid plan tempo or sample rate"
	}
	if end <= start {
		return {}, "empty region"
	}
	if end > plan.length {
		return {}, "region exceeds arrangement length"
	}
	return Region{start = start, end = end}, ""
}

// Render exact looping copies of [window.start, window.end) from the underlying
// song, preserving voices active at window.start and cutting tails at window.end.
// Emits silence on empty or invalid inputs and never allocates or loops unboundedly.
process_region :: proc "contextless" (
	plan: ^Plan,
	cursor: ^Cursor,
	output: [][2]f32,
	window: Region,
	levels: ^Levels = nil,
) {
	if levels != nil {
		levels.peaks = {}
	}
	if len(output) == 0 {return}
	if plan == nil ||
	   cursor == nil ||
	   window.start < 0 ||
	   window.end <= window.start ||
	   window.end > plan.length ||
	   window.end > plan.frames {
		for &dst in output {dst = {}}
		if levels != nil {advance_mix(&levels.mix, len(output))}
		return
	}

	if plan.inserts != nil {
		run_inserts(plan, cursor, output, window, levels)
		return
	}
	// With no inserts or fader ramp, complete laps have identical samples,
	// meter maxima and cursor state. Always render partial laps normally.
	repeatable := levels == nil || !levels.mix.active
	has_start := false
	start_cursor: Cursor
	if cursor.frame < window.start || cursor.frame >= window.end {
		seek(plan, cursor, window.start)
		start_cursor = cursor^
		has_start = true
	}

	for at := 0; at < len(output); {
		n := min(len(output) - at, window.end - cursor.frame)
		chunk := output[at:at + n]
		if levels != nil {
			run_metered(plan, cursor, chunk, false, levels)
		} else {
			process(plan, cursor, chunk, false)
		}
		at += n
		if cursor.frame >= window.end {
			if !has_start {
				seek(plan, cursor, window.start)
				start_cursor = cursor^
				has_start = true
			} else {
				cursor.frame = start_cursor.frame
				for i in 0 ..< plan.voices {
					cursor.next[i] = start_cursor.next[i]
				}
			}
			if repeatable && n == window.end - window.start {
				for len(output) - at >= n {
					copy(output[at:at + n], chunk)
					at += n
				}
			}
		}
	}
}
