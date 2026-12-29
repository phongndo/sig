package main

import "core:fmt"

@(private)
plugin_can_listen :: proc(b: ^Plugin_Browser) -> bool {
	return(
		b.scope != .Solo &&
		(b.input == .Song || b.input == .Track) &&
		plugin_input_available(b, b.input) \
	)
}

@(private)
plugin_audition_track :: proc(b: ^Plugin_Browser) -> string {
	return listen_id(&b.song_track) if b.input == .Song else listen_id(&b.track)
}

@(private)
plugin_audition_lane :: proc(b: ^Plugin_Browser) -> string {
	return string(b.source[:b.source_len]) if b.input == .Song else ""
}

// Listening owns a finite stream, never a note destination or a state
// capture. The visible controls stay editable throughout the audition.
@(private)
plugin_listen_toggle :: proc(e: ^Editor) {
	b := &e.plugin
	live := monitor_view(e)
	if !live.audition {
		if live.active || !plugin_can_listen(b) || !plugin_number_done(b) {return}
		plugin_focus(e, true)
	}
	b.status = {}
	audition_toggle(e)
}

@(private)
plugin_listen_save_hint :: proc(b: ^Plugin_Browser) {
	notice(&b.status, "Stop listening before saving a preset or state.")
}

@(private)
plugin_preset_action :: proc(e: ^Editor, cmd: Plugin_Cmd, delta := 0) {
	if monitor_view(e).audition {
		if cmd == .PresetCapture {plugin_listen_save_hint(&e.plugin); return}
		if cmd == .PresetToggle {monitor_stop(e)}
	}
	preset_action(e, cmd, delta)
}

@(private)
plugin_listen_button :: proc(
	c: ^Canvas,
	a: ^Action,
	box: Box,
	live: Monitor_View,
	available: bool,
) {
	enabled := available || live.audition
	hot := enabled && over(c, box)
	t := c.theme
	fill(c, box, t.fg if hot else t.accent if enabled else t.rule)
	col := t.ink if enabled else t.disabled
	icon(c, {box.x + 6, box.y, 24, box.h}, .Stop if live.audition else .Mix, col)
	label(c, {box.x + 34, box.y, 52, box.h}, "Stop" if live.audition else "Listen", col, .Bold)
	label(c, {box.x + 82, box.y, 45, box.h}, PRIMARY + "L", col, .Small, true)
	if hot {a^ = plugin_action(.Listen)}
}

@(private)
plugin_listen_time :: proc(frames: int) -> string {
	tenths := max(0, frames) / (RATE / 10)
	return fmt.tprintf("%02d:%02d.%d", tenths / 600, tenths / 10 % 60, tenths % 10)
}

@(private)
plugin_listen_draw :: proc(c: ^Canvas, a: ^Action, panel: Box, live: Monitor_View, song: bool) {
	x, y, t := panel.x, panel.y + 499, c.theme
	button := Box{x + 16, y, 141, 32}
	hot := live.ready && over(c, button)
	col := t.disabled if !live.ready else t.caution if live.bypassed else t.fg
	fill(c, button, t.hover if hot else t.focus if live.bypassed else t.rule)
	if live.bypassed {outline(c, button, t.caution)}
	icon(c, {x + 22, y, 24, 32}, .Power, col)
	label(c, {x + 50, y, 56, 32}, "Mute" if song else "Bypass", col, .Bold)
	label(
		c,
		{x + 106, y, 45, 32},
		PRIMARY + "B",
		t.dim if live.ready else t.disabled,
		.Small,
		true,
	)
	if hot {a^ = plugin_action(.Bypass)}

	position := clamp(live.position, 0, max(0, live.frames))
	fg := t.caution if live.bypassed else t.accent
	if live.ready && live.frames > 0 {
		figures(c, {x + 172, y, 53, 20}, plugin_listen_time(position), t.fg, .Body)
		label(c, {x + 234, y, 9, 20}, "/", t.soft, .Small)
		figures(c, {x + 246, y, 53, 20}, plugin_listen_time(live.frames), t.dim, .Body)
	} else {
		label(c, {x + 172, y, 170, 20}, "Starting…", t.dim, .Body)
	}
	label(c, {x + 318, y, 54, 20}, "Esc  Stop", t.dim, .Small)
	fill(c, {x + 174, y + 26, 192, 3}, t.keyline)
	if live.frames > 0 {fill(c, {x + 174, y + 26, 192 * position / live.frames, 3}, fg)}
	fill(c, {x + 385, y, 1, 32}, t.rule)
	label(c, {x + 403, y - 3, 63, 19}, "Latency", t.dim, .Small)
	figures(c, {x + 463, y - 3, 49, 19}, fmt.tprint(live.latency), t.fg)
	label(c, {x + 519, y - 3, 53, 19}, "frames", t.dim, .Small)
	label(c, {x + 403, y + 15, 68, 19}, "Underruns", t.dim, .Small)
	figures(
		c,
		{x + 463, y + 15, 49, 19},
		fmt.tprint(live.underruns),
		t.caution if live.underruns > 0 else t.dim,
	)
}
