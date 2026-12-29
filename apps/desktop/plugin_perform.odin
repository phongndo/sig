package main

import "core:fmt"
import "core:math"
import "core:sync"
import s "vendor:sdl3"

@(private)
plugin_counting :: proc(e: ^Editor) -> bool {
	if !e.recorder.instrument {return false}
	phase := sync.atomic_load(&e.rt.click.count.state).phase
	return phase == .Waiting || phase == .Counting || phase == .Starting
}

@(private)
plugin_live_toggle :: proc(e: ^Editor) {
	b := &e.plugin
	if b.in_mix {return}
	if !monitor_view(e).active {
		if !plugin_input_available(b, .Note) || !plugin_number_done(b) {return}
		plugin_focus(e, true)
	}
	// Stopping must still work with an invalid numeric edit in progress.
	monitor_toggle(e)
}

@(private)
plugin_octave :: proc(e: ^Editor, delta: int) {
	if !plugin_input_available(&e.plugin, .Note) {return}
	e.octave = clamp(e.octave + delta, KEY_OCTAVE_MIN, KEY_OCTAVE_MAX)
}

// While playing, note keys outrank text search, including during a slider
// drag. Key-up is global so changing focus cannot strand a held note.
@(private)
plugin_live_key :: proc(e: ^Editor, event: s.KeyboardEvent) -> bool {
	b := &e.plugin
	mod := event.mod & (s.KMOD_GUI | s.KMOD_CTRL) != {}
	if b.in_mix {
		if !mod || event.mod & (s.KMOD_SHIFT | s.KMOD_ALT) != {} {return false}
		switch event.key {
		case s.K_L:
			if !event.repeat {plugin_listen_toggle(e)}
			return true
		case s.K_B:
			if live := monitor_view(e);
			   !event.repeat && live.audition && live.ready {audition_bypass(e)}
			return true
		}
		return false
	}
	if !plugin_input_available(b, .Note) {return false}
	if mod && event.key == s.K_L && event.mod & (s.KMOD_SHIFT | s.KMOD_ALT) == {} {
		if !event.repeat {plugin_live_toggle(e)}
		return true
	}
	if b.number.active {return false}
	if mod && (event.key == s.K_UP || event.key == s.K_DOWN) {
		if !event.repeat {plugin_octave(e, 1 if event.key == s.K_UP else -1)}
		return true
	}
	live := monitor_view(e)
	if !live.active {return false}
	if event.key == s.K_BACKSPACE {
		if !event.repeat {monitor_panic(e)}
		return true
	}
	if event.key == s.K_SPACE {
		if !event.repeat && !mod && e.current != nil {
			if plugin_counting(e) {record_stop(e); return true}
			dispatch(e, {op = .Play})
			if e.current.plan == nil || e.current.plan.length == 0 {b.status = e.report}
		}
		return true
	}
	if mod || event.mod & s.KMOD_ALT != {} {return false}
	if pitch, ok := key_pitch(event.key, e.octave); ok {
		if live.ready && !event.repeat {_ = monitor_key(e, event.key, pitch, true)}
		return true
	}
	return false
}

@(private)
plugin_live_draw :: proc(
	c: ^Canvas,
	e: ^Editor,
	a: ^Action,
	panel: Box,
	live: Monitor_View,
	buttons_only := false,
) {
	b := &e.plugin
	x, y := panel.x, panel.y + 499
	button := Box{x + 16, y, 143, 32}
	enabled := e.device || live.active
	hot := enabled && over(c, button)
	bg := c.theme.hover if hot else c.theme.rule
	col := c.theme.fg if enabled else c.theme.disabled
	subtle := c.theme.dim if enabled else c.theme.disabled
	if live.active {
		bg, col, subtle = c.theme.hover if hot else c.theme.focus, c.theme.accent, c.theme.dim
	}
	fill(c, button, bg)
	icon(c, {x + 22, y, 24, 32}, .Stop if live.active else .Piano, col)
	label(c, {x + 50, y, 59, 32}, "Stop live" if live.active else "Play live", col, .Bold)
	label(c, {x + 109, y, 46, 32}, PRIMARY + "L", subtle, .Small, true)
	if hot {a^ = plugin_action(.Live)}

	range := Box{x + 169, y, 107, 32}
	fill(c, range, c.theme.bg)
	if tool(c, {range.x, y, 28, 32}, .Minus, false, e.octave > KEY_OCTAVE_MIN) {
		a^ = plugin_action(.Octave, -1)
	}
	if tool(c, {range.x + 79, y, 28, 32}, .Plus, false, e.octave < KEY_OCTAVE_MAX) {
		a^ = plugin_action(.Octave, 1)
	}
	for code, i in ([2]s.Keycode{s.K_Z, s.K_Q}) {
		pitch, ok := key_pitch(code, e.octave)
		label(
			c,
			{range.x + 28, y + 16 * i, 18, 16},
			"Z" if i == 0 else "Q",
			c.theme.dim,
			.Small,
			true,
		)
		label(
			c,
			{range.x + 46, y + 16 * i, 33, 16},
			key_name(pitch) if ok else "—",
			c.theme.fg,
			.Small,
			true,
		)
	}

	if buttons_only {return}
	x += PLUGIN_SPLIT + 16
	top := Box{x, y - 3, 288, 19}
	bottom := Box{x, y + 16, 288, 19}
	midi := "MIDI on" if e.midi.input.active else "MIDI off"
	if !enabled {
		label(c, top, "Live playback needs an audio output", c.theme.soft)
	} else if b.number.active {
		label(c, top, "Enter   Apply value     ·     Esc   Cancel", c.theme.fg)
	} else if live.active && !live.ready {
		label(c, top, "Starting instrument…", c.theme.accent, .Bold)
	} else if live.active {
		label(
			c,
			{x, top.y, 62, top.h},
			midi,
			c.theme.positive if e.midi.input.active else c.theme.dim,
			.Bold,
		)
		play := "Pause song" if transport_running(&e.rt) else "Play song"
		if plugin_counting(e) {play = "Cancel"}
		label(c, {x + 68, top.y, 109, top.h}, fmt.tprintf("Space   %s", play), c.theme.fg)
		label(c, {x + 178, top.y, 110, top.h}, "Esc   Stop live", c.theme.dim, .Caption, true)
	} else {
		label(
			c,
			top,
			fmt.tprintf("Z S X D C V G B   ·   Q 2 W 3 E R 5 T   ·   %s", midi),
			c.theme.dim,
		)
	}
	if hot && live.ready {
		label(
			c,
			bottom,
			"Backspace   Release notes     ·     Esc   Stop live",
			c.theme.dim,
			.Small,
		)
	} else if over(c, range) {
		label(
			c,
			bottom,
			PRIMARY + "↑ ↓   Shift the keyboard by an octave",
			c.theme.dim,
			.Small,
		)
	} else if live.active && live.ready {
		label(c, {x, bottom.y, 73, bottom.h}, "Plug-in delay", c.theme.soft, .Small)
		figures(c, {x + 74, bottom.y, 49, bottom.h}, fmt.tprint(live.latency), c.theme.dim)
		label(c, {x + 128, bottom.y, 43, bottom.h}, "frames", c.theme.soft, .Small)
		ink := c.theme.caution if live.underruns > 0 else c.theme.soft
		figures(c, {x + 173, bottom.y, 49, bottom.h}, fmt.tprint(live.underruns), ink)
		label(c, {x + 227, bottom.y, 61, bottom.h}, "underruns", ink, .Small)
	} else {
		label(
			c,
			bottom,
			"← →  Adjust    ·    Enter  Value    ·    Right-click  Reset",
			c.theme.soft,
			.Small,
		)
	}
}

// Every changing numeric field gets a fixed set of cells. The two
// actions stay under the same pointer while arming, writing and saving.
@(private)
plugin_take_draw :: proc(c: ^Canvas, e: ^Editor, a: ^Action, panel: Box, live: Monitor_View) {
	r := &e.recorder
	v := r.view
	x, y := panel.x + PLUGIN_SPLIT, panel.y
	track, ink := "New track", c.theme.fg
	if t := e.grid.track; t != nil {
		track = t.name
		if t.muted {ink = c.theme.warn}
	}
	icon(c, {x + 14, y + 445, 26, 28}, .Route, c.theme.dim)
	label(c, {x + 45, y + 445, 76, 28}, "Record to", c.theme.dim, .Caption)
	fitted_label(c, {x + 121, y + 445, 148, 28}, track, ink, .Bold)
	label(c, {x + 291, y + 445, 72, 28}, "Pre-fader", c.theme.soft, .Caption)
	meter(c, {x + 365, y + 457, 119, 5}, e.monitor.peak)
	held := e.monitor.reading.value
	db := 20 * math.log10(f64(held)) if held > 0 else -160.0
	level_readout(c, {x + 487, y + 445, 79, 28}, db, c.theme.fg)

	stopping := r.instrument && (!v.active || r.job != nil)
	enabled :=
		live.ready && !stopping && (r.instrument || (!record_busy(e) && e.monitor.retiring == nil))
	clock := Box{x + 317, y + 499, 109, 32}
	button := Box{x + 434, y + 499, 132, 32}
	hot := enabled && over(c, button)
	fill(c, clock, c.theme.bg)
	ms := v.frames * 1000 / RATE
	count := sync.atomic_load(&e.rt.click.count.state)
	counting := r.instrument && !stopping && count.phase == .Counting
	if counting {
		ms = (int(count.left) * 1000 + RATE - 1) / RATE
		fill(c, {clock.x + 6, clock.y + 15, 6, 2}, c.theme.accent)
	}
	figures(
		c,
		{clock.x + 10, clock.y, 77, clock.h},
		fmt.tprintf("%02d:%02d.%03d", ms / 60000, ms / 1000 % 60, ms % 1000),
		c.theme.accent if counting else c.theme.fg if r.instrument else c.theme.dim,
		.Bold,
	)

	bg := c.theme.hover if hot else c.theme.rule
	text := c.theme.fg if enabled else c.theme.disabled
	symbol := c.theme.warn if enabled else text
	key := c.theme.dim if enabled else text
	title := "Record"
	if r.instrument {
		if stopping {
			title = "Saving…"
		} else {
			title = "Cancel" if counting else "Finish" if v.ready else "Arming"
			bg, text, symbol, key =
				c.theme.fg if hot else c.theme.warn, c.theme.ink, c.theme.ink, c.theme.ink
		}
	}
	fill(c, button, bg)
	icon(c, {button.x + 5, button.y, 24, button.h}, .Stop if r.instrument else .Record, symbol)
	label(c, {button.x + 31, button.y, 58, button.h}, title, text, .Bold)
	label(c, {button.x + 88, button.y, 42, button.h}, PRIMARY + "R", key, .Small, true)
	if hot {a^ = plugin_action(.Record)}
}

@(private)
plugin_record_control :: proc(cmd: Plugin_Cmd) -> bool {
	#partial switch cmd {
	case .Live, .Record, .Octave, .Param, .Slider, .Number, .Default:
		return true
	}
	return false
}
