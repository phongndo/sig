package main

import "../../src/model"
import "core:math"

// Index the pair once per publication. No ID strings survive the read,
// and every frame can find both marks without scanning the transition list.
index_blends :: proc(e: ^Editor, p: ^model.Project) {
	if len(p.blends) == 0 {
		clear(&e.blend_rows)
		return
	}
	resize(&e.blend_rows, len(p.clips))
	by_id := make(map[string]u16, 2 * len(p.blends))
	defer delete(by_id)
	for b, i in p.blends {
		by_id[b.from], by_id[b.to] = u16(i + 1), u16(i + 1)
	}
	for clip, i in p.clips {e.blend_rows[i] = by_id[clip.id]}
}
#assert(model.MAX_BLENDS <= max(u16))

pair_at :: proc(e: ^Editor, row: int) -> ^model.Blend {
	if e.current == nil {return nil}
	p := e.current.project
	if len(p.blends) == 0 ||
	   row < 0 ||
	   row >= len(p.clips) ||
	   row >= len(e.blend_rows) {return nil}
	index := int(e.blend_rows[row]) - 1
	if index < 0 || index >= len(p.blends) {return nil}
	return &p.blends[index]
}

// The original tick boundaries may be finer than a ruler pixel. The
// crossed ramps recall both middle pieces and their exact range.
pair_selected :: proc(e: ^Editor, row: int) -> bool {
	return take_member(e, row) >= 0 && take_status(e, selection(&e.rt)) == .Blended
}

recall_pair :: proc(e: ^Editor, row: int) {
	b := pair_at(e, row)
	if b == nil {return}
	if pair_selected(e, row) {
		select_clip(e, row)
		notice(e, "")
		return
	}
	p := e.current.project
	from, to := model.index(p.clips, b.from), model.index(p.clips, b.to)
	if from < 0 || to < 0 || !select_section(e, b.start_tick, b.end_tick) {return}
	clear_takes(e)
	e.takes.indices[0], e.takes.indices[1] = u16(from), u16(to)
	e.takes.revision, e.takes.count = e.current.revision, 2
	select_clip(e, to)
}

TAKE_FADE :: 5

// Require a clear source. Never infer a transition direction from track
// order, solo buttons, mixer levels or two layered clips.
@(private)
fade_choice :: proc(e: ^Editor, cut: Section, status: Take_Status) -> (from, problem: string) {
	if status != .Ready &&
	   status != .Blended &&
	   status != .Current {return "", "Choose a covered range first"}
	if e.takes.count != 2 {return "", "Crossfades need exactly two takes"}
	p := e.current.project
	if !model.valid_blend_time(
		{start_tick = cut.first, end_tick = cut.last, milliseconds = TAKE_FADE},
		model.clock(p),
	) {
		return "", "5 ms at both ends needs a range of at least 12 ms"
	}
	winner := &p.clips[e.grid.clip_index]
	other := &p.clips[e.takes.indices[1 - take_member(e, e.grid.clip_index)]]
	if b := pair_at(e, e.grid.clip_index); b != nil {
		if winner.id != b.to {return "", "Use a hard cut before reversing this crossfade"}
		if b.milliseconds == TAKE_FADE && !other.muted && !winner.muted {
			return "", "5 ms crossfades in use   ·   Choose Hard cut to remove them"
		}
	} else if other.muted || !winner.muted {
		return "",
			"Select the muted take and leave the other take unmuted   ·   M toggles clip mute"
	}
	return other.id, ""
}

@(private)
fade_button :: proc(c: ^Canvas, e: ^Editor, b: Box, status: Take_Status, a: ^Action) {
	hot := over(c, b)
	if hot {a^ = {
			op    = .UseTake,
			delta = TAKE_FADE,
		}}
	bg, fg := c.theme.rule, c.theme.dim
	if status == .Blended && pair_at(e, e.grid.clip_index).milliseconds == TAKE_FADE {
		bg, fg = c.theme.armed, c.theme.accent
	}
	if _, why := fade_choice(e, display_section(e), status); why == "" {
		bg, fg = c.theme.accent if hot else c.theme.armed, c.theme.ink if hot else c.theme.accent
	}
	fill(c, b, bg)
	icon(c, {b.x + 2, b.y, 26, b.h}, .Crossfade, fg)
	if b.w > 30 {label(c, {b.x + 30, b.y, b.w - 32, b.h}, "5 ms", fg, .Bold)}
}

LOCKED_TAKE_HINT :: "Crossfaded edges   ·   Click the crossed ramps, then Hard cut before trimming or splitting"

trim_locked :: proc(e: ^Editor, edge: Audio_Edge) -> bool {
	return (edge == .TrimStart || edge == .TrimEnd) && pair_at(e, e.grid.clip_index) != nil
}

// The two ramps have equal duration but may occupy different numbers
// of ticks. A tempo boundary may even fall inside one ramp.
@(private)
blend_spans :: proc(tempo: model.Clock, pair: ^model.Blend, pixels_per_tick: f64) -> (int, int) {
	frames := f64(pair.milliseconds * (RATE / 1000))
	left, right := f64(pair.start_tick), f64(pair.end_tick)
	rise := frame_time(tempo, time_frame(tempo, left) + frames) - left
	fall := right - frame_time(tempo, time_frame(tempo, right) - frames)
	return int(math.round(rise * pixels_per_tick)), int(math.round(fall * pixels_per_tick))
}

// This take is silent between its two ramps. Use the projected source
// bounds, not the scrolled viewport edges. A four-point cap remains
// visible when the fade itself occupies less than a pixel.
draw_outgoing :: proc(
	c: ^Canvas,
	e: ^Editor,
	b: Box,
	start, end: int,
	pair: ^model.Blend,
	col: u32,
) {
	if b.w < 1 || b.h < 4 {return}
	view := timeline_window(e)
	left_span, right_span := blend_spans(
		model.clock(e.current.project),
		pair,
		f64(c.w - LEFT - PAD) / view.span,
	)
	lo, hi := max(b.x, start + left_span), min(b.x + b.w, end - right_span)
	if hi > lo {
		shade(c, {lo - c.ox, b.y - c.oy, hi - lo, b.h}, c.theme.panel, 164)
	}
	for interval in ([2][2]int{{start, start + max(6, left_span)}, {end - max(6, right_span), end}}) {
		left, right := max(b.x, interval[0]), min(b.x + b.w, interval[1])
		if right > left {fill(c, {left, b.y + b.h - 3, right - left, 3}, col)}
	}
}
