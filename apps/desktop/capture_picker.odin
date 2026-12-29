package main

import "core:fmt"

CAPTURE_ROWS :: 7

capture_settings :: proc(e: ^Editor) {
	st := &e.settings
	if !st.active {
		old := st.page
		st.page = .Recording
		settings_open(e)
		if !st.active {st.page = old}
	} else {settings_action(e, settings_option(.Page, int(Settings_Page.Recording)))}
}

@(private)
capture_dirty :: proc(p: ^Capture_Picker) -> bool {
	return(
		p.draft.channel != p.choice.channel ||
		!capture_same_input(&p.draft.source, &p.choice.source) \
	)
}

@(private)
capture_scroll_choice :: proc(p: ^Capture_Picker) {
	i := capture_index(&p.draft.source, p.list)
	p.first = max(0, i - CAPTURE_ROWS + 1)
}

@(private)
capture_pick :: proc(st: ^Settings_State, row: int) {
	p := &st.capture
	if row == 0 {p.draft.source = {}; return}
	if row < 1 || row > len(p.list) {return}
	item := &p.list[row - 1]
	if capture_index(item, p.list) != row {
		settings_report(st, "Input identity is ambiguous. Choose another device.", true)
		return
	}
	p.draft.source = item^
}

@(private)
capture_rows :: proc(e: ^Editor, b: Box) -> List_Rows {
	p := &e.settings.capture
	return {
		{b.x + 1, b.y + 36, b.w - 2, CAPTURE_ROWS * 28},
		28,
		len(p.list) + 1,
		&p.first,
		&e.settings.devices,
	}
}

@(private)
capture_draw :: proc(c: ^Canvas, e: ^Editor, b: Box, a: ^Action) {
	p := &e.settings.capture
	x, y, w := b.x, b.y, b.w
	label(c, {x, y, 300, 27}, "Recording input", c.theme.fg, .Bold)
	list := Box{x, y + 35, w, CAPTURE_ROWS * 28 + 2}
	fill(c, list, c.theme.bg)
	selected := capture_index(&p.draft.source, p.list)
	r := capture_rows(e, b)
	rows := rows_begin(c, r)
	for i in rows.first ..< rows.end {
		text, suffix := "System default", "Follows system"
		if i > 0 {
			item := &p.list[i - 1]
			text = string(item.name[:item.size])
			suffix = "Current default" if item.system else fmt.tprintf("Device %d", i)
		}
		settings_device_pick(
			c,
			{x + 1, rows.y + 28 * (i - rows.first), rows.w, 28},
			a,
			settings_option(.CaptureDevice, i),
			text,
			suffix,
			selected == i,
		)
	}
	rows_end(c, r, rows)
	if len(p.list) == 0 {
		msg := "Scan to choose a specific microphone or interface."
		if p.scan !=
		   nil {msg = "Looking for audio inputs…"} else if p.scanned {msg = "No inputs listed. Check the connection and scan again."}
		label(c, {x + 20, y + 127, w - 40, 28}, msg, c.theme.dim, .Body, true)
	}
	settings_rescan(
		c,
		e,
		b,
		a,
		p.first,
		len(p.list) + 1,
		CAPTURE_ROWS,
		p.scan == nil,
		"Scanning" if p.scan != nil else ("Rescan" if p.scanned else "Scan"),
	)
	outline(c, list, c.theme.rule)
	settings_indicator(c, e, list, .CaptureDevice)
	if p.problem !=
	   "" {label(c, {x, y + 239, w, 24}, p.problem, c.theme.warn, .Small)} else if selected < 0 {
		label(
			c,
			{x, y + 239, w, 24},
			fmt.tprintf("Unavailable    %s", string(p.draft.source.name[:p.draft.source.size])),
			c.theme.warn,
			.Small,
		)
	} else {label(
			c,
			{x, y + 239, w, 24},
			"Scanning lists devices. Only Record opens an input.",
			c.theme.dim,
			.Small,
		)}
	label(c, {x, y + 285, 157, 30}, "Channels", c.theme.fg, .Bold)
	settings_segments(
		c,
		e,
		{x + 164, y + 285, w - 164, 30},
		a,
		.CaptureChannel,
		[]string{"Stereo  1 + 2", "Mono  1", "Mono  2"},
		int(p.draft.channel),
	)
	info := "Record the first pair. A single input feeds both sides."
	switch p.draft.channel {
	case .Stereo:
	case .Mono_1:
		info = "Record only input 1 (left) as a mono WAV."
	case .Mono_2:
		info = "Record only input 2 (right) as a mono WAV. Requires two input channels."
	}
	label(c, {x, y + 322, w, 28}, info, c.theme.dim, .Small)
	fill(c, {x, y + 369, w, 1}, c.theme.rule)
	label(
		c,
		{x, y + 385, w, 28},
		"These choices apply to the next take and reset when you quit Sig.",
		c.theme.dim,
		.Small,
	)
}
