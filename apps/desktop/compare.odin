#+feature dynamic-literals
package main

import "../../src/api"
import "../../src/model"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:sync"
import s "vendor:sdl3"

// A remains the authoritative UI snapshot. B is a disposable plan built
// through the same typed command as Keep. Neither touches the history until
// the guarded transaction succeeds.
Compare :: struct {
	active, selected_b, silent:             bool,
	variant:                                ^Snapshot,
	source, target, count, uses, old_frame: int,
	old_loop:                               u64,
	old_once, was_playing:                  bool,
}

swap_action :: proc(op: Operation) -> bool {
	#partial switch op {
	case .CompareSound, .UseSound, .CancelSwap, .Play, .Stop, .Back, .SamplePage:
		return true
	}
	return false
}

can_swap :: proc(e: ^Editor) -> bool {
	g, p := &e.grid, e.current.project
	if g.clip == nil || g.pattern == nil || g.track == nil || len(p.samples) < 2 {return false}
	_, recording := model.audio_clip(p, g.clip.id)
	return !recording
}

begin_swap :: proc(e: ^Editor) {
	if edit_busy(e) {edit_refuse(e, "Wait for the edit before comparing sounds"); return}
	if record_busy(e) || e.swap.active || e.drag.action.op != .None || e.rename.active {return}
	g := &e.grid
	p := e.current.project
	if len(p.samples) < 2 {notice(e, "Import another sample to compare sounds", true); return}
	if !can_swap(e) {
		notice(e, "Choose a pattern clip to change sounds", true); return
	}
	silent := g.clip.muted || g.track.muted || !e.device || e.current.plan == nil
	if !silent && !listen_audible(e, g.track.id, p.samples[g.row].id) {
		notice(e, "This lane is outside the monitored mix", true)
		return
	}
	source, count, uses := g.row, 0, 0
	for n in g.pattern.notes {if n.sample == p.samples[g.row].id {count += 1}}
	// Importing a new sound focuses its empty row. For a silent part
	// with exactly one used sound, offer that new sound as B.
	if count == 0 && silent && len(g.pattern.notes) > 0 {
		id := g.pattern.notes[0].sample
		for n in g.pattern.notes {if n.sample == id {count += 1}}
		if count == len(g.pattern.notes) {
			source = model.index(p.samples, id)
		} else {
			count = 0
		}
	}
	for c in p.clips {if c.pattern == g.pattern.id {uses += 1}}
	if count == 0 {notice(e, "Select a sound with notes in this pattern", true); return}
	end_typing(e)
	e.typing = false
	e.menu, e.roll.menu = false, .Closed
	e.swap = {
		active      = true,
		silent      = silent,
		source      = source,
		target      = g.row,
		selected_b  = source != g.row,
		count       = count,
		uses        = uses,
		old_frame   = sync.atomic_load(&e.rt.frame),
		old_loop    = sync.atomic_load(&e.rt.loop_ticks),
		old_once    = sync.atomic_load(&e.rt.once),
		was_playing = transport_running(&e.rt),
	}
	// A muted transcript may refer to a whole backing track. Never
	// start its transport or unmute it just to choose a different sound.
	if silent {notice(e, ""); return}
	first, last := g.clip.tick, g.clip.tick + model.clip_length(p, g.clip^, g.pattern.length)
	sync.atomic_store(&e.rt.loop_ticks, u64(first) << 32 | u64(last))
	sync.atomic_store(&e.rt.once, false)
	if !e.swap.was_playing {transport_seek(&e.rt, model.frame(first, model.clock(p), RATE))}
	transport_play(&e.rt)
	notice(e, "")
}

swap_command :: proc(e: ^Editor, index: int) -> json.Object {
	context.allocator = context.temp_allocator
	samples := e.current.project.samples
	return {
		"op" = "note.replace_sample",
		"pattern" = e.grid.pattern.id,
		"source" = samples[e.swap.source].id,
		"sample" = samples[index].id,
	}
}

compare_sound :: proc(e: ^Editor, index: int) {
	state := &e.swap
	if !state.active || index < 0 || index >= len(e.current.project.samples) {return}
	if state.silent {
		if index != state.source {state.target = index}
		state.selected_b = index != state.source
		notice(e, "")
		return
	}
	if index == state.source {
		if state.selected_b {publish(&e.rt, e.current); state.selected_b = false}
	} else {
		if index != state.target {
			slot := vacant(snapshot_pool(e), e.current, state.variant)
			vm.arena_free_all(&slot.arena)
			slot.validated = {}
			context.allocator = vm.arena_allocator(&slot.arena)
			proposal := json.Object {
				"version"  = i64(1),
				"commands" = json.Array{swap_command(e, index)},
			}
			p, _, why := api.audition(
				e.root,
				e.current.project,
				e.current.revision,
				proposal,
				"desktop",
			)
			if why != "" {notice(e, why, true); return}
			listen_compare(e, slot, p, index)
			if slot.problem != "" {notice(e, slot.problem, true); return}
			// A plan owns all the data it reads. Do not retain any draft
			// strings or model pointers in the playback path.
			slot.project = nil
			slot.revision = e.current.revision
			slot.mix_row = 0
			state.variant, state.target, state.selected_b = slot, index, false
		}
		if !state.selected_b {publish(&e.rt, state.variant); state.selected_b = true}
	}
	notice(e, "")
}

end_swap :: proc(e: ^Editor, restore: bool) {
	state := e.swap
	if !state.active {return}
	e.swap = {}
	if state.silent {notice(e, ""); return}
	if restore && state.selected_b {publish(&e.rt, e.current)}
	sync.atomic_store(&e.rt.loop_ticks, state.old_loop)
	sync.atomic_store(&e.rt.once, state.old_once)
	if !state.was_playing {
		transport_pause(&e.rt)
		transport_seek(&e.rt, state.old_frame)
	}
	notice(e, "")
}

keep_swap :: proc(e: ^Editor) {
	state := e.swap
	if !state.active || !state.selected_b {return}
	raw, err := json.unparse(swap_command(e, state.target), {}, context.temp_allocator)
	if err != nil {notice(e, "Cannot encode sound change", true); return}
	end_swap(e, false)
	if !edit(e, raw) {
		if !state.silent {publish(&e.rt, e.current)}
		return
	}
	if !state.silent && edit_busy(e) {e.writes.feedback.restore_audio = true}
	on_edited(e, Swap_Result{state.target, state.count}, finish_swap)
}

@(private)
Swap_Result :: struct {
	target, count: int,
}

@(private)
finish_swap :: proc(e: ^Editor, state: Swap_Result) {
	e.grid.row = state.target
	e.first_sound = min(e.first_sound, state.target)
	if e.view == .Roll {focus_pitch(e)}
	notice(
		e,
		fmt.tprintf(
			"Changed %d notes in %s   ·   Undo to restore",
			state.count,
			e.grid.pattern.name,
		),
	)
}

swap_key :: proc(e: ^Editor, event: s.KeyboardEvent) {
	if event.mod & (s.KMOD_CTRL | s.KMOD_GUI | s.KMOD_ALT) != {} {return}
	state := e.swap
	switch event.key {
	case s.K_DOWN, s.K_UP:
		i := state.target if state.selected_b else state.source
		n := len(e.current.project.samples)
		i = (i + (1 if event.key == s.K_DOWN else n - 1)) % n
		compare_sound(e, i)
		if i < e.first_sound ||
		   i >= e.first_sound + e.sound_rows {e.first_sound = max(0, i - e.sound_rows / 2)}
	case s.K_A:
		compare_sound(e, state.source)
	case s.K_B:
		compare_sound(e, state.target)
	case s.K_SPACE, s.K_HOME:
		dispatch(e, keyboard(&e.grid, event))
	case s.K_RETURN:
		if !event.repeat {keep_swap(e)}
	case s.K_ESCAPE, s.K_S:
		if !event.repeat {end_swap(e, true)}
	}
}

compare_controls :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	st := &e.swap
	p := e.current.project
	w, h := c.w, c.h
	fill(c, {0, 0, w, h}, c.theme.strip)
	top := 0
	if h >= 115 {
		label(
			c,
			{8, 0, w - 16, 23},
			fmt.tprintf("%s  ·  %d notes  ·  %d clips", e.grid.pattern.name, st.count, st.uses),
			c.theme.dim,
			.Small,
		)
		top = 24
	}
	height := max(16, (h - top - 34) / 2)
	for i in 0 ..< 2 {
		row := st.source if i == 0 else st.target
		b := Box{4, top + i * height, w - 8, height - 2}
		line := min(b.h, 26)
		empty := i == 1 && st.target == st.source
		active := (i == 1) == st.selected_b
		col := sample_color(c, row)
		fill(
			c,
			b,
			tint(c.theme.focus, col, 14) if active else (c.theme.hover if over(c, b) && !empty else c.theme.panel),
		)
		if active {fill(c, {b.x, b.y + 4, 2, b.h - 8}, col)}
		label(
			c,
			{b.x + 10, b.y, 20, line},
			"A" if i == 0 else "B",
			c.theme.soft if empty else col,
			.Bold,
		)
		if empty {
			label(c, {b.x + 31, b.y, b.w - 38, line}, "Choose a sound", c.theme.dim, .Body)
			if b.h >=
			   48 {label(c, {b.x + 31, b.y + 23, b.w - 36, 23}, "Select in Samples", c.theme.soft, .Small)}
			continue
		}
		label(
			c,
			{b.x + 31, b.y, b.w - 38, line},
			sample_name(p.samples[row].name),
			c.theme.fg if active else c.theme.dim,
			.Body,
		)
		if b.h >
		   34 {wave(c, {b.x + 10, b.y + line, b.w - 20, b.h - line - 3}, envelope(e, row), col)}
		if over(c, b) {a^ = {
				op  = .CompareSound,
				row = row,
			}}
	}
	for i in 0 ..< 2 {
		b := Box{4 + (w - 4) / 2 * i, h - 31, (w - 12) / 2, 27}
		on := i == 0 || st.selected_b
		bg: u32 = c.theme.hover if over(c, b) && on else c.theme.focus
		if i == 1 && on {bg = c.theme.fg if over(c, b) else c.theme.accent}
		fill(c, b, bg)
		label(
			c,
			b,
			"Cancel" if i == 0 else "Keep B",
			c.theme.ink if i == 1 && on else (c.theme.fg if on else c.theme.soft),
			.Bold,
			true,
		)
		if on && over(c, b) {a^ = {
				op = .CancelSwap if i == 0 else .UseSound,
			}}
	}
}

sounding_name :: proc(e: ^Editor, row: int) -> string {
	p := e.current.project
	if e.swap.selected_b && row == e.swap.source {
		return fmt.tprintf("B · %s", sample_name(p.samples[e.swap.target].name))
	}
	return sample_name(p.samples[row].name)
}

swap_banner :: proc(c: ^Canvas, e: ^Editor, x, y: int) {
	st := &e.swap
	p := e.current.project
	i := st.target if st.selected_b else st.source
	color := sample_color(c, i)
	icon(c, {x, y, 24, 32}, .Swap if st.silent else .Loop, c.theme.accent)
	label(
		c,
		{x + 30, y, 125, 32},
		"Assign sound" if st.silent else "In context",
		c.theme.accent,
		.Bold,
	)
	label(c, {x + 136, y, 184, 32}, sample_name(p.samples[i].name), color, .Bold)
	if !st.selected_b {
		label(
			c,
			{x + 330, y, c.w - x - 344, 32},
			"Select a replacement" if st.silent else "Pick a sample to compare",
			c.theme.dim,
			.Caption,
		)
		return
	}
	merge := false
	for n in e.grid.pattern.notes {
		if n.sample == p.samples[i].id {merge = true; break}
	}
	label(
		c,
		{x + 330, y, c.w - x - 344, 32},
		"Keep B combines both lanes" if merge else "Keep B updates linked clips",
		c.theme.dim,
		.Caption,
	)
}
