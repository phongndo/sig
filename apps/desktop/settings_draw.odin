package main

import pref "../../src/preferences"
import ws "../../src/workspace"
import "core:fmt"
import "core:strings"

// One keyboard focus, one outer boundary, identical geometry in every section.
// Device names are clipped inside their row. Changes to a readout or to device
// count cannot move a pointer target.
SETTINGS_WIDTH :: 866
SETTINGS_HEIGHT :: 554
SETTINGS_RAIL :: 202

settings_bounds :: proc(c: ^Canvas) -> Box {return {
		(c.w - SETTINGS_WIDTH) / 2,
		(c.h - SETTINGS_HEIGHT) / 2,
		SETTINGS_WIDTH,
		SETTINGS_HEIGHT,
	}}
settings_area :: proc(c: ^Canvas) -> Box {
	b := settings_bounds(c)
	return {b.x + SETTINGS_RAIL + 24, b.y + 56, b.w - SETTINGS_RAIL - 48, b.h - 118}
}

settings_indicator :: proc(c: ^Canvas, e: ^Editor, b: Box, cmd: Settings_Cmd, slot := 0) {
	if e.settings.focus != (Settings_Field{cmd, slot}) {return}
	outline(c, {b.x - 3, b.y - 3, b.w + 6, b.h + 6}, c.theme.accent)
}

settings_button :: proc(
	c: ^Canvas,
	e: ^Editor,
	b: Box,
	caption: string,
	a: ^Action,
	choice: Action,
	enabled := true,
	primary := false,
) {
	hot := enabled && over(c, b)
	if hot {a^ = choice}
	bg := c.theme.focus if hot else c.theme.rule
	fg := c.theme.fg if enabled else c.theme.disabled
	if primary && enabled {bg = c.theme.fg if hot else c.theme.accent; fg = c.theme.ink}
	if hot && c.pressed {bg = c.theme.armed; fg = c.theme.fg}
	fill(c, b, bg)
	label(c, b, caption, fg, .Bold, true)
	settings_indicator(c, e, b, Settings_Cmd(choice.row), choice.delta)
}

draw_settings :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	a^ = {}
	st := &e.settings
	panel := settings_bounds(c)
	b := settings_area(c)
	x, y, w, h := panel.x, panel.y, panel.w, panel.h
	r := x + SETTINGS_RAIL
	end := y + h
	shade(c, {0, 0, c.w, c.h}, c.theme.line, 150)
	fill(c, panel, c.theme.strip)
	fill(c, {x, y, SETTINGS_RAIL, h}, c.theme.bg)
	fill(c, {r, y, 1, h}, c.theme.rule)
	label(c, {x + 19, y, 165, 52}, "Settings", c.theme.fg, .Title)
	search := Box{x + 12, y + 54, SETTINGS_RAIL - 24, 30}
	fill(c, search, c.theme.panel)
	outline(
		c,
		search,
		c.theme.accent if st.search_focus else (c.theme.keyline if over(c, search) else c.theme.rule),
	)
	icon(c, {search.x + 4, search.y, 24, search.h}, .Search, c.theme.dim)
	if over(c, search) {a^ = settings_option(.Search)}
	if st.query_n == 0 {
		label(c, {search.x + 31, search.y, 140, search.h}, "Find a setting", c.theme.soft)
	} else {
		label(
			c,
			{search.x + 31, search.y, search.w - 56, search.h},
			string(st.query[max(0, st.query_n - 17):st.query_n]),
			c.theme.fg,
		)
		if tool(
			c,
			{search.x + search.w - 25, search.y + 2, 24, 26},
			.Close,
		) {a^ = settings_option(.Clear)}
	}
	found := 0
	for page in Settings_Page {
		group := SETTING_GROUPS[page]
		row := Box{x + 1, y + 100 + int(page) * 36, SETTINGS_RAIL - 1, 36}
		active := st.page == page
		hot := over(c, row)
		match := settings_page_matches(st, page)
		if match {found += 1}
		if hot {a^ = settings_option(.Page, int(page))}
		ink := c.theme.fg if match || hot else c.theme.disabled
		if hot || active {fill(c, row, c.theme.focus if hot else c.theme.rule)}
		if active {fill(c, {row.x, row.y, 2, row.h}, c.theme.accent)}
		icon(
			c,
			{x + 16, row.y, 24, row.h},
			group.icon,
			c.theme.accent if active else (c.theme.dim if match else c.theme.disabled),
		)
		label(c, {x + 48, row.y, 133, row.h}, group.label, ink, .Bold if active else .Body)
	}
	if found ==
	   0 {label(c, {x + 18, y + 397, 168, 25}, "No matching section", c.theme.soft, .Small)}
	if st.query_n > 0 &&
	   found >
		   0 {label(c, {x + 18, y + 397, 168, 25}, fmt.tprintf("%d matching section%s", found, "" if found == 1 else "s"), c.theme.dim, .Small)}
	settings_help(c, st, x + 19, end)

	label(c, {b.x, y, 280, 52}, SETTING_GROUPS[st.page].label, c.theme.fg, .Title)
	if tool(c, {x + w - 43, y + 11, 29, 29}, .Close) {a^ = settings_option(.Cancel)}
	switch st.page {
	case .Audio:
		settings_audio(c, e, b, a)
	case .MIDI:
		settings_midi(c, e, b, a)
	case .Recording:
		capture_draw(c, e, b, a)
	case .Editing:
		settings_editing(c, e, b, a)
	case .Shortcuts:
		draw_shortcuts(c, e, b, a)
	case .Appearance:
		settings_appearance(c, e, b, a)
	case .Workspace:
		settings_workspace(c, e, b, a)
	case .Locations:
		settings_locations(c, e, b, a)
	}
	fill(c, {r + 1, end - 56, w - SETTINGS_RAIL - 1, 1}, c.theme.rule)
	dirty := settings_dirty(e)
	if st.page != .Shortcuts {
		reset := Box{b.x, end - 42, 100, 28}
		if over(c, reset) {a^ = settings_option(.Reset)}
		label(c, reset, "Reset section", c.theme.fg if over(c, reset) else c.theme.dim, .Body)
		settings_indicator(c, e, reset, .Reset)
	}
	if st.report_n > 0 {
		settings_feedback(c, st, {b.x + 112, end - 50, b.w - 304, 44})
	} else if dirty {
		label(c, {b.x + 112, end - 48, 280, 40}, "Unsaved changes", c.theme.dim, .Small)
	} else if st.page == .Shortcuts {
		label(
			c,
			{b.x, end - 48, 322, 40},
			"Shortcut changes save immediately",
			c.theme.dim,
			.Small,
		)
	}
	if dirty {
		settings_button(
			c,
			e,
			{b.x + b.w - 180, end - 43, 82, 30},
			"Cancel",
			a,
			settings_option(.Cancel),
		)
		settings_button(
			c,
			e,
			{b.x + b.w - 88, end - 43, 88, 30},
			"Apply",
			a,
			settings_option(.Apply),
			true,
			true,
		)
	} else {settings_button(
			c,
			e,
			{b.x + b.w - 88, end - 43, 88, 30},
			"Done",
			a,
			settings_option(.Cancel),
		)}
	outline(c, panel, c.theme.keyline)
}

settings_help :: proc(c: ^Canvas, st: ^Settings_State, x, end: int) {
	keys := [3]string{"Tab", "↑ ↓", "← →"}
	labels := [3]string{"Next section", "Select control", "Adjust value"}
	if st.page ==
	   .Shortcuts {keys[2] = "Enter"; labels[1] = "Select command"; labels[2] = "Change shortcut"}
	for name, i in keys {
		y := end - 91 + 24 * i
		label(c, {x, y, 37, 23}, name, c.theme.dim, .Small)
		label(c, {x + 41, y, 130, 23}, labels[i], c.theme.soft, .Small)
	}
}

// Reports get two lines of their own. Changing the message must not
// move or replace the control under the pointer.
settings_feedback :: proc(c: ^Canvas, st: ^Settings_State, b: Box) {
	msg := string(st.report[:st.report_n])
	ink := c.theme.warn if st.failed else c.theme.positive
	if measure_width(c, .Small, msg) <= b.w {
		label(c, b, msg, ink, .Small)
		return
	}
	at := len(msg) / 2
	for at > 0 && msg[at] != ' ' {at -= 1}
	if at == 0 {label(c, b, msg, ink, .Small); return}
	label(c, {b.x, b.y, b.w, b.h / 2}, msg[:at], ink, .Small)
	label(c, {b.x, b.y + b.h / 2, b.w, b.h / 2}, strings.trim_space(msg[at:]), ink, .Small)
}

EDITING_ROW :: 90

settings_slider :: proc(c: ^Canvas, cmd: Settings_Cmd) -> Box {
	b := settings_area(c)
	return {b.x + 250, b.y + (353 if cmd == .Preview else EDITING_ROW), b.w - 328, 30}
}

settings_slider_value :: proc(c: ^Canvas, cmd: Settings_Cmd) -> int {
	b := settings_slider(c, cmd)
	n := clamp(c.mx - b.x, 0, b.w - 1)
	scale := 60 if cmd == .Preview else 126
	return (n * scale + (b.w - 1) / 2) / (b.w - 1) + (-60 if cmd == .Preview else 1)
}

draw_settings_slider :: proc(c: ^Canvas, e: ^Editor, a: ^Action, cmd: Settings_Cmd, value: int) {
	b := settings_slider(c, cmd)
	hot := over(c, {b.x - 5, b.y, b.w + 10, b.h})
	if hot {a^ = settings_option(cmd, settings_slider_value(c, cmd))}
	scale := 60 if cmd == .Preview else 126
	amount := value + 60 if cmd == .Preview else value - 1
	mid := b.y + b.h / 2
	k := (amount * (b.w - 1) + scale / 2) / scale
	fill(c, {b.x, mid - 1, b.w, 3}, c.theme.keyline)
	fill(c, {b.x, mid - 1, k, 3}, c.theme.accent)
	fill(c, {b.x + k - 2, mid - 7, 5, 15}, c.theme.accent if hot else c.theme.fg)
	figures(c, {b.x + b.w + 4, b.y, 44, b.h}, fmt.tprintf("%d", value), c.theme.fg, .Bold)
	settings_indicator(c, e, {b.x - 5, b.y, b.w + 10, b.h}, cmd)
	if cmd == .Preview {label(c, {b.x + b.w + 54, b.y, 24, b.h}, "dB", c.theme.dim, .Caption)}
}

settings_press :: proc(c: ^Canvas, e: ^Editor, a: Action, right: bool) {
	if !right && !e.shortcuts.panel.binding && rows_press(c, settings_rows(e, settings_area(c))) {
		if e.settings.page == .Shortcuts {e.shortcuts.panel.browsing = true}
		return
	}
	e.settings.focus = {}
	if a.op == .SettingsAction &&
	   (Settings_Cmd(a.row) == .Velocity || Settings_Cmd(a.row) == .Preview) {
		cmd := Settings_Cmd(a.row)
		if right {settings_action(e, settings_option(cmd, -6 if cmd == .Preview else 108)); return}
		d := &e.settings.draft
		e.drag = {
			action  = a,
			initial = d.preview_gain_db if cmd == .Preview else d.new_velocity,
			x       = c.mx,
			y       = c.my,
		}
	}
	if !right {settings_action(e, a)}
}

settings_motion :: proc(c: ^Canvas, e: ^Editor) {
	if rows_motion(c, settings_rows(e, settings_area(c))) {return}
	if e.drag.action.op == .SettingsAction {
		cmd := Settings_Cmd(e.drag.action.row)
		settings_set_value(e, cmd, settings_slider_value(c, cmd))
	}
}

settings_set_value :: proc(e: ^Editor, cmd: Settings_Cmd, n: int) {
	if cmd == .Preview {e.settings.draft.preview_gain_db = clamp(n, -60, 0)}
	if cmd == .Velocity {e.settings.draft.new_velocity = clamp(n, 1, 127)}
}

settings_device_pick :: proc(
	c: ^Canvas,
	b: Box,
	a: ^Action,
	action: Action,
	title, suffix: string,
	selected: bool,
) {
	hot := over(c, b)
	if hot {a^ = action}
	if selected || hot {fill(c, b, c.theme.focus if hot else c.theme.rule)}
	if selected {icon(c, {b.x + 4, b.y, 25, b.h}, .Check, c.theme.accent)}
	label(
		c,
		{b.x + 32, b.y, b.w - 164, b.h},
		title,
		c.theme.fg if hot || selected else c.theme.dim,
	)
	label(c, {b.x + b.w - 125, b.y, 114, b.h}, suffix, c.theme.soft, .Small, true)
}

settings_rescan :: proc(
	c: ^Canvas,
	e: ^Editor,
	b: Box,
	a: ^Action,
	first, count, rows: int,
	enabled := true,
	caption := "Refresh",
) {
	right := b.x + b.w
	if count > rows {
		label(
			c,
			{right - 212, b.y, 70, 28},
			fmt.tprintf("%d–%d / %d", first + 1, min(first + rows, count), count),
			c.theme.soft,
			.Small,
			true,
		)
		if tool(
			c,
			{right - 140, b.y, 26, 28},
			.Left,
			false,
			first > 0,
		) {a^ = settings_option(.Previous)}
		if tool(
			c,
			{right - 114, b.y, 26, 28},
			.Right,
			false,
			first + rows < count,
		) {a^ = settings_option(.Next)}
	}
	settings_button(c, e, {right - 76, b.y, 76, 27}, caption, a, settings_option(.Rescan), enabled)
}

settings_segments :: proc(
	c: ^Canvas,
	e: ^Editor,
	b: Box,
	a: ^Action,
	cmd: Settings_Cmd,
	labels: []string,
	active: int,
) {
	periods := AUDIO_PERIODS
	for name, i in labels {
		start := b.x + i * b.w / len(labels)
		r := Box{start, b.y, b.x + (i + 1) * b.w / len(labels) - start - 1, b.h}
		hot := over(c, r)
		if hot {a^ = settings_option(cmd, periods[i] if cmd == .Frames else i)}
		chosen := active == i
		fill(c, r, c.theme.focus if hot else (c.theme.armed if chosen else c.theme.bg))
		if chosen {fill(c, {r.x, r.y + r.h - 2, r.w, 2}, c.theme.accent)}
		label(c, r, name, c.theme.fg if chosen || hot else c.theme.dim, .Body, true)
	}
	settings_indicator(c, e, b, cmd)
}

settings_audio :: proc(c: ^Canvas, e: ^Editor, b: Box, a: ^Action) {
	st := &e.settings
	d := &e.outputs
	x, y, w := b.x, b.y, b.w
	count := max(1, d.count) + 1
	label(c, {x, y, 348, 27}, "Output device", c.theme.fg, .Bold)
	list := Box{x, y + 35, w, OUTPUT_ROWS * 28 + 2}
	fill(c, list, c.theme.bg)
	name := pref.get(&st.draft, "audio_output")
	r := settings_list(e, b, .Audio)
	rows := rows_begin(c, r)
	for i in rows.first ..< rows.end {
		idx := i - 1
		text := audio_name(e, idx)
		active := name == text
		if idx == 0 {active = name == ""} else if idx < 0 {active = name == AUDIO_OFFLINE}
		suffix := ""
		if idx > 0 && d.list[idx - 1].system {suffix = "System output"}
		if idx < 0 {suffix = "Edit offline"}
		if d.stream != nil && idx == d.selected {suffix = "Connected"}
		settings_device_pick(
			c,
			{x + 1, rows.y + 28 * (i - rows.first), rows.w, 28},
			a,
			settings_option(.Output, idx),
			text,
			suffix,
			active,
		)
	}
	rows_end(c, r, rows)
	settings_rescan(c, e, b, a, st.first_output, count, OUTPUT_ROWS)
	outline(c, list, c.theme.rule)
	settings_indicator(c, e, list, .Output)
	if name != "" && name != AUDIO_OFFLINE && output_match(d, name) < 0 {
		label(c, {x, y + 152, w, 22}, fmt.tprintf("Unavailable    %s", name), c.theme.warn, .Small)
	}
	label(c, {x, y + 181, 225, 29}, "Engine block", c.theme.fg, .Bold)
	choice, _ := settings_choice(e, .Frames)
	settings_segments(
		c,
		e,
		{x + 250, y + 181, w - 250, 29},
		a,
		.Frames,
		[]string{"64", "128", "256", "512", "1024"},
		choice,
	)
	label(
		c,
		{x, y + 212, w, 28},
		"Frames per block at 48 kHz. The device can use a different buffer size.",
		c.theme.dim,
		.Small,
	)
	fill(c, {x, y + 254, w, 1}, c.theme.rule)
	label(c, {x, y + 262, 109, 26}, "Running on", c.theme.dim, .Small)
	label(
		c,
		{x + 111, y + 262, w - 111, 26},
		fmt.tprintf("%s   /   %s", audio_backend(e), audio_current(e)),
		c.theme.fg,
	)
	label(c, {x, y + 288, 108, 26}, "Device buffer", c.theme.dim, .Small)
	if d.stream != nil && d.actual_rate > 0 && d.actual_frames > 0 {
		figures(
			c,
			{x + 106, y + 288, 42, 26},
			fmt.tprintf("%d", d.actual_frames),
			c.theme.fg,
			.Body,
		)
		label(c, {x + 155, y + 288, 58, 26}, "frames", c.theme.dim, .Small)
		figures(
			c,
			{x + 215, y + 288, 54, 26},
			fmt.tprintf("%.2f", 1000.0 * f64(d.actual_frames) / f64(d.actual_rate)),
			c.theme.fg,
			.Body,
		)
		label(c, {x + 277, y + 288, 55, 26}, "ms", c.theme.dim, .Small)
		figures(
			c,
			{x + 302, y + 288, 65, 26},
			fmt.tprintf("%.1f", f64(d.actual_rate) / 1000.0),
			c.theme.fg,
			.Body,
		)
		label(c, {x + 375, y + 288, 50, 26}, "kHz", c.theme.dim, .Small)
		// Compare durations, not frame counts across different sample rates.
		// Keep the applied block visible while the user edits the draft above.
		label(c, {x + 424, y + 288, 56, 26}, "Engine", c.theme.dim, .Small)
		figures(
			c,
			{x + 478, y + 288, 54, 26},
			fmt.tprintf("%.2f", 1000.0 * f64(d.frames) / RATE),
			c.theme.fg,
			.Body,
		)
		label(c, {x + 540, y + 288, w - 540, 26}, "ms", c.theme.dim, .Small)
	} else {label(c, {x + 111, y + 288, w - 111, 26}, "No live output", c.theme.soft)}
	fill(c, {x, y + 330, w, 1}, c.theme.rule)
	label(c, {x, y + 353, 231, 30}, "Preview level", c.theme.fg, .Bold)
	draw_settings_slider(c, e, a, .Preview, st.draft.preview_gain_db)
	label(
		c,
		{x, y + 387, w, 24},
		"For sample and plug-in auditions. The project mix and exports stay unchanged.",
		c.theme.dim,
		.Small,
	)
	if transport_running(
		&e.rt,
	) {label(c, {x, y + 412, w, 24}, "Press Space to pause before changing the output or engine block.", c.theme.accent, .Small)}
}

settings_midi :: proc(c: ^Canvas, e: ^Editor, b: Box, a: ^Action) {
	st := &e.settings
	d := &e.midi
	x, y, w := b.x, b.y, b.w
	label(c, {x, y, 290, 28}, "Input port", c.theme.fg, .Bold)
	name := pref.get(&st.draft, "midi_input")
	list := Box{x, y + 35, w, MIDI_ROWS * 28 + 2}
	fill(c, list, c.theme.bg)
	r := settings_list(e, b, .MIDI)
	rows := rows_begin(c, r)
	for i in rows.first ..< rows.end {
		idx := i - 1
		menu := "Off"
		info := ""
		if idx >= 0 {menu = d.devices[idx].name; info = d.devices[idx].backend}
		if idx >= 0 && idx == d.selected && d.input.active {info = "Connected"}
		settings_device_pick(
			c,
			{x + 1, rows.y + 28 * (i - rows.first), rows.w, 28},
			a,
			settings_option(.Input, idx),
			menu,
			info,
			name == menu if idx >= 0 else name == "",
		)
	}
	rows_end(c, r, rows)
	settings_rescan(c, e, b, a, st.first_midi, len(d.devices) + 1, MIDI_ROWS, !d.input.active)
	if len(d.devices) == 0 {
		label(c, {x, list.y + 73, w, 27}, "No MIDI inputs found", c.theme.fg, .Bold, true)
		label(
			c,
			{x, list.y + 102, w, 25},
			"Connect a controller, then choose Refresh.",
			c.theme.dim,
			.Body,
			true,
		)
	}
	outline(c, list, c.theme.rule)
	settings_indicator(c, e, list, .Input)
	label(c, {x, y + 249, 140, 24}, "Remembered input", c.theme.dim, .Small)
	label(c, {x + 153, y + 249, w - 154, 24}, name if name != "" else "None", c.theme.fg)
	label(
		c,
		{x, y + 279, w, 23},
		"The selected sound responds to note velocity and sustain. Use Keep take to save a performance.",
		c.theme.dim,
		.Small,
	)
	if d.input.active {label(c, {x, y + 304, w, 23}, "Disconnect the current port to refresh the list.", c.theme.dim, .Small)}
	fill(c, {x, y + 337, w, 1}, c.theme.rule)
	label(c, {x, y + 355, 423, 26}, "All notes off", c.theme.fg, .Bold)
	label(
		c,
		{x, y + 382, 425, 26},
		"Release sustained or stuck controller notes immediately.",
		c.theme.dim,
		.Small,
	)
	settings_button(
		c,
		e,
		{x + w - 134, y + 363, 134, 30},
		"Release notes",
		a,
		settings_option(.Panic),
		e.rt.controller != nil && d.input.active,
	)
}

settings_switch :: proc(
	c: ^Canvas,
	e: ^Editor,
	b: Box,
	a: ^Action,
	cmd: Settings_Cmd,
	text, description: string,
	on: bool,
) {
	hot := over(c, b)
	if hot {a^ = settings_option(cmd)}
	label(c, {b.x, b.y, b.w - 90, 28}, text, c.theme.fg, .Bold)
	label(c, {b.x, b.y + 30, b.w - 42, 25}, description, c.theme.dim, .Small)
	check := Box{b.x + b.w - 22, b.y + 3, 20, 20}
	settings_indicator(c, e, check, cmd)
	fill(c, check, c.theme.accent if on else c.theme.bg)
	if on {icon(c, check, .Check, c.theme.ink)} else {outline(c, check, c.theme.fg if hot else c.theme.keyline)}
}

settings_editing :: proc(c: ^Canvas, e: ^Editor, b: Box, a: ^Action) {
	st := &e.settings
	d := &st.draft
	x, y, w := b.x, b.y, b.w
	label(c, {x, y, 244, 29}, "Clip snap", c.theme.fg, .Bold)
	active, _ := settings_choice(e, .Snap)
	settings_segments(
		c,
		e,
		{x + 250, y, w - 250, 29},
		a,
		.Snap,
		[]string{"Bar", "Beat", "1/16", "Off"},
		active,
	)
	label(
		c,
		{x, y + 33, w, 24},
		"Set the drag interval for clips in the arrangement.",
		c.theme.dim,
		.Small,
	)
	for i in 1 ..< 5 {fill(c, {x, y + i * EDITING_ROW - 18, w, 1}, c.theme.rule)}
	label(c, {x, y + EDITING_ROW, 225, 30}, "New note velocity", c.theme.fg, .Bold)
	draw_settings_slider(c, e, a, .Velocity, d.new_velocity)
	label(
		c,
		{x, y + EDITING_ROW + 34, w, 23},
		"For notes drawn in the sequencer and piano roll. MIDI performances retain their dynamics.",
		c.theme.dim,
		.Small,
	)
	settings_switch(
		c,
		e,
		{x, y + 2 * EDITING_ROW, w, 62},
		a,
		.Guides,
		"Piano roll guides",
		"Show ghost notes from other sounds when opening a project.",
		d.show_guides,
	)
	settings_switch(
		c,
		e,
		{x, y + 3 * EDITING_ROW, w, 62},
		a,
		.Follow,
		"Follow playhead",
		"Move to the next page when playback reaches the edge of the arrangement.",
		d.follow_playhead,
	)
	y += 4 * EDITING_ROW
	label(c, {x, y, 244, 29}, "Mouse wheel glide", c.theme.fg, .Bold)
	settings_segments(
		c,
		e,
		{x + 250, y, w - 250, 29},
		a,
		.WheelGlide,
		[]string{"Normal", "Short", "Off"},
		int(d.wheel_glide),
	)
	label(
		c,
		{x, y + 33, w, 24},
		"Short settles faster between tracks. Off moves instantly. Trackpad momentum stays the same.",
		c.theme.dim,
		.Small,
	)
}

settings_appearance :: proc(c: ^Canvas, e: ^Editor, b: Box, a: ^Action) {
	x, y, w := b.x, b.y, b.w
	label(c, {x, y, w, 28}, "Color scheme", c.theme.fg, .Bold)
	for i in 0 ..< pref.THEME_COUNT {
		p := pref.theme_preset(i)
		r := Box{x, y + 38 + 55 * i, w, 49}
		hot := over(c, r)
		selected := p == e.settings.theme
		if hot {a^ = settings_option(.Theme, i)}
		fill(c, r, c.theme.focus if hot else (c.theme.rule if selected else c.theme.panel))
		if selected {icon(c, {r.x + 7, r.y, 23, r.h}, .Check, c.theme.accent)}
		label(c, {r.x + 39, r.y, 134, r.h}, pref.theme_name(i), c.theme.fg)
		fill(c, {r.x + 183, r.y + 8, 179, 33}, p.bg)
		fill(c, {r.x + 190, r.y + 13, 41, 23}, p.rule)
		for row in 0 ..< 3 {
			fill(c, {r.x + 236, r.y + 13 + row * 8, 119, 7}, tint(p.bg, p.tracks[row], 22))
			fill(c, {r.x + 245 + row * 13, r.y + 15 + row * 8, 28 + row * 6, 3}, p.tracks[row])
		}
		fill(c, {r.x + 303, r.y + 11, 1, 27}, p.playhead)
		for color, j in ([7]u32{p.bg, p.strip, p.keyline, p.soft, p.fg, p.accent, p.playhead}) {
			fill(c, {x + w - 210 + j * 28, r.y + 12, 24, 25}, color)
		}
	}
	settings_indicator(c, e, {x, y + 38, w, 55 * pref.THEME_COUNT - 6}, .Theme)
	fill(c, {x, y + 334, w, 1}, c.theme.rule)
	label(c, {x, y + 352, 400, 26}, "Custom colors", c.theme.fg, .Bold)
	label(
		c,
		{x, y + 380, w, 25},
		"Edit each color, including tracks, meters and the playhead.",
		c.theme.dim,
		.Small,
	)
	settings_button(
		c,
		e,
		{x + w - 148, y + 357, 148, 31},
		"Edit colors…",
		a,
		settings_option(.Custom),
	)
}

settings_workspace :: proc(c: ^Canvas, e: ^Editor, b: Box, a: ^Action) {
	icons := PANEL_ICONS
	st := &e.settings
	x, y, w := b.x, b.y, b.w
	label(c, {x, y, w, 28}, "Workspace preset", c.theme.fg, .Bold)
	for preset in ws.Preset {
		tree := ws.preset(preset)
		r := Box {
			x + (int(preset) % 2) * (w / 2 + 5),
			y + 40 + (int(preset) / 2) * 131,
			w / 2 - 5,
			121,
		}
		hot := over(c, r)
		if hot {a^ = settings_option(.Layout, int(preset))}
		selected :=
			st.workspace == preset if st.layout_changed else layout_title(&e.space) == ws.preset_name(preset)
		fill(c, r, c.theme.focus if hot else c.theme.bg)
		outline(c, r, c.theme.accent if selected else c.theme.rule)
		g := ws.arrange(&tree, {r.x + 14, r.y + 11, r.w - 28, 73}, {}, 3)
		for &group in g.groups[:g.group_count] {
			rect := box_from_rect(group.rect)
			fill(c, rect, c.theme.rule)
			if rect.w >= 22 && rect.h >= 20 {icon(c, rect, icons[group.active], c.theme.dim)}
		}
		label(c, {r.x + 15, r.y + 86, 156, 32}, ws.preset_name(preset), c.theme.fg, .Bold)
		if selected {icon(c, {r.x + r.w - 35, r.y + 86, 21, 32}, .Check, c.theme.accent)}
	}
	settings_indicator(c, e, {x, y + 40, w, 252}, .Layout)
	fill(c, {x, y + 325, w, 1}, c.theme.rule)
	label(c, {x, y + 341, w, 28}, "My workspaces", c.theme.fg, .Bold)
	label(
		c,
		{x, y + 371, 452, 25},
		"Drag a tab into another panel or to a panel edge to split it.",
		c.theme.dim,
		.Small,
	)
	label(
		c,
		{x, y + 396, 452, 25},
		"Save the layout under a name to switch back to it later.",
		c.theme.dim,
		.Small,
	)
	settings_button(
		c,
		e,
		{x + w - 136, y + 354, 136, 32},
		"Manage…",
		a,
		settings_option(.Manage),
	)
}

// Keep the start and file name visible even with deeply nested UTF-8 paths.
short_setting_path :: proc(path: string) -> string {
	if len(path) <= 69 {return path}
	left, right := 26, len(path) - 40
	for left > 0 && path[left] & 0xc0 == 0x80 {left -= 1}
	for right < len(path) && path[right] & 0xc0 == 0x80 {right += 1}
	return fmt.tprintf("%s…%s", path[:left], path[right:])
}

settings_locations :: proc(c: ^Canvas, e: ^Editor, b: Box, a: ^Action) {
	x, w := b.x, b.w
	for i in 0 ..< 2 {
		y := b.y + 158 * i
		key := "sample_library" if i == 0 else "plugin_folder"
		value := pref.get(&e.settings.draft, key)
		override := "SIG_SAMPLE_LIBRARY" if i == 0 else "SIG_PLUGIN_DIR"
		loc := &e.settings.locations[i]
		label(
			c,
			{x, y, 245, 26},
			"Sample library" if i == 0 else "Plug-in folder",
			c.theme.fg,
			.Bold,
		)
		if loc.override {
			label(
				c,
				{x + 250, y, w - 250, 26},
				fmt.tprintf("Set by %s", override),
				c.theme.caution,
				.Small,
			)
		} else {
			if value != "" &&
			   tool(c, {x + w - 151, y - 2, 30, 30}, .Undo) {a^ = settings_option(.DefaultPath, i)}
			settings_button(
				c,
				e,
				{x + w - 114, y - 2, 114, 30},
				"Choose…",
				a,
				settings_option(.Folder, i),
			)
		}
		display := value
		if loc.override || display == "" {display = string(loc.display[:loc.n])}
		fill(c, {x, y + 40, w, 38}, c.theme.bg)
		icon(c, {x + 5, y + 40, 32, 38}, .Folder, c.theme.dim)
		label(c, {x + 44, y + 40, w - 53, 38}, short_setting_path(display), c.theme.fg)
		if i == 0 {
			label(
				c,
				{x, y + 88, w, 23},
				"Browse WAVs across all projects. Sounds used in a project are copied into its assets.",
				c.theme.dim,
				.Small,
			)
			label(
				c,
				{x, y + 114, w, 23},
				"Changing the folder leaves the original files in place.",
				c.theme.dim,
				.Small,
			)
		} else {
			label(
				c,
				{x, y + 88, w, 23},
				"Include this folder when you refresh the local plug-in list.",
				c.theme.dim,
				.Small,
			)
			label(
				c,
				{x, y + 114, w, 23},
				"Listing files does not run plug-in code. Only open plug-ins you trust.",
				c.theme.dim,
				.Small,
			)
		}
		fill(c, {x, y + 146, w, 1}, c.theme.rule)
	}
	y := b.y + 320
	label(c, {x, y, 162, 29}, "On launch", c.theme.fg, .Bold)
	chosen, _ := settings_choice(e, .Launch)
	settings_segments(
		c,
		e,
		{x + 164, y, w - 164, 29},
		a,
		.Launch,
		[]string{"Last project", "Sketchpad", "Demo"},
		chosen,
	)
	caption := [3]string {
		"Resume the last project. Open Sketchpad if it is unavailable.",
		"Reopen your personal Sketchpad in Music/Sig.",
		"Reopen the Afterglow example in Music/Sig.",
	}
	fitted_label(
		c,
		{x, y + 34, w, 22},
		caption[clamp(chosen, 0, len(caption) - 1)],
		c.theme.dim,
		.Small,
	)
	label(c, {x, y + 70, 112, 24}, "Settings file", c.theme.dim, .Small)
	fitted_label(
		c,
		{x + 114, y + 70, w - 114, 24},
		short_setting_path(e.settings.path),
		c.theme.fg,
		.Small,
	)
}
