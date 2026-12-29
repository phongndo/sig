package audio

import "../model"

Tempo_Point :: model.Tempo_Point
Meter_Point :: model.Meter_Point

// Borrow only from a retained plan. Clock reads never visit the editor's document.
clock :: #force_inline proc "contextless" (plan: ^Plan) -> model.Clock {
	return {plan.tempo_milli, plan.tempo_points}
}

meter_map :: proc "contextless" (plan: ^Plan) -> model.Meter_Map {
	base := model.Meter{4, 4}
	if plan != nil && plan.beat_ticks > 0 && plan.bar_ticks >= plan.beat_ticks {
		base = {plan.bar_ticks / plan.beat_ticks, 4 * model.PPQ / plan.beat_ticks}
	}
	if plan == nil {return {base, nil}}
	return {base, plan.meter_points}
}

@(private)
clock_tag :: proc(h: u64, value: int) -> u64 {
	v := h
	for i in 0 ..< 4 {v = (v ~ u64(u8(value >> u32(8 * i)))) * 1099511628211}
	return v
}

meter_id :: proc(m: model.Meter_Map) -> u64 {
	if len(m.points) == 0 {return 0}
	base := model.resolved_meter(m.base)
	id := clock_tag(clock_tag(14695981039346656037, base.numerator), base.denominator)
	for p in m.points {id = clock_tag(clock_tag(clock_tag(id, p.tick), p.numerator), p.denominator)}
	return max(id, 1)
}

// Local queue tag for retrospective MIDI capture, never a file identity
// or permission. Compute once on the control thread. Hash musical values,
// excluding the derived fixed-point prefix and any address or padding.
tempo_id :: proc(c: model.Clock) -> u64 {
	if len(c.points) == 0 {return 0}
	id := clock_tag(14695981039346656037, c.base_milli)
	for point in c.points {id = clock_tag(clock_tag(id, point.tick), point.tempo_milli)}
	return max(id, 1)
}

// A plan switch preserves the musical tick and the position within its
// rounded frame interval. This keeps an unrelated edit sample-exact, even
// if it changes the tempo later in the song. The caller owns wrapping and EOF.
retime_frame :: proc "contextless" (old, next: ^Plan, frame: int) -> int {
	if old == nil ||
	   next == nil ||
	   old.tempo_milli <= 0 ||
	   next.tempo_milli <= 0 ||
	   frame <= 0 {return frame}
	if len(old.tempo_points) == 0 &&
	   len(next.tempo_points) == 0 &&
	   old.rate == next.rate &&
	   old.tempo_milli == next.tempo_milli {return frame}
	a, b := clock(old), clock(next)
	tick := model.tick_at_frame(frame, a, old.rate)
	if tick < 0 {return frame}
	from, to := model.frame(tick, a, old.rate), model.frame(tick, b, next.rate)
	if to < 0 {return frame}
	if frame == from {return to}
	if tick == model.MAX_TICK {
		// One-shot and insert tails can run past the last legal tick.
		n := i128(model.tempo_at(a, tick)) * i128(next.rate)
		d := i128(model.tempo_at(b, tick)) * i128(old.rate)
		return to + int((i128(frame - from) * n + d / 2) / d)
	}
	width := model.frame(tick + 1, a, old.rate) - from
	other := model.frame(tick + 1, b, next.rate) - to
	// Rounding into a shorter tick must stay inside its half-open span.
	return to + min(other - 1, ((frame - from) * other + width / 2) / width)
}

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
	start := model.frame(start_tick, clock(plan), plan.rate)
	end := model.frame(end_tick, clock(plan), plan.rate)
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
