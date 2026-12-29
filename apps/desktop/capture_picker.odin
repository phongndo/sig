package main

import pref "../../src/preferences"
import "core:fmt"

CAPTURE_ROWS :: 5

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
		label(c, {x + 20, y + 106, w - 40, 28}, msg, c.theme.dim, .Body, true)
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
	   "" {label(c, {x, y + 183, w, 24}, p.problem, c.theme.warn, .Small)} else if selected < 0 {
		label(
			c,
			{x, y + 183, w, 24},
			fmt.tprintf("Unavailable    %s", string(p.draft.source.name[:p.draft.source.size])),
			c.theme.warn,
			.Small,
		)
	} else {label(
			c,
			{x, y + 183, w, 24},
			"Scanning lists devices. Only Record opens an input.",
			c.theme.dim,
			.Small,
		)}
	label(c, {x, y + 214, 157, 30}, "Channels", c.theme.fg, .Bold)
	settings_segments(
		c,
		e,
		{x + 164, y + 214, w - 164, 30},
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
	label(c, {x, y + 247, w, 24}, info, c.theme.dim, .Small)
	fill(c, {x, y + 276, w, 1}, c.theme.rule)
	label(c, {x, y + 285, 157, 30}, "Count-in", c.theme.fg, .Bold)
	settings_segments(
		c,
		e,
		{x + 164, y + 285, w - 164, 30},
		a,
		.CaptureCountIn,
		[]string{"Off", "1 bar", "2 bars"},
		e.settings.draft.recording_count_in_bars,
	)
	label(
		c,
		{x, y + 319, w, 24},
		"Hear clicks before recording. If playback is running, recording starts immediately.",
		c.theme.dim,
		.Small,
	)
	fill(c, {x, y + 352, w, 1}, c.theme.rule)
	label(c, {x, y + 362, 157, 40}, "Recording offset", c.theme.fg, .Bold)
	capture_offset_draw(c, e, {x + 164, y + 362, w - 164, 40}, a)
	label(
		c,
		{x, y + 407, w, 24},
		"Negative moves the next take earlier. Click the value to reset.",
		c.theme.dim,
		.Small,
	)
}

// Keep a stable target for every step, including at either limit.
@(private)
capture_offset_draw :: proc(c: ^Canvas, e: ^Editor, b: Box, a: ^Action) {
	n := e.settings.draft.recording_offset_frames
	ms :: RATE / 1000
	limit :: pref.MAX_RECORDING_OFFSET
	width := (b.w - 144) / 6
	labels := [6]string{"−10 ms", "−1 ms", "−1 fr", "+1 fr", "+1 ms", "+10 ms"}
	for step, i in ([6]int{-10 * ms, -ms, -1, 1, ms, 10 * ms}) {
		x := b.x + i * width if i < 3 else b.x + b.w - (6 - i) * width
		btn := Box{x + 1, b.y + 4, width - 2, 32}
		target := clamp(n + step, -limit, limit)
		hot := target != n && over(c, btn)
		if hot {a^ = settings_option(.CaptureOffset, target)}
		bg := c.theme.focus if hot else c.theme.rule
		fill(c, btn, c.theme.armed if hot && c.pressed else bg)
		label(c, btn, labels[i], c.theme.fg if target != n else c.theme.disabled, .Small, true)
	}
	v := Box{b.x + 3 * width + 3, b.y, b.w - 6 * width - 6, b.h}
	hot := over(c, v)
	if hot {a^ = settings_option(.CaptureOffset, 0)}
	fill(c, v, c.theme.focus if hot else c.theme.bg)
	frames := fmt.tprintf("%+d", n) if n != 0 else "0"
	millis := fmt.tprintf("%+.3f", f64(n) / ms) if n != 0 else "0.000"
	figures(c, {v.x + 4, v.y, 72, 22}, frames, c.theme.fg, .Bold)
	label(c, {v.x + 82, v.y, 55, 22}, "frames", c.theme.dim, .Small)
	figures(c, {v.x + 4, v.y + 20, 72, 18}, millis, c.theme.dim)
	label(c, {v.x + 82, v.y + 20, 40, 18}, "ms", c.theme.dim, .Small)
	settings_indicator(c, e, b, .CaptureOffset)
}
