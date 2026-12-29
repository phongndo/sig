package main

import "../../src/model"
import "core:fmt"

LANES :: HEADER + 60

timeline_x :: proc(c: ^Canvas, e: ^Editor, tick: int) -> int {
	return LEFT + time_x(timeline_window(e), tick, c.w - LEFT - PAD)
}

mix_switch :: proc(c: ^Canvas, a: ^Action, x, y, i: int, t: model.Track) {
	for on, j in ([2]bool{t.muted, t.solo}) {
		b := Box{x + 26 * j, y, 22, 21}
		hot := over(c, b)
		color: u32 = c.theme.warn if j == 0 else c.theme.accent
		fill(c, b, color if on else (c.theme.hover if hot else c.theme.rule))
		label(c, b, "M" if j == 0 else "S", c.theme.ink if on else c.theme.dim, .Small, true)
		if hot {a^ = {
				op  = .Mute if j == 0 else .Solo,
				row = i,
			}}
	}
}

arrangement :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	p, g := e.current.project, &e.grid
	if e.bars == 0 {e.bars = 8}
	view := timeline_window(e)
	bar_length, beat_length := model.bar_ticks(p.meter), model.beat_ticks(p.meter)
	from_tick, to_tick := visible_ticks(view)
	recording := recording_lane(e)
	clock_height := 24 if recording && l.lane >= 128 else 0
	axis := track_rows(e, l)
	advance_rows(c, e, axis)
	rows := row_window(axis, LANES, len(p.tracks))
	if l.split == LANES {rows.end = rows.first}
	lanes := Box{SIDE, LANES, c.w - SIDE, l.split - LANES}
	fill(c, {SIDE, HEADER, c.w - SIDE, 32}, c.theme.bg)
	x := SIDE + max(132, c.tab_end + 4)
	cut := display_section(e)
	if e.swap.active {
		swap_banner(c, e, x, HEADER)
	} else {
		if x + 30 <= c.w - 60 && tool(c, {x, HEADER + 2, 30, 28}, .Plus) {a^ = {
				op    = .Variation,
				delta = int(Variation.New),
			}}
		x += 42
		// Compact the left group before dropping any navigation controls.
		// Selecting a clip or loop must not move the right group.
		nav := c.w - 230
		room := nav - x
		if room >= 30 {fill(c, {x - 6, HEADER + 9, 1, 14}, c.theme.rule)}
		if used := take_button(c, e, x, room, a); used > 0 {
			x += used
			room -= used
		}
		if cut.last > cut.first {
			range_toolbar(c, e, x, room, a)
		} else if g.clip != nil {
			if selected_audio(e).rate > 0 && room >= 30 {
				at := x + 4 * 31
				if room < 4 * 31 + 30 {at = x; x += 31; room -= 31}
				box := Box{at, HEADER + 2, 30, 28}
				if tool(c, box, .Scissors, false, can_split_audio(e)) ||
				   over(c, box) && pair_at(e, e.grid.clip_index) != nil {a^ = {
						op = .SplitAudio,
					}}
			}
			for glyph, i in ([4]Icon{.Link, .Repeat, .Fork, .Trash}) {
				if i * 31 + 30 > room {break}
				if tool(c, {x + i * 31, HEADER + 2, 30, 28}, glyph) {
					ops := [4]Variation{.Repeat, .Clone, .Unique, .Remove}; a^ = {
						op    = .Variation,
						delta = int(ops[i]),
					}
				}
			}
		}
		if x <= nav && tool(c, {nav, HEADER + 2, 28, 28}, .Left, false, view.first > 0) {a^ = {
				op    = .Scroll,
				delta = -1,
			}}
		if x <= nav && tool(c, {nav + 32, HEADER + 2, 28, 28}, .Right) {a^ = {
				op    = .Scroll,
				delta = 1,
			}}
		if x <= nav {fill(c, {nav + 67, HEADER + 8, 1, 16}, c.theme.hover)}
		if x <= nav + 74 &&
		   tool(
			   c,
			   {nav + 74, HEADER + 2, 28, 28},
			   .Minus,
			   false,
			   view.span < timeline_limit(e),
		   ) {a^ = {
				op    = .Zoom,
				delta = 1,
			}}
		if x <= nav + 74 &&
		   tool(
			   c,
			   {nav + 106, HEADER + 2, 28, 28},
			   .Plus,
			   false,
			   view.span > f64(bar_length),
		   ) {a^ = {
				op    = .Zoom,
				delta = -1,
			}}
		if x <= nav + 138 &&
		   tool(c, {nav + 138, HEADER + 2, 28, 28}, .FitTime, false, e.arranged_ticks > 0) {
			a^ = {
				op = .FitTime,
			}
		}
	}
	fill(c, {SIDE, LANES - 28, c.w - SIDE, 28}, c.theme.panel)
	automation_toggle(c, e, a)
	if len(p.tracks) > l.track_count && l.split > LANES {
		if tool(c, {LEFT - 65, LANES - 26, 24, 24}, .Left) {a^ = {
				op    = .TrackPage,
				delta = -1,
			}}
		if tool(c, {LEFT - 37, LANES - 26, 24, 24}, .Right) {a^ = {
				op    = .TrackPage,
				delta = 1,
			}}
	}
	saved := clip_music_rows(c, lanes, rows, axis.limit > 0)
	for i in rows.first ..< rows.end {
		y := row_y(rows, i)
		fill(c, {SIDE, y, GUTTER - 1, l.lane - 1}, c.theme.strip)
		fill(c, {LEFT, y, c.w - LEFT, l.lane - 1}, c.theme.panel)
		t := p.tracks[i]
		b := Box{SIDE, y, GUTTER - 1, l.lane - 1}
		if over(c, b) {a^ = {
				op  = .Track,
				row = i,
			}}
		if g.track == &p.tracks[i] || over(c, b) {fill(c, b, c.theme.focus)}
		fill(c, {SIDE, y + 1, 3, l.lane - 2}, track_color(c, i))
		automation_marker(c, e, a, i, y, l.lane)
		header := min(72, l.lane) if recording else l.lane
		if e.rename.active && e.rename.row == i {
			fill(
				c,
				{SIDE + 10, y + 2, 110, header / 2},
				c.theme.armed if e.rename.selected else c.theme.bg,
			)
			label(
				c,
				{SIDE + 13, y + 2, 107, header / 2},
				rename_text(&e.rename),
				c.theme.accent,
				.Bold,
			)
		} else if freeze_badge(c, e, a, i, y, header) {
			fitted_label(c, {SIDE + 15, y + 2, 82, header / 2}, t.name, c.theme.fg, .Bold)
		} else {label(c, {SIDE + 15, y + 2, 111, header / 2}, t.name, c.theme.fg, .Bold)}
		gain, automated, dragging := strip_reading(e, i, false)
		level_readout(
			c,
			{SIDE + 5, y + header / 2 - 1, 65, header / 2 - 2},
			f64(gain) / 10,
			c.theme.accent if automated || dragging else c.theme.dim,
		)
		for peak, k in e.channels[i] {meter(c, {SIDE + 77, y + 3 * header / 4 - 6 + k * 5, 36, 3}, peak)}
		mix_switch(c, a, LEFT - 60, y + (header - 21) / 2, i, t)
	}
	restore_rows(c, saved)
	first := clamp(timeline_x(c, e, cut.first), LEFT, c.w - PAD)
	last := clamp(timeline_x(c, e, cut.last), LEFT, c.w - PAD)
	if last > first {
		fill(c, {first, LANES - 28, last - first, 28}, tint(c.theme.strip, c.theme.accent, 14))
	}
	subdivide := clip_grid(e) == STEP
	minor, major := ruler_density(view, c.w - LEFT - PAD, bar_length)
	start_bar := int(view.first) / bar_length
	for bar := start_bar / minor * minor; bar <= (to_tick - 1) / bar_length; bar += minor {
		at := bar * bar_length
		xx := timeline_x(c, e, at)
		end := timeline_x(c, e, at + bar_length)
		if xx >= LEFT {
			height := 23 if bar % major == 0 else 5
			fill(c, {xx, LANES - height, 1, l.split - LANES + height}, c.theme.rule)
			if bar % major == 0 {
				b := Box{xx + 7, LANES - 28, min(58, c.w - PAD - xx - 7), 28}
				text := fmt.tprint(bar + 1)
				if b.w >= 8 * len(text) || b.w >= measure_width(c, .Small, text) {
					label(c, b, text, c.theme.dim, .Small)
				}
			}
		}
		beats := bar_length / beat_length
		if minor == 1 && end - xx >= beats * 12 {
			for j in 1 ..< beats {
				beat := timeline_x(c, e, at + j * beat_length)
				if beat < LEFT || beat >= c.w - PAD {continue}
				fill(c, {beat, LANES, 1, l.split - LANES}, tint(c.theme.panel, c.theme.rule, 58))
				fill(c, {beat, LANES - 5, 1, 5}, c.theme.hover)
			}
		}
		if subdivide && end - xx >= 8 * (bar_length / STEP) {
			for j in 1 ..< bar_length / STEP {
				if j * STEP % beat_length == 0 {continue}
				subtick := timeline_x(c, e, at + j * STEP)
				if subtick < LEFT || subtick >= c.w - PAD {continue}
				fill(
					c,
					{subtick, LANES - 2, 1, l.split - LANES + 2},
					tint(c.theme.panel, c.theme.rule, 32),
				)
			}
		}
	}
	if inside({LEFT, LANES - 28, c.w - LEFT - PAD, l.split - LANES + 28}, c.mx, c.my) {
		tick := ruler_tick(c, e, c.mx, 1)
		a^ = {
			op    = .Ruler if c.my < LANES else .Seek,
			delta = tick,
		}
	}
	saved = clip_music_rows(c, lanes, rows, axis.limit > 0)
	for clip, i in p.clips {
		pattern_index := model.index(p.patterns, clip.pattern)
		pat := &p.patterns[pattern_index]
		track := model.index(p.tracks, clip.track)
		tick := clip.tick
		selected := g.clip_index == i
		if track < rows.first || track >= rows.end {continue}
		source := clip_audio(e, clip, pattern_index)
		origin, end: int
		if source.rate > 0 {
			d := &e.drag
			if d.moved &&
			   d.clip.audio.edge != .None &&
			   d.action.col == i &&
			   d.clip.revision == e.current.revision {
				source = audio_preview(source, d.clip.audio)
			}
			origin, end = audio_bounds(c, e, source)
			if end < LEFT || origin >= c.w - PAD {continue}
		} else {
			if tick + pat.length <= from_tick || tick >= to_tick {continue}
			origin = timeline_x(c, e, tick)
			end = timeline_x(c, e, tick + pat.length)
		}
		bx := clamp(origin + 1, LEFT, c.w - PAD - 2)
		w := max(2, min(end, c.w - PAD) - bx - 1)
		y := row_y(rows, track) + 1
		b := Box{bx, y, w, l.lane - 3}
		col := track_color(c, track)
		if clip.muted ||
		   p.tracks[track].muted ||
		   (e.current.plan != nil &&
				   !e.current.plan.source_audible[track]) {col = tint(c.theme.panel, col, 40)}
		hot := over(c, b)
		handle := source.rate == 0 && w >= 9 && f64(tick + pat.length) <= view.first + view.span
		grip := handle && hot && c.mx >= bx + w - clamp(w / 3, 4, 8)
		wave_box := Box{bx + 1, y + 21, w - 2, l.lane - 27 - clock_height}
		edge: Audio_Edge
		if selected && hot && source.rate > 0 {
			edge = audio_edge_at(c, e, wave_box, source)
			grip = edge != .None
		}
		if hot {a^ = {
				op         = .Move,
				audio_edge = edge,
				row        = track,
				col        = i,
				delta      = clip.tick,
				grip       = grip,
			}}
		if hot && c.my < y + 20 && source.rate > 0 {
			_, a.take_header = model.audio_clip(p, clip.id)
		}
		if selected {fill(c, b, c.theme.fg)}
		r := inset(b, 1) if selected && w > 3 else b
		fill(c, r, tint(c.theme.panel, col, 17 if selected || hot else 9))
		fill(c, {r.x, r.y, r.w, 18}, tint(c.theme.strip, col, 34 if selected || hot else 21))
		fill(c, {r.x, r.y, 2, 18}, col)
		margin := 8
		pair := pair_at(e, i)
		if pair != nil {
			mark := Box{b.x + 3, b.y + 1, 22, 17}
			if hot {a.blend = a.take_header && c.mx < mark.x + mark.w}
			if w >= 26 {
				fill(c, mark, c.theme.accent if hot && a.blend else c.theme.armed)
				icon(c, mark, .Crossfade, c.theme.ink if hot && a.blend else c.theme.accent)
				margin += 24
			} else {fill(c, {b.x, b.y, min(3, b.w), 18}, c.theme.accent)}
		}
		if take := take_member(e, i); take >= 0 {
			margin = take_mark(c, e, b, source, take, first, last, selected, margin)
		}
		if w > max(42, margin + 6) {
			if clip.muted && w > margin + 22 {
				icon(c, {bx + margin - 6, y + 1, 20, 20}, .Close, c.theme.dim)
				margin += 15
			}
			clip_wave_caption(
				c,
				{bx + margin, y + 1, w - margin - 5, 17},
				pat.name,
				source,
				c.theme.dim if clip.muted else tint(col, c.theme.fg, 72),
			)
		}
		if wave := e.clip_waves[pattern_index]; wave != nil {
			if clock_height > 0 {
				recording_scale(c, e, wave_box, wave, col, source, selected)
			}
			draw_clip_wave(c, e, wave, wave_box, tick, col, 2, source, defer_fades = true)
			// A lone recording has a clip header for editing. Its waveform
			// and time scale share the ruler's precise seek and loop gestures.
			if recording && hot && !grip && c.my >= y + 20 {
				a^ = {
					op    = .Ruler,
					delta = ruler_tick(c, e, c.mx, 1),
				}
			}
		} else if source.rate == 0 && w > 42 {
			pattern_marks(
				c,
				&e.marks,
				pattern_index,
				pat,
				{bx + 4, y + 22, w - 8, l.lane - 29},
				origin,
				end - origin,
				col,
			)
		}
		if source.rate > 0 {
			if pair != nil &&
			   pair.from == clip.id {draw_outgoing(c, e, wave_box, origin, end, pair, col)}
			draw_clip_fades(c, e, wave_box, source, col, selected)
			if selected && pair == nil {draw_trim_handles(c, wave_box, origin, end, edge)}
		}
		if handle && (hot || selected) {
			gx := b.x + b.w - 4
			h := min(20, b.h - 6)
			gy := b.y + (b.h - h) / 2
			fill(c, {gx - 2, gy - 2, 5, h + 4}, c.theme.bg)
			fill(c, {gx, gy, 2, h}, c.theme.accent if grip else c.theme.fg)
		}
	}
	restore_rows(c, saved)
	if len(p.tracks) == 0 {first_arrangement(c, l, a)}
	if last > first {
		fill(c, {first, LANES - 28, last - first, 2}, c.theme.accent)
		for edge in ([2]int{first, last - 1}) {
			fill(
				c,
				{edge, LANES - 28, 1, l.split - LANES + 28},
				tint(c.theme.strip, c.theme.accent, 52),
			)
			fill(c, {edge, LANES - 28, 1, 10}, c.theme.accent)
		}
	}
	draw_clip_ghost(c, e, l, clock_height, rows)
	if e.automation.open && l.bottom > l.split {automation_draw(c, e, l, a)}
	head := timeline_head(c, e)
	if head >= LEFT && head < c.w - PAD {
		hot := !c.secondary && inside({head - 5, LANES - 28, 11, l.split - LANES + 28}, c.mx, c.my)
		if hot && a.op == .Move {
			if !a.grip {a.seek = .Line}
		} else if hot {a^ = {
				op    = .Ruler if c.my < LANES || a.op == .Ruler else .Seek,
				seek  = .Line,
				delta = e.tick,
				col   = head,
			}}
		if hot || e.drag.action.op == .Seek {
			fill(
				c,
				{head - 1, LANES - 18, 3, l.split - LANES + 18},
				tint(c.theme.bg, c.theme.playhead, 42),
			)
		}
		fill(c, {head, LANES - 18, 1, l.split - LANES + 18}, c.theme.playhead)
		tri(c, head - 5, LANES - 21, head + 6, LANES - 21, head, LANES - 13, c.theme.playhead)
	}
	tempo_marks(c, e, int(view.first), to_tick, a)
	if e.drag.action.op == .TempoMap && e.drag.moved {tempo_guide(c, e, l.split, a)}
	if e.file_target.valid {draw_file_guide(c, e, l, rows)}
}

draw_file_guide :: proc(c: ^Canvas, e: ^Editor, l: Layout, rows: Row_Window) {
	if c.w <= LEFT + PAD {return}
	t := &e.file_target
	at := t.tick
	x := clamp(timeline_x(c, e, at), LEFT, c.w - PAD - 1)
	y := LANES - 28
	ink := c.theme.fg
	verb := "Snap" if t.snapped else "Place"
	if t.layer {
		if t.track.n == 0 {ink = c.theme.warn} else {
			ink, verb = c.theme.accent, "Layer"
			top := max(LANES, row_y(rows, t.row))
			end := min(l.split, row_y(rows, t.row + 1))
			if end > top {
				b := Box{SIDE, top, c.w - SIDE - PAD, end - top}
				lanes := Box{SIDE, LANES, c.w - SIDE, l.split - LANES}
				saved := clip_music_rows(c, lanes, rows)
				shade(c, {b.x - c.ox, b.y - c.oy, b.w, b.h}, ink, 42)
				outline(c, b, ink)
				fill(c, {x - 1, top, 3, b.h}, ink)
				restore_rows(c, saved)
			}
		}
	}
	// The time belongs to the ruler. Keep it clear of the pointer and
	// reserve the same width even when the bar or beat gains a digit.
	fill(c, {SIDE, y, GUTTER - 1, 28}, c.theme.focus)
	label(c, {SIDE + 11, y, 45, 28}, verb, ink, .Bold)
	bar, beat := bar_ticks(e), beat_ticks(e)
	stamp := fmt.tprintf("%03d.%02d.%04d", 1 + at / bar, 1 + at % bar / beat, at % beat)
	figures(c, {SIDE + 55, y, GUTTER - 66, 28}, stamp, c.theme.fg, .Body)

	fill(c, {x, y + 8, 1, l.bottom - y - 8}, ink)
	tri(c, x - 5, y + 2, x + 6, y + 2, x, y + 10, ink)
}

timeline_head :: proc(c: ^Canvas, e: ^Editor) -> int {
	return(
		LEFT +
		window_head(
			timeline_window(e),
			e.frame,
			model.clock(e.current.project),
			c.w - LEFT - PAD,
		) \
	)
}

// A purely vertical drag preserves the source anchor. Explicit new
// ticks put the first visible frame on that tick, just like clip.move.
@(private)
clip_ghost_bounds :: proc(c: ^Canvas, e: ^Editor, d: ^Drag) -> (int, int, model.Audio_Clip) {
	mode := d.clip.mode
	if mode == .Move || mode == .Copy || mode == .Link {
		p := e.current.project
		clip := p.clips[d.action.col]
		source := clip_audio(e, clip, model.index(p.patterns, clip.pattern))
		if source.rate > 0 {
			if clip.tick != d.value {
				source.origin_frame, source.origin_tick = source.start_frame, d.value
			}
			start, end := audio_bounds(c, e, source)
			return start, end, source
		}
	}
	return timeline_x(c, e, d.value), timeline_x(c, e, d.value + d.clip.length), {}
}

// Leave the original clip and note projection intact. Only the destination
// changes during a gesture, including an invalid resize across a held note.
draw_clip_ghost :: proc(c: ^Canvas, e: ^Editor, l: Layout, clock_height: int, rows: Row_Window) {
	d := &e.drag
	g := &d.clip
	if g.mode == .None ||
	   g.audio.edge != .None ||
	   g.mode == .Open ||
	   g.length == 0 ||
	   g.revision != e.current.revision {return}
	if !d.moved && g.mode != .Bar || d.moved && g.mode == .Bar {return}
	if d.row < rows.first || d.row >= rows.end {return}
	start, end, source := clip_ghost_bounds(c, e, d)
	if start >= c.w - PAD || end < LEFT {return}
	x := clamp(start, LEFT, c.w - PAD - 2)
	w := max(2, min(c.w - PAD, end) - x)
	b := Box{x, row_y(rows, d.row) + 1, w, l.lane - 3}
	col := c.theme.warn if g.length < g.minimum else c.theme.accent
	for edge in ([2]int{start, end - 1}) {
		if edge >= LEFT && edge < c.w - PAD {
			fill(c, {edge, LANES - 9, 1, max(0, b.y - LANES) + 9}, tint(c.theme.bg, col, 60))
		}
	}
	saved := clip_music_rows(c, {SIDE, LANES, c.w - SIDE, l.split - LANES}, rows)
	defer restore_rows(c, saved)
	shade(c, {b.x - c.ox, b.y - c.oy, b.w, b.h}, col, 64)
	outline(c, b, col)
	if w > 40 {
		fill(c, {x, b.y, w, 18}, col)
		label(c, {x + 4, b.y, w - 8, 18}, clip_verb(g.mode), c.theme.ink, .Caption)
		if g.mode == .Move || g.mode == .Copy || g.mode == .Link {
			p := e.current.project
			idx := model.index(p.patterns, p.clips[d.action.col].pattern)
			if wave := e.clip_waves[idx]; wave != nil {
				draw_clip_wave(
					c,
					e,
					wave,
					{x + 1, b.y + 21, w - 2, l.lane - 27 - clock_height},
					d.value,
					col,
					1,
					source,
				)
				return
			}
			pattern_marks(
				c,
				&e.marks,
				idx,
				&p.patterns[idx],
				{x + 4, b.y + 22, w - 8, l.lane - 29},
				start,
				end - start,
				col,
			)
		}
	}
}
