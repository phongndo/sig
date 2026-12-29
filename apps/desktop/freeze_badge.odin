package main

import "../../src/model"

// The track name, automation stripe and M/S switches retain their origins.
// The snowflake gets a dedicated target even in a compact 44-point lane.
@(private)
freeze_badge :: proc(c: ^Canvas, e: ^Editor, a: ^Action, row, y, header: int) -> bool {
	if len(e.current.project.freezes) == 0 {return false}
	group := freeze_indexed(e).tracks[row]
	if group.count == 0 {return false}
	b := Box{SIDE + 99, y + 2 + (header / 2 - 22) / 2, 22, 22}
	hot := over(c, b)
	if hot {
		fill(c, b, c.theme.hover)
		a^ = {
			op    = .ShowFreeze,
			row   = row,
			col   = int(e.grid.epoch),
			delta = int(group.tone),
			grip  = group.count > 1,
		}
	}
	ink :=
		c.theme.accent if group.tone == .Frozen else c.theme.warn if group.tone == .Stale else c.theme.dim
	icon(c, b, .Freeze, ink)
	if group.tone == .Stale {
		fill(c, {b.x + 17, b.y + 1, 4, 4}, ink)
	}
	return true
}

@(private)
freeze_help :: proc(a: Action) -> string {
	next :: "   ·   Show in Source and cycle prints"
	one :: "   ·   Show in Source"
	#partial switch Freeze_Tone(a.delta) {
	case .Stale:
		return(
			"Reprint to export this lane" + next if a.grip else "Reprint to export this lane" + one \
		)
	case .Muted:
		return "Muted lane" + next if a.grip else "Muted lane" + one
	case .Bypassed:
		return "Bypassed print" + next if a.grip else "Bypassed print" + one
	}
	return "Frozen lanes" + next if a.grip else "Frozen lane" + one
}

// Start with the first print blocking export. After a reveal the next
// click walks the track in project order, including muted/bypassed lanes.
@(private)
freeze_target :: proc(e: ^Editor, row: int) -> int {
	p := e.current.project
	selected := freeze_selection(e)
	first, stale, after := -1, -1, -1
	for &f, i in p.freezes {
		if f.track != p.tracks[row].id {continue}
		if first < 0 {first = i}
		if i > selected && after < 0 {after = i}
		if stale < 0 &&
		   !f.bypassed &&
		   i not_in e.freezes.current &&
		   i not_in e.freezes.muted {stale = i}
	}
	if selected >= 0 && p.freezes[selected].track == p.tracks[row].id {
		if e.freeze_cursor == selected + 1 {return after if after >= 0 else first}
		if stale < 0 {return selected}
	}
	return stale if stale >= 0 else first
}

// Find the first affected placement, preferring the selected one or
// an unmuted clip. Repeated patterns only need one note scan each.
@(private)
freeze_placement :: proc(
	p: ^model.Project,
	f: ^model.Frozen_Lane,
	selected: int,
) -> (
	clip: int,
	note: ^model.Note,
) {
	clip = -1
	fallback := -1
	checked: [model.MAX_ITEMS]bool
	first: [model.MAX_ITEMS]^model.Note
	for &c, i in p.clips {
		if c.track != f.track {continue}
		if _, audio := model.audio_clip(p, c.id); audio {continue}
		j := model.index(p.patterns, c.pattern)
		if j < 0 {continue}
		if fallback < 0 || i == selected {fallback = i}
		if !checked[j] {
			checked[j] = true
			for &n in p.patterns[j].notes {
				if n.sample == f.sample &&
				   (first[j] == nil || n.tick < first[j].tick) {first[j] = &n}
			}
		}
		if first[j] == nil {continue}
		if i == selected {return i, first[j]}
		if clip < 0 ||
		   (p.clips[clip].muted && !c.muted) ||
		   p.clips[clip].muted == c.muted && c.tick < p.clips[clip].tick {
			clip, note = i, first[j]
		}
	}
	// A hand-edited document can retain a print without its notes.
	// Open a pattern on its track so Source can still bypass or thaw it.
	if clip < 0 {clip = fallback}
	return
}

@(private)
show_freeze :: proc(e: ^Editor, a: Action) {
	p, g := e.current.project, &e.grid
	if a.col != int(g.epoch) ||
	   a.row < 0 ||
	   a.row >= len(p.tracks) ||
	   e.rename.active ||
	   e.plugin.active ||
	   freeze_indexed(e).tracks[a.row].count == 0 {return}
	i := freeze_target(e, a.row)
	if i < 0 {return}
	f := &p.freezes[i]
	row := model.index(p.samples, f.sample)
	clip, note := freeze_placement(p, f, g.clip_index)
	if clip < 0 || row < 0 {
		notice(e, "No matching MIDI clip for this print", true)
		return
	}
	if g.clip != &p.clips[clip] || g.row != row {
		select_and_reveal_clip(e, clip)
		reset_selection(e)
		e.nav.piano = {}
		g.row = row
		bar := bar_ticks(e)
		tick := note.tick if note != nil else 0
		if page := tick / bar; g.page != page {g.page = page; reindex(g, p)}
		g.column = step_column(tick, g.pattern.length, bar)
		focus_pitch(e)
		// The midpoint of very wide voicings may be an empty octave.
		visible := e.visible_keys if e.visible_keys > 0 else 13
		if note != nil && (note.key < e.base || note.key >= e.base + visible) {
			e.base = clamp(note.key - visible / 2, 0, 128 - visible)
			e.roll.center = false
		}
	}
	e.freeze_cursor = i + 1
	e.nav.step_sound = -1
	rows_reveal(sequencer_dock_rows(e), row)
	reveal_panel(e, .Inspector)
}
