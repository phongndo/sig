package main

import "core:fmt"
import "core:sync"

// A full pickup counts as one bar when it alone is looped.
@(private)
bar_fraction :: proc(e: ^Editor, tick: int) -> f64 {
	b := arrangement_bar(e, tick)
	return f64(b.number - 1) + f64(tick - b.start) / f64(b.end - b.start)
}

MENU_NAMES :: [5]string{"File", "Edit", "View", "Pattern", "Tools"}
MENU_WIDTH :: [5]int{40, 42, 46, 62, 48}

// Leave the macOS top-right curvature entirely in the window surface,
// even while hovering or pressing Export.
export_box :: proc(width: int) -> Box {return utility_box(width, 0)}
utility_box :: proc(width, index: int) -> Box {
	return {width - 48 - index * 32, TITLE_HEIGHT + 2, 30, TOOLBAR - 4}
}

// Only a platform without a system menu bar uses this strip.
menu_box :: proc(c: ^Canvas, i: int) -> Box {
	widths := MENU_WIDTH
	x := 8
	for j in 0 ..< i {x += widths[j]}
	return {x, 0, widths[i], TITLE_HEIGHT - 1}
}

transport_key :: proc(i: int) -> Box {return {
		SIDE + 3 + 28 * i,
		TITLE_HEIGHT + 3,
		27,
		HEADER - TITLE_HEIGHT - 6,
	}}
tempo_box :: proc() -> Box {return {SIDE + 287, TITLE_HEIGHT + 3, 86, HEADER - TITLE_HEIGHT - 6}}

header :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	p := e.current.project
	playing := transport_running(&e.rt)
	when ODIN_OS == .Linux {
		fill(c, {0, 0, c.w, TITLE_HEIGHT}, c.theme.bg)
		fill(c, {0, TITLE_HEIGHT - 1, c.w, 1}, c.theme.rule)
		for name, i in MENU_NAMES {
			b := menu_box(c, i)
			hot := over(c, b) && !e.swap.active
			if hot || (e.menu && i == e.menu_index) {fill(c, b, c.theme.focus)}
			label(c, b, name, c.theme.fg if !e.swap.active else c.theme.soft, .Body, true)
			if hot {a^ = {
					op    = .Menu,
					delta = i,
				}}
		}
	}

	// The native traffic lights, title and the space between control banks
	// remain draggable. Sound controls are fixed regardless of project name.
	y := TITLE_HEIGHT
	h := HEADER - y
	master := c.w - 364
	if c.unified {
		chrome_set_exclusions(
			c,
			0 if e.drag.action.op != .None || picker_open(e) else HEADER,
			[]Box {
				{SIDE, 0, 172, h},
				{SIDE + 287, y, 131, h},
				{c.w - 164, 0, 150, h},
				{82, 0, SIDE - 82, h},
			},
		)
	}
	fill(c, {0, y, c.w, h}, c.theme.strip)
	fill(c, {0, HEADER - 1, c.w, 1}, c.theme.line)
	if c.unified {
		// A single native-height row. AppKit keeps the traffic lights at
		// 14 points from the top of the full-size content view.
		b := Box{84, y + 2, SIDE - 88, h - 4}
		hot := over(c, b)
		if hot || e.space.menu {fill(c, b, c.theme.hover)}
		ink := c.theme.fg if hot else c.theme.dim
		icon(c, {b.x + 2, y, 27, h}, .Workspace, ink)
		label(c, {b.x + 33, y, b.w - 57, h}, layout_title(&e.space), c.theme.fg, .Bold)
		icon(c, {b.x + b.w - 23, y, 20, h}, .Down, ink)
		if hot {a^ = {
				op = .Workspace,
			}}
		x := 784 if c.w >= 1160 else 664
		if room := master - x - 18; room >= 90 {
			label(c, {x, y, room, h}, p.name, c.theme.fg, .Bold, true)
		}
	} else {
		for height, i in ([5]int{6, 14, 18, 12, 6}) {
			fill(c, {12 + i * 4, y + (h - height) / 2, 2, height}, c.theme.accent)
		}
		label(c, {41, y, SIDE - 81, h}, p.name, c.theme.fg, .Title)
		if tool(c, {SIDE - 35, y + 2, 30, h - 4}, .Workspace, e.space.menu) {a^ = {
				op = .Workspace,
			}}
	}
	fill(c, {SIDE - 1, y + 5, 1, h - 10}, c.theme.rule)
	for glyph, i in ([6]Icon{.Back, .Play, .Stop, .Record, .Loop, .Metronome}) {
		b := transport_key(i)
		ops := [6]Operation{.Back, .Play, .Stop, .Record, .Loop, .Click}
		op := ops[i]
		on :=
			op == .Play && playing ||
			op == .Loop && !sync.atomic_load(&e.rt.once) ||
			op == .Click && click_view(&e.rt).enabled
		enabled :=
			(!e.swap.active || op == .Play || op == .Back || op == .Stop) &&
			(op != .Record || record_enabled(e))
		if over(c, b) && enabled {fill(c, b, c.theme.hover); a^ = {
				op   = op,
				grip = op == .Click,
			}}
		col: u32 =
			c.theme.soft if !enabled else c.theme.accent if on || op == .Play else c.theme.fg
		if op == .Record {
			if enabled {col = c.theme.warn}
			icon(c, b, .Recording if e.recorder.view.active else .Record, col)
		} else {icon(c, b, .Pause if op == .Play && playing else glyph, col)}
	}
	local := arrangement_bar(e, e.tick)
	signature_value := local.meter
	offset, unit := e.tick - local.start, local.beat_ticks
	bar, beat, subdivision := local.number, offset / unit + 1, (offset % unit) / STEP + 1
	fill(c, {SIDE + 174, y + 2, 106, h - 4}, c.theme.line)
	// Fixed slots avoid moving the separators at beat 10 or bar 1000.
	bar_font := Font.Title if bar < 100_000 else Font.Small
	figures(c, {SIDE + 178, y, 49, h}, fmt.tprintf("%03d", bar), c.theme.fg, bar_font)
	figures(
		c,
		{SIDE + 227, y, 46, h},
		fmt.tprintf(".%02d.%02d", beat, subdivision),
		c.theme.fg,
		.Title,
	)
	bpm := tempo_box()
	can_change := !e.swap.active && !record_busy(e)
	tempo_hot := can_change && over(c, bpm)
	if tempo_hot || e.drag.action.op == .Tempo || e.tempo.open {
		fill(c, bpm, c.theme.focus)
	}
	if tempo_hot {a^ = {
			op = .TempoMap if c.mx >= bpm.x + 52 else .Tempo,
		}}
	milli := tempo_display(e)
	figures(c, {bpm.x, y, 49, h}, fmt.tprintf("%.1f", f64(milli) / 1000), c.theme.fg, .Title)
	mapped := len(p.tempo_points) != 0
	label(
		c,
		{bpm.x + 54, y, 32, h},
		"BPM",
		c.theme.accent if mapped || e.tempo.open else c.theme.dim if tempo_hot else c.theme.soft,
		.Small,
		true,
	)
	signature := signature_box()
	hot := can_change && over(c, signature)
	if hot || e.signature.open {fill(c, signature, c.theme.focus)}
	if hot {a^ = {
			op = .Signature,
		}}
	signature_ink :=
		c.theme.accent if e.signature.open || len(p.meter_points) > 0 else c.theme.fg if hot else c.theme.dim
	label(
		c,
		signature,
		fmt.tprintf("%d/%d", signature_value.numerator, signature_value.denominator),
		signature_ink,
		.Body,
		true,
	)
	fill(c, {SIDE + 420, y + 8, 1, h - 16}, c.theme.rule)
	frame := e.frame
	ms := 1000 * frame / RATE
	if c.w >= 1160 {
		figures(
			c,
			{SIDE + 428, y, 104, h},
			fmt.tprintf(
				"%02d:%02d:%02d.%03d",
				ms / 3600000,
				(ms / 60000) % 60,
				(ms / 1000) % 60,
				ms % 1000,
			),
			c.theme.dim,
			.Body,
		)
	}
	if area := selection(&e.rt); area.last > 0 && c.w >= 1510 && !c.unified {
		label(
			c,
			{SIDE + 573, y, 144, h},
			fmt.tprintf(
				"Loop    %.2f bars",
				bar_fraction(e, area.last) - bar_fraction(e, area.first),
			),
			c.theme.accent,
			.Small,
		)
	}
	peak := e.level_ui.value
	for v, i in e.meters {
		label(
			c,
			{master, y + (h - 24) / 2 + i * 12, 14, 13},
			"L" if i == 0 else "R",
			c.theme.soft,
			.Small,
		)
		meter(c, {master + 14, y + (h - 24) / 2 + 4 + i * 12, 110, 5}, v)
	}
	level_readout(
		c,
		{master + 128, y, 60, h},
		master_db(e),
		c.theme.warn if peak >= 1 else c.theme.dim,
	)
	fill(c, {c.w - 169, y + 7, 1, h - 14}, c.theme.rule)
	if e.swap.active {
		label(
			c,
			{c.w - 165, y, 112, h},
			"Assign sound" if e.swap.silent else ("Comparing B" if e.swap.selected_b else "Original A"),
			c.theme.accent,
			.Bold,
			true,
		)
		if tool(c, {c.w - 48, y, 30, h}, .Close) {a^ = {
				op = .CancelSwap,
			}}
		return
	}
	for glyph, i in ([4]Icon{.Export, .Command, .Redo, .Undo}) {
		b := utility_box(c.w, i)
		if i >= 2 {b.x -= 12}
		on := true
		ops := [4]Operation{.Export, .Commands, .Redo, .Undo}; op := ops[i]
		switch i {
		case 0:
			on = e.job.worker == nil && len(p.clips) > 0
		case 2:
			on = history_enabled(e, true)
		case 3:
			on = history_enabled(e, false)
		}
		g := glyph
		if i == 0 && e.job.worker != nil {g = .Clock}
		when ODIN_OS != .Darwin {if i == 1 {g = .Search}}
		if tool(c, b, g, i == 1 && e.palette.active, on) {a^ = {
				op = op,
			}}
	}
	fill(c, {c.w - 87, y + 10, 1, h - 20}, c.theme.rule)
}
