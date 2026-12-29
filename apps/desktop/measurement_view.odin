package main

import "core:fmt"
import "core:math"
import "core:sync"

@(private)
measure_tab :: proc(c: ^Canvas, b: Box, title: string, selected, enabled: bool) -> bool {
	hot := enabled && over(c, b)
	if hot {fill(c, b, c.theme.focus)}
	if selected {fill(c, {b.x, b.y + b.h - 2, b.w, 2}, c.theme.accent)}
	label(
		c,
		b,
		title,
		c.theme.fg if selected || hot else (c.theme.dim if enabled else c.theme.soft),
		.Caption,
		true,
	)
	return hot
}

measurement_panel :: proc(c: ^Canvas, e: ^Editor, bar, b: Box, a: ^Action) {
	right := b.x + b.w
	j := e.measurement
	busy := measuring(e)
	loop := j != nil && j.cut.last > 0
	heading := "Loudness"
	if loop && j.cut != selection(&e.rt) {heading = "Previous loop"}
	label(c, {bar.x + 32, bar.y, max(0, bar.w - 176), 30}, heading, c.theme.fg, .Bold)
	if busy && tool(c, {right - 141, bar.y, 28, 30}, .Close) {a^ = measure_button(.Cancel)}
	ok := can_measure(e)
	if measure_tab(
		c,
		{right - 111, bar.y, 54, 30},
		"Mix",
		j != nil && !loop,
		ok,
	) {a^ = measure_button(.Mix)}
	if measure_tab(
		c,
		{right - 56, bar.y, 54, 30},
		"Loop",
		loop,
		ok && selection(&e.rt).last > 0,
	) {a^ = measure_button(.Loop)}
	fill(c, {b.x, b.y - 3, b.w, 1}, c.theme.rule)
	if b.h < 40 || b.w < 184 {return}
	if j == nil {
		title := "Measure the mix or select a loop."
		if !can_measure(e) {title = "Add a clip to measure the mix."}
		label(c, {b.x + 8, b.y + 7, b.w - 16, 22}, title, c.theme.dim, .Body)
		if b.h >= 61 &&
		   can_measure(e) &&
		   action_button(
			   c,
			   {b.x + 8, b.y + 34, 143, 26},
			   .Play,
			   "Measure mix",
		   ) {a^ = measure_button(.Mix)}
		return
	}
	if busy {
		status := "Measuring loop" if loop else "Measuring mix"
		if sync.atomic_load(&j.stop) {status = "Cancelling"}
		label(c, {b.x + 8, b.y + 8, b.w - 110, 22}, status, c.theme.dim, .Body)
		measure_time(c, {right - 96, b.y + 8, 88, 22}, j.displayed * (RATE / 10), c.theme.fg)
		return
	}
	if j.status.error {
		fitted_label(
			c,
			{b.x + 8, b.y + 8, b.w - 16, 24},
			string(j.status.hint[:j.status.hint_size]),
			c.theme.warn,
			.Body,
		)
		return
	}
	measurement_body(c, e, j, b, a)
}

@(private)
measure_time :: proc(c: ^Canvas, b: Box, frame: int, ink: u32) {
	ms := frame * 1000 / RATE
	figures(
		c,
		b,
		fmt.tprintf("%02d:%02d.%03d", ms / 60000, ms / 1000 % 60, ms % 1000),
		ink,
		.Caption,
	)
}

@(private)
measure_value :: proc(c: ^Canvas, b: Box, name, unit: string, reading: Maybe(f64), peak := false) {
	value, ok := reading.(f64)
	title := fmt.tprintf("%.1f", value) if ok else "--.-"
	ink := c.theme.warn if peak && ok && value >= 0 else c.theme.fg if ok else c.theme.soft
	label(c, {b.x + 8, b.y, b.w - 10, 18}, name, c.theme.dim, .Small)
	wide := b.w >= 135 && b.h >= 45
	digits := 76 if b.w >= 135 else 54
	figures(c, {b.x + 4, b.y + 18, digits, b.h - 18}, title, ink, .Digits if wide else .Body)
	label(c, {b.x + digits + 9, b.y + 19, b.w - digits - 9, b.h - 19}, unit, c.theme.dim, .Small)
}

@(private)
measurement_body :: proc(c: ^Canvas, e: ^Editor, j: ^Measurement, b: Box, a: ^Action) {
	r := &j.report
	w := b.w / 2
	h := clamp((b.h - 26) / 2, 33, 52)
	measure_value(c, {b.x, b.y, w, h}, "Integrated", "LUFS", r.integrated_lufs)
	measure_value(c, {b.x + w, b.y, b.w - w, h}, "True peak", "dBTP", r.true_peak_dbtp, true)
	fill(c, {b.x + w - 1, b.y + 4, 1, h - 4}, c.theme.rule)
	y := b.y + h + 4
	bottom := b.y + b.h
	if bottom - y >= 70 {
		measure_value(c, {b.x, y, w, 34}, "Momentary max", "LUFS", r.momentary_max_lufs)
		measure_value(
			c,
			{b.x + w, y, b.w - w, 34},
			"Short-term max",
			"LUFS",
			r.short_term_max_lufs,
		)
		fill(c, {b.x + w - 1, y + 2, 1, 32}, c.theme.rule)
		y += 39
	}
	if bottom - y < 28 {return}
	if bottom - y >= 99 {
		measure_curve(c, e, j, {b.x + 4, y + 3, b.w - 8, bottom - y - 36}, a)
	}
	foot := Box{b.x, bottom - 28, b.w, 28}
	ok := r.peak.peak > 0 && last_seek_frame(e) >= 0
	hot := ok && over(c, foot)
	if hot {fill(c, foot, c.theme.focus); a^ = measure_button(.Peak)}
	fill(c, {foot.x, foot.y, foot.w, 1}, c.theme.rule)
	ink := c.theme.fg if hot else c.theme.dim if ok else c.theme.soft
	icon(c, {b.x + 2, foot.y, 26, 28}, .Clock, ink)
	label(c, {b.x + 31, foot.y, b.w - 134, 28}, "Go to peak" if ok else "No peak", ink, .Caption)
	if ok {
		label(
			c,
			{b.x + b.w - 105, foot.y, 16, 28},
			"L" if r.peak.channel == 0 else "R",
			c.theme.soft,
			.Small,
			true,
		)
		measure_time(c, {b.x + b.w - 90, foot.y, 82, 28}, j.start + r.peak.location.frame, ink)
	}
}

@(private)
measure_curve :: proc(c: ^Canvas, e: ^Editor, j: ^Measurement, b: Box, a: ^Action) {
	p := Box{b.x + 27, b.y + 22, b.w - 31, b.h - 24}
	n := j.report.blocks
	if n == 0 {
		label(c, b, "400 ms needed for momentary LUFS", c.theme.soft, .Caption, true)
		return
	}
	frames := j.stats.frames
	fill(c, p, c.theme.bg)
	for level in ([4]int{6, 18, 30, 42}) {
		if p.h < 67 && (level == 18 || level == 42) {continue}
		y := p.y + level * (p.h - 1) / 48
		fill(c, {p.x, y, p.w, 1}, c.theme.rule)
		figures(c, {b.x, y - 7, 23, 14}, fmt.tprintf("-%d", level), c.theme.soft)
	}
	// A 400 ms reading sits at the centre of its window. Keep both
	// extremes of the envelope when many readings share one column.
	area := tint(c.theme.bg, c.theme.accent, 17)
	begin := 0
	for x in 0 ..< p.w {
		last := min(frames - 1, (2 * x + 1) * (frames - 1) / (2 * max(1, p.w - 1)))
		end := measure_index(last, n)
		lo, hi := j.db[begin], j.db[begin]
		for i := begin + 1; i <= end; i += 1 {
			lo = min(lo, j.db[i])
			hi = max(hi, j.db[i])
		}
		begin = end
		top := clamp(int(math.round(-hi * f32(p.h - 1) / 48)), 0, p.h - 1)
		if top == p.h - 1 {continue}
		bottom := clamp(int(math.round(-lo * f32(p.h - 1) / 48)), 0, p.h - 1)
		fill(c, {p.x + x, p.y + bottom, 1, p.h - bottom}, area)
		fill(c, {p.x + x, p.y + top, 1, 1 + bottom - top}, c.theme.accent)
	}
	ink := c.theme.dim
	cursor := display_frame(e) - j.start
	dragging := e.drag.action.op == .Seek && e.drag.action.seek == .Loudness
	hover := (dragging || over(c, p)) && last_seek_frame(e) >= 0
	if hover {
		if !dragging {cursor = measure_frame(c.mx, p.x, p.w, frames)}
		a^ = {
			op   = .Seek,
			seek = .Loudness,
			col  = p.x,
			row  = p.w,
		}
		ink = c.theme.fg
	}
	digits := "--.-"
	if cursor >= 0 && cursor < frames {
		x := p.x + (cursor * (p.w - 1) + (frames - 1) / 2) / max(1, frames - 1)
		fill(c, {x, p.y, 1, p.h}, ink)
		if db := j.db[measure_index(cursor, n)]; db > -160 {digits = fmt.tprintf("%.1f", db)}
	}
	label(c, {b.x + 2, b.y, b.w - 182, 20}, "Momentary", c.theme.dim, .Small)
	figures(c, {b.x + b.w - 177, b.y, 48, 20}, digits, ink, .Caption)
	label(c, {b.x + b.w - 125, b.y, 32, 20}, "LUFS", c.theme.dim, .Small)
	measure_time(
		c,
		{b.x + b.w - 94, b.y, 90, 20},
		j.start + (cursor if cursor >= 0 && cursor < frames else frames),
		ink,
	)
}

@(private)
measure_frame :: proc(x, left, width, frames: int) -> int {
	w := max(1, width - 1)
	return (clamp(x - left, 0, w) * (frames - 1) + w / 2) / w
}

@(private)
measure_index :: proc(frame, blocks: int) -> int {
	hop :: RATE / 10
	return clamp((frame + hop / 2) / hop - 2, 0, blocks - 1)
}
