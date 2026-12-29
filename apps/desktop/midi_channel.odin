package main

import "../../src/model"
import "core:fmt"
import s "vendor:sdl3"

// Keep the target by value across a refresh. This selects a track output,
// independent of MIDI input devices, the mixer strip and the selected sample.
Channel_Choice :: struct {
	track:           Mixer_Id,
	revision, value: int,
	pending_one:     bool,
	shared:          Channel_Set,
}

picker_open :: proc(e: ^Editor) -> bool {
	return(
		e.roll.form.active ||
		e.channel.track.n > 0 ||
		e.signature.open ||
		e.tempo.open ||
		e.midi.menu \
	)
}

channel_blocked :: proc(e: ^Editor) -> string {
	if e.grid.track == nil || e.grid.clip == nil || e.grid.pattern == nil {return "Select a clip"}
	if _, audio := model.audio_clip(e.current.project, e.grid.clip.id);
	   audio {return "Select a pattern clip"}
	if record_busy(e) {return "Finish recording first"}
	if edit_busy(e) {return "Saving…"}
	return ""
}

@(private)
Channel_Set :: bit_set[1 ..= 16;u16]

// Only populated parts matter for MIDI export. Compute this hint once
// at open, including muted clips but skipping audio-only placements.
@(private)
shared_channels :: proc(p: ^model.Project, track: string) -> Channel_Set {
	used, expression: Channel_Set
	notes, controllers := false, false
	for c in p.clips {
		if _, audio := model.audio_clip(p, c.id); audio {continue}
		pat := &p.patterns[model.index(p.patterns, c.pattern)]
		if len(pat.notes) == 0 {continue}
		if c.track == track {
			notes = true
			if len(pat.expression) > 0 {controllers = true}
		} else {
			n := model.export_channel(p.tracks[model.index(p.tracks, c.track)])
			used += {n}
			if len(pat.expression) > 0 {expression += {n}}
		}
	}
	if !notes {return {}}
	return used if controllers else expression
}

channel_open :: proc(e: ^Editor) {
	if e.swap.active || picker_open(e) {return}
	if why := channel_blocked(e); why != "" {notice(e, why); return}
	end_typing(e)
	browser_blur(e)
	e.roll.menu = .Closed
	t := e.grid.track
	e.channel = {
		track    = mix_id(t.id),
		revision = e.current.revision,
		value    = t.midi_channel,
		shared   = shared_channels(e.current.project, t.id),
	}
}

@(private)
channel_current :: proc(e: ^Editor) -> bool {
	return(
		e.channel.track.n != 0 &&
		e.current.revision == e.channel.revision &&
		e.grid.track != nil &&
		e.grid.track.id == listen_id(&e.channel.track) \
	)
}

@(private)
channel_apply :: proc(e: ^Editor, value: int) {
	if !model.valid_midi_channel(value) {return}
	current := channel_current(e)
	e.channel = {}
	if !current {
		notice(e, "Track changed   ·   Reopen MIDI channel", true)
		return
	}
	if why := channel_blocked(e); why != "" {notice(e, why, true); return}
	t := e.grid.track
	if value == t.midi_channel {return}
	edit(e, encode(struct {
			op, id:  string,
			channel: int,
		}{"track.midi_channel", t.id, value}))
}

channel_press :: proc(e: ^Editor, a: Action, right: bool) {
	if right || a.op != .MidiChannel {e.channel = {}; return}
	if a.delta >= 0 {channel_apply(e, a.delta)}
}

channel_key :: proc(e: ^Editor, event: s.KeyboardEvent) {
	p := &e.channel
	if event.mod & (s.KMOD_CTRL | s.KMOD_GUI | s.KMOD_ALT) != {} {return}
	digit := keyboard_digit(event.key)
	if digit >= 0 {
		if event.repeat {return}
		v := digit
		if p.pending_one {v += 10}
		p.pending_one, p.value = v == 1, v
		return
	}
	p.pending_one = false
	switch event.key {
	case s.K_ESCAPE:
		p^ = {}
	case s.K_RETURN, s.K_KP_ENTER:
		if !event.repeat {channel_apply(e, p.value)}
	case s.K_HOME, s.K_BACKSPACE:
		p.value = 0
	case s.K_END:
		p.value = 16
	case s.K_LEFT, s.K_RIGHT, s.K_UP, s.K_DOWN:
		d := 1 if event.key == s.K_RIGHT || event.key == s.K_DOWN else -1
		if event.key == s.K_UP || event.key == s.K_DOWN {d *= 4}
		p.value = clamp(p.value + d, 0, 16)
	}
}

@(private)
channel_box :: proc(c: ^Canvas) -> Box {
	return {(c.w - 344) / 2, (c.h - 312) / 2, 344, 312}
}

channel_draw :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	b, t := channel_box(c), c.theme
	shade(c, {0, 0, c.w, c.h}, t.bg, 76)
	fill(c, b, t.strip)
	outline(c, b, t.rule)
	a^ = {}
	if over(c, b) {a^ = {
			op    = .MidiChannel,
			delta = -1,
		}}
	x, y := b.x + 16, b.y + 10
	label(c, {x, y, 280, 28}, "Track MIDI channel", t.fg, .Title)
	if tool(c, {b.x + b.w - 39, y, 26, 26}, .Close) {a^ = {}}
	if !channel_current(e) {
		label(c, b, "Track changed. Reopen MIDI channel.", t.warn, .Caption, true)
		return
	}
	track := e.grid.track
	fitted_label(c, {x, y + 29, 312, 22}, track.name, t.accent, .Bold)
	label(
		c,
		{x, y + 52, 312, 18},
		"All clips on this track   ·   Export and plug-ins",
		t.dim,
		.Caption,
	)
	v := e.channel.value
	inspect := v
	for i in 0 ..= 16 {
		cell := Box{x, y + 236, 312, 30}
		title := "Default    ·    Channel 1"
		if i > 0 {
			cell = {x + (i - 1) % 4 * 79, y + 82 + (i - 1) / 4 * 37, 75, 33}
			title = fmt.tprint(i)
		}
		on, hot := i == v, over(c, cell)
		fill(c, cell, t.accent if on else t.hover if hot else t.rule)
		label(c, cell, title, t.ink if on else t.fg, .Bold, true)
		if max(1, i) in e.channel.shared {
			fill(c, {cell.x + cell.w - 9, cell.y + 5, 4, 4}, t.ink if on else t.warn)
		}
		if hot {a.delta = i; inspect = i}
	}
	valid := model.valid_midi_channel(v)
	hint := "Type 1–16    ·    Enter applies    ·    Esc cancels"
	ink := t.dim
	if !valid {
		hint, ink = fmt.tprintf("%d is outside channels 1–16", v), t.warn
	} else if max(1, inspect) in e.channel.shared {
		hint, ink = "Shared channel   ·   MIDI export would fail", t.warn
	}
	label(c, {x, y + 271, 312, 24}, hint, ink, .Caption, true)
}

// Channel and Song remain available in a short dock. Do not repurpose
// the space for another control as the channel changes from 9 to 10.
midi_inspector :: proc(c: ^Canvas, e: ^Editor, a: ^Action, name: string) {
	t, g := c.theme, &e.grid
	w, h := c.w - 18, c.h
	if w < 64 || h < 26 {return}
	why := channel_blocked(e)
	available := why == ""
	channel := Box{c.w - 77, 2, 68, 25}
	fitted_label(c, {9, 0, w - 74, 28}, name, t.fg, .Bold)
	hot := why == "" && over(c, channel)
	fill(c, channel, t.hover if hot else t.rule)
	ink := t.accent if hot else t.fg if why == "" else t.disabled
	title := "Ch —"
	if g.track != nil {title = fmt.tprintf("Ch %d", model.export_channel(g.track^))}
	label(c, {channel.x + 2, channel.y, 46, channel.h}, title, ink, .Caption, true)
	icon(c, {channel.x + 45, channel.y, 20, channel.h}, .Down, ink)
	if hot {a^ = {
			op    = .MidiChannel,
			delta = g.track.midi_channel,
		}}
	if h < 58 {return}
	frozen := freeze_selection(e)
	foot := h >= 94 && (frozen < 0 || h >= 123)
	if foot {
		hold_switch(c, e, a)
		if c.w > 170 &&
		   sound_button(c, {99, c.h - 34, c.w - 108, 26}, .Swap, "Assign", can_swap(e)) {
			a^ = {
				op = .Swap,
			}
		}
	}
	bottom := h - 40 if foot else h - 4
	song := Box{9, bottom - 26, w, 26}
	p := e.current.project
	variant := ""
	if g.row >= 0 && g.row < len(p.samples) {
		if i := model.index(p.plugin_presets, p.samples[g.row].preset);
		   i >= 0 {variant = p.plugin_presets[i].name}
	}
	if why == "" && len(g.pattern.notes) == 0 && variant == "" {why = "Add notes first"}
	if frozen >=
	   0 {freeze_inspector(c, e, a, &song, frozen, available)} else if song.y >= 53 && available {
		fitted_label(c, {9, 29, w, 22}, g.track.name, t.dim, .Caption)
	}
	if frozen < 0 && song.y >= 76 && available {
		summary := fmt.tprintf(
			"Notes %d    ·    Expression %d",
			len(g.pattern.notes),
			len(g.pattern.expression),
		)
		fitted_label(c, {9, 51, w, 22}, summary, t.dim, .Caption)
	}
	hot = why == "" && over(c, song)
	fill(c, song, t.hover if hot else t.armed if why == "" else t.rule)
	msg := "Plug-ins → Song" if w >= 114 else "Song"
	if why != "" {msg = why}
	ink = t.fg if hot else t.accent if why == "" else t.dim
	if frozen >= 0 &&
	   why == "" &&
	   variant != "" &&
	   !freeze_ready(e, frozen) &&
	   frozen not_in e.freezes.muted {
		variant = "Reprint to enable" if p.freezes[frozen].bypassed else "Reprint to export"
		ink = t.caution if !hot else t.fg
	}
	if frozen >= 0 && song.y < 57 {
		fitted_label(
			c,
			{song.x + 3, song.y, song.w - 6, song.h},
			freeze_label(e, frozen),
			ink,
			.Caption,
		)
	} else if variant != "" && why == "" {
		icon(c, {song.x + 3, song.y, 24, song.h}, .Link, ink)
		fitted_label(c, {song.x + 30, song.y, song.w - 36, song.h}, variant, ink, .Caption)
	} else {label(c, song, msg, ink, .Caption, true)}
	if hot {a^ = {
			op   = .Plugin,
			grip = true,
		}}
}
