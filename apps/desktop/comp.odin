package main

import "../../src/model"
import "core:fmt"

// Clip indices are valid only on the current snapshot. A comp cuts out
// the sides and appends them, keeping the middle pieces in the same slots.
// The group carries no strings or pointers across an edit or publication.
Take_Group :: struct {
	indices:         [32]u16,
	count, revision: int,
	serial:          u64,
}
#assert(model.MAX_CLIPS <= max(u16))

@(private)
take_member :: proc(e: ^Editor, clip: int) -> int {
	if e.takes.count > 0 && e.current != nil && e.takes.revision == e.current.revision {
		for index, i in e.takes.indices[:e.takes.count] {
			if clip == int(index) {return i}
		}
	}
	return -1
}

@(private)
clear_takes :: proc(e: ^Editor) {
	e.takes.count = 0
	e.takes.serial += 1
}

@(private)
toggle_take :: proc(e: ^Editor, index: int) {
	p, g := e.current.project, &e.takes
	if index < 0 || index >= len(p.clips) {return}
	if _, ok := model.audio_clip(p, p.clips[index].id); !ok {return}
	if g.revision != e.current.revision {clear_takes(e)}
	selected := e.grid.clip_index
	if i := take_member(e, index); i >= 0 {
		g.count -= 1
		for j in i ..< g.count {g.indices[j] = g.indices[j + 1]}
		if selected == index && g.count > 0 {selected = int(g.indices[0])}
	} else {
		if g.count == len(g.indices) {notice(e, "Choose up to 32 takes", true); return}
		next := g^
		if next.count == 0 {
			next.revision = e.current.revision
			// Start with the current recording, even when it was selected
			// without a modifier. Never add unselected overlapping clips.
			if selected != index && e.grid.clip != nil {
				if _, ok := model.audio_clip(p, e.grid.clip.id); ok {
					next.indices[0], next.count = u16(selected), 1
				}
			}
			if next.count == 0 {selected = index}
		}
		for row in next.indices[:next.count] {
			if p.clips[row].track == p.clips[index].track {
				notice(e, "Choose only one recording per track", true)
				return
			}
		}
		next.indices[next.count] = u16(index)
		next.count += 1
		g^ = next
	}
	g.serial += 1
	if selected != e.grid.clip_index {select_clip(e, selected)} else {reset_selection(e)}
	notice(e, "")
}

@(private)
Take_Status :: enum {
	Ready,
	Blended,
	PairMismatch,
	Current,
	NeedTake,
	NeedRange,
	Short,
	Limit,
	Busy,
	Stale,
}

@(private)
take_status :: proc(e: ^Editor, cut: Section) -> Take_Status {
	g := &e.takes
	if e.current == nil || g.revision != e.current.revision {return .Stale}
	if edit_busy(e) || record_busy(e) {return .Busy}
	if g.count == 0 {return .Stale}
	if g.count < 2 {return .NeedTake}
	if cut.last <= cut.first {return .NeedRange}
	if take_member(e, e.grid.clip_index) < 0 {return .Stale}
	p := e.current.project
	extra, changed := 0, false
	for index in g.indices[:g.count] {
		if int(index) >= len(p.clips) {return .Stale}
		if b := pair_at(e, int(index)); b != nil {
			if g.count != 2 ||
			   pair_at(e, int(g.indices[0])) != pair_at(e, int(g.indices[1])) ||
			   b.start_tick != cut.first ||
			   b.end_tick != cut.last {return .PairMismatch}
			return .Blended
		}
		clip := p.clips[index]
		a, ok := model.audio_clip(p, clip.id)
		if !ok {return .Stale}
		first := model.source_at_tick(a, model.clock(p), cut.first)
		last := model.source_at_tick(a, model.clock(p), cut.last)
		if first < a.start_frame || last > a.end_frame || first >= last {return .Short}
		extra += int(first > a.start_frame) + int(last < a.end_frame)
		if clip.muted == (int(index) == e.grid.clip_index) {changed = true}
	}
	if extra > model.MAX_CLIPS - len(p.clips) {return .Limit}
	if extra == 0 && !changed {return .Current}
	return .Ready
}

@(private)
take_hint :: proc(e: ^Editor, fade := false) -> string {
	cut := display_section(e)
	status := take_status(e, cut)
	if fade && (status == .Ready || status == .Current || status == .Blended) {
		if _, why := fade_choice(e, cut, status); why != "" {return why}
		return "Use selected take with a 5 ms crossfade at each end   ·   Both clips stay unmuted"
	}
	switch status {
	case .Blended:
		return(
			"Crossfades in use   ·   Enter   Replace with a hard cut on the chosen take   ·   Esc   Clear group" \
		)
	case .PairMismatch:
		return(
			"Click the crossed ramps to select the exact pair and range   ·   Use a hard cut before recutting" \
		)
	case .Ready:
		return(
			"Click to choose   ·   Enter   Use take in range   ·   Shift-click   Edit group   ·   Esc   Clear group" \
		)
	case .Current:
		return(
			"Take in use   ·   Click another take and press Enter to switch   ·   Esc   Clear group" \
		)
	case .NeedTake:
		return "Shift-click a recording header on another track   ·   Esc   Clear group"
	case .NeedRange:
		return(
			"Drag the ruler with Cmd / Ctrl for bars or Shift for beats   ·   Esc   Clear group" \
		)
	case .Short:
		return(
			"Takes must cover the range   ·   Shorten it or Shift-click to remove a take   ·   Esc   Clear group" \
		)
	case .Limit:
		return "Not enough room for these cuts   ·   The arrangement can hold 2,048 clips"
	case .Busy:
		return "Finish recording or saving before switching takes"
	case .Stale:
		return "Project changed   ·   Select the recordings again"
	}
	return ""
}

@(private)
use_take :: proc(e: ^Editor, fade: bool) {
	cut := selection(&e.rt)
	status := take_status(e, cut)
	if status != .Ready && status != .Blended && !(fade && status == .Current) {
		notice(e, take_hint(e), status == .Stale || status == .Limit)
		if status == .Stale {clear_takes(e)}
		return
	}
	from: string
	ms: Maybe(int)
	if fade {
		why: string
		from, why = fade_choice(e, cut, status)
		if why != "" {notice(e, why); return}
		ms = TAKE_FADE
	}
	p := e.current.project
	ids: [32]string
	for index, i in e.takes.indices[:e.takes.count] {ids[i] = p.clips[index].id}
	edit_after(e, encode(struct {
			op, id:               string,
			ids:                  []string,
			start_tick, end_tick: int,
			from_take:            string `json:",omitempty"`,
			crossfade_ms:         Maybe(int) `json:",omitempty"`,
		} {
			"clip.comp",
			p.clips[e.grid.clip_index].id,
			ids[:e.takes.count],
			cut.first,
			cut.last,
			from,
			ms,
		}), Take_Result{e.takes, cut}, comp_done)
}

@(private)
Take_Result :: struct {
	group: Take_Group,
	cut:   Section,
}

@(private)
comp_done :: proc(e: ^Editor, result: Take_Result) {
	// present clears the group even for same-revision external reloads.
	// Only restore this edit's selection if the user hasn't dismissed it.
	if e.current.revision != result.group.revision + 1 ||
	   result.group.serial != e.takes.serial ||
	   selection(&e.rt) != result.cut {return}
	e.takes = result.group
	e.takes.revision = e.current.revision
}

@(private)
take_focus :: proc(e: ^Editor) -> bool {
	return(
		e.takes.count > 0 &&
		e.space.focus == .Arrangement &&
		e.space.geometry.visible[.Arrangement] \
	)
}

// Keep the width fixed as the current take and coverage change. At narrow
// widths the check is still an independent target next to the area tools.
@(private)
take_button :: proc(c: ^Canvas, e: ^Editor, x, room: int, a: ^Action) -> int {
	if room < 30 || e.takes.count == 0 {return 0}
	status := take_status(e, display_section(e))
	pair := e.takes.count == 2
	wide := room >= (274 if pair else 206)
	width := 104 if wide else 30
	b := Box{x, HEADER + 3, width, 26}
	hot := over(c, b)
	if hot {a^ = {
			op = .UseTake,
		}}
	bg, fg := c.theme.rule, c.theme.dim
	text := "Use take"
	if status == .Ready || status == .Blended {
		text = fmt.tprintf("Use take %d", take_member(e, e.grid.clip_index) + 1)
		if status == .Blended {text = "Hard cut"}
		bg, fg = c.theme.fg if hot else c.theme.accent, c.theme.ink
		if status == .Blended && !hot {bg, fg = c.theme.rule, c.theme.fg}
	} else if status == .Current {
		bg, fg = c.theme.armed, c.theme.accent
		text = "In use"
	} else if status == .NeedRange || status == .NeedTake {
		text = "1 take" if e.takes.count == 1 else fmt.tprintf("%d takes", e.takes.count)
	} else if status == .Short || status == .Limit {
		text = "Too short" if status == .Short else "Clip limit"
		fg = c.theme.warn
	}
	fill(c, b, bg)
	icon(c, {x + 2, b.y, 26, b.h}, .Check, fg)
	if wide {label(c, {x + 30, b.y, width - 32, b.h}, text, fg, .Bold)}
	used := width + 6
	if pair && room - used >= 30 {
		fw := 66 if room - used >= 164 else 30
		fade_button(c, e, {x + used, b.y, fw, b.h}, status, a)
		used += fw + 6
	}
	return min(room, used)
}

// Keep the waveform readable. The ruler's cuts carry through the take
// bodies; only the checked take gets the bright line across that passage.
@(private)
take_mark :: proc(
	c: ^Canvas,
	e: ^Editor,
	b: Box,
	source: model.Audio_Clip,
	take, first, last: int,
	chosen: bool,
	margin: int,
) -> int {
	tone := c.theme.accent
	cut := display_section(e)
	if cut.last > cut.first {
		tempo := model.clock(e.current.project)
		if model.source_at_tick(source, tempo, cut.first) < source.start_frame ||
		   model.source_at_tick(source, tempo, cut.last) > source.end_frame {
			tone = c.theme.warn
		}
	}
	x, end := max(first, b.x + 1), min(last, b.x + b.w - 1)
	if end > x && b.h > 23 {
		fill(c, {x, b.y + 19, end - x, b.h - 20}, tint(c.theme.panel, tone, 30 if chosen else 12))
		fill(c, {x, b.y + 19, end - x, 2}, tone if chosen else tint(c.theme.panel, tone, 49))
	}
	if b.w < margin + 20 {
		fill(c, {b.x, b.y, min(3, b.w), 18}, tone)
		return margin
	}
	chip := Box{b.x + margin - 4, b.y + 2, 20, 15}
	fill(c, chip, tone if chosen else c.theme.bg)
	if chosen {
		icon(c, chip, .Check, c.theme.ink)
	} else {
		label(c, chip, fmt.tprint(take + 1), tone, .Small, true)
	}
	return margin + 24
}
