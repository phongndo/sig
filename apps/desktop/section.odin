package main

import "../../src/model"
import "core:fmt"
import "core:sync"
import s "vendor:sdl3"

// Editor selection is in ticks. One atomic read gives the audio thread a
// coherent pair even when the tempo and plan are also changing.
Section :: struct {
	first, last: int,
}

selection :: proc "contextless" (rt: ^Playback) -> Section {
	value := sync.atomic_load(&rt.loop_ticks)
	return {int(value >> 32), int(value & 0xffff_ffff)}
}

clear_section :: proc(rt: ^Playback) {
	sync.atomic_store(&rt.loop_ticks, 0)
}

song_end :: proc(p: ^model.Project) -> int {
	end := 0
	for clip in p.clips {
		if i := model.index(p.patterns, clip.pattern);
		   i >= 0 {end = max(end, clip.tick + model.clip_length(p, clip, p.patterns[i].length))}
	}
	return end
}

select_section :: proc(e: ^Editor, first, last: int) -> bool {
	if first < 0 || last <= first || last > song_end(e.current.project) {
		notice(e, "Select a section inside the arrangement", true)
		return false
	}
	sync.atomic_store(&e.rt.loop_ticks, u64(first) << 32 | u64(last))
	sync.atomic_store(&e.rt.once, false)
	transport_seek(&e.rt, model.frame(first, model.clock(e.current.project), RATE))
	notice(e, "")
	return true
}

repeat_range :: proc(e: ^Editor) {
	cut := selection(&e.rt)
	if cut.last <= cut.first {return}
	edit_after(e, encode(struct {
			op:                           string,
			start_tick, end_tick, copies: int,
		} {
			"arrangement.repeat",
			cut.first,
			cut.last,
			1,
		}), Repeat_Result{cut, len(e.current.project.clips)}, repeat_done)
}

@(private)
Repeat_Result :: struct {
	cut:   Section,
	count: int,
}

@(private)
repeat_done :: proc(e: ^Editor, result: Repeat_Result) {
	cut, count := result.cut, result.count
	if selection(&e.rt) != cut {return}
	// Select the corresponding clip in the copy if one was active.
	next := count
	span := cut.last - cut.first
	if e.grid.clip != nil {
		for clip, i in e.current.project.clips[count:] {
			if clip.track == e.grid.clip.track &&
			   clip.pattern == e.grid.clip.pattern &&
			   clip.tick == e.grid.clip.tick + span {
				next = count + i
				break
			}
		}
	}
	select_clip(e, next)
	select_section(e, cut.last, cut.last + span)
	first, last := visible_ticks(timeline_window(e))
	if cut.last < first || cut.last + span > last {
		timeline_reveal(e, cut.last)
	}
	notice(
		e,
		fmt.tprintf(
			"Repeated %d clips   ·   Patterns linked   ·   Unlink to edit one instance",
			len(e.current.project.clips) - count,
		),
	)
}

ruler_tick :: proc(c: ^Canvas, e: ^Editor, x, step: int) -> int {
	w := max(1, c.w - LEFT - PAD)
	raw := time_at(timeline_window(e), x - LEFT, w)
	return min(nearest_grid(arrangement_meters(e), raw, step), model.MAX_TICK)
}

ruler_press :: proc(c: ^Canvas, e: ^Editor, d: ^Drag, mod: s.Keymod) {
	d.col = arrangement_step(e, true)
	if mod & s.KMOD_SHIFT != {} {d.col = arrangement_step(e, false)}
	if mod & s.KMOD_ALT != {} {d.col = STEP}
	if mod & s.KMOD_SHIFT != {} && mod & s.KMOD_ALT != {} {d.col = 1}
	d.row = song_end(e.current.project)
	d.initial = min(ruler_tick(c, e, c.mx, d.col), d.row)
	d.value = d.initial
}

display_section :: proc(e: ^Editor) -> Section {
	d := &e.drag
	if d.action.op == .Ruler && d.moved {
		return {min(d.initial, d.value), max(d.initial, d.value)}
	}
	return selection(&e.rt)
}

range_toolbar :: proc(c: ^Canvas, e: ^Editor, x, room: int, a: ^Action) {
	at := x
	for title, i in ([3]string{"Repeat area", "Export area", "Clear"}) {
		op := [3]Operation{.RepeatArea, .ExportArea, .ClearArea}
		glyph := [3]Icon{.Repeat, .Export, .Close}
		if room < 318 {
			if room < (i + 1) * 31 - 1 {return}
			if tool(c, {x + i * 31, HEADER + 2, 30, 28}, glyph[i]) {a^ = {
					op = op[i],
				}}
			continue
		}
		w := 118 if i < 2 else 82
		b := Box{at, HEADER + 3, w, 28}
		if over(c, b) {fill(c, b, c.theme.hover); a^ = {
				op = op[i],
			}}
		icon(c, {at + 3, b.y, 24, 28}, glyph[i], c.theme.accent if i == 0 else c.theme.dim)
		text_col: u32 = c.theme.fg if i == 0 else c.theme.dim
		label(c, {at + 31, b.y, b.w - 33, 28}, title, text_col, .Caption)
		at += w
	}
	if room >= 318 + 132 {
		area := display_section(e)
		title := section_duration(e, area)
		label(c, {at + 16, HEADER + 3, 116, 28}, title, c.theme.accent, .Caption)
	}
}

// Count whole placed bars even if their durations differ. For an off-grid
// range crossing a change there is no single unit, so retain exact ticks.
section_duration :: proc(e: ^Editor, area: Section) -> string {
	ticks := area.last - area.first
	m := arrangement_meters(e)
	b := model.bar_at(m, area.first)
	end := model.bar_at(m, area.last)
	if area.first == b.start && area.last == end.start {
		n := end.number - b.number
		return "1 bar" if n == 1 else fmt.tprintf("%d bars", n)
	}
	if model.meter_index(m, area.first) == model.meter_index(m, area.last - 1) {
		bar := model.bar_ticks(b.meter)
		if ticks % bar == 0 {
			return "1 bar" if ticks == bar else fmt.tprintf("%d bars", ticks / bar)
		}
		if ticks % b.beat_ticks == 0 {
			return(
				"1 beat" if ticks == b.beat_ticks else fmt.tprintf("%d beats", ticks / b.beat_ticks) \
			)
		}
	}
	return fmt.tprintf("%d ticks", ticks)
}
