package main

import pref "../../src/preferences"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

starter_bounds :: proc(c: ^Canvas, st: ^Starter) -> Box {
	w, h := 574, 274
	if st.mode == .Browse || st.mode == .Recent {h = 470}
	if st.mode == .Recording {h = 214}
	return {(c.w - w) / 2, (c.h - h) / 2, w, h}
}

@(private)
starter_hit :: proc(a: ^Action, op: Starter_Op, row := 0) {
	a^ = {
		op    = .StarterAction,
		row   = int(op),
		delta = row,
	}
}

@(private)
starter_field :: proc(c: ^Canvas, st: ^Starter, b: Box, a: ^Action) {
	t := c.theme
	fill(c, b, t.bg)
	fill(c, {b.x, b.y + b.h - 1, b.w, 1}, t.accent)
	search := st.mode == .Browse || st.mode == .Recent
	x := b.x + 10
	if search {
		icon(c, {b.x + 4, b.y, 28, b.h}, .Search, t.soft)
		x += 23
	}
	text := rename_text(&st.entry)
	width := b.x + b.w - 38 - x
	if text == "" {
		label(
			c,
			{x + 6, b.y, width - 6, b.h},
			"Search projects and folders" if st.mode == .Recent else ("Filter templates" if search else "Template name"),
			t.soft,
		)
	} else {
		if tool(c, {b.x + b.w - 31, b.y + 3, 28, b.h - 6}, .Close, false) {starter_hit(a, .Clear)}
	}
	// The field is bounded to 128 bytes. Trim at rune boundaries and keep
	// the insertion end visible when a long path is pasted.
	for len(text) > 0 && measure_width(c, .Body, text) > width {
		_, n := utf8.decode_rune_in_string(text)
		text = text[n:]
	}
	used := measure_width(c, .Body, text)
	if st.entry.selected {
		fill(c, {x - 2, b.y + 7, used + 4, b.h - 14}, t.armed)
	} else {
		fill(c, {x + used + 1, b.y + 9, 1, b.h - 18}, t.accent)
	}
	label(c, {x, b.y, width, b.h}, text, t.fg)
}

@(private)
starter_button :: proc(
	c: ^Canvas,
	a: ^Action,
	b: Box,
	op: Starter_Op,
	title: string,
	enabled := true,
	primary := false,
) {
	t := c.theme
	hot := enabled && over(c, b)
	bg := t.hover if hot else t.rule
	ink := t.fg if enabled else t.disabled
	if primary && enabled {bg = t.fg if hot else t.accent; ink = t.ink}
	if hot {
		starter_hit(a, op)
		if c.pressed {bg = t.armed; ink = t.fg}
	}
	fill(c, b, bg)
	label(c, b, title, ink, .Bold, true)
}

@(private)
starter_list :: proc(c: ^Canvas, b: Box, st: ^Starter, a: ^Action) {
	t := c.theme
	x, y := b.x + 16, b.y + 94
	names := [4]string{"Tempo", "Tracks", "Sounds", "Effects"}
	recent := st.mode == .Recent
	label(c, {x + 10, y, 208, 26}, "Project" if recent else "Template", t.soft, .Small)
	if recent {
		label(c, {x + 242, y, b.w - 286, 26}, "Folder", t.soft, .Small)
	} else {
		for name, i in names {label(c, {x + 242 + 72 * i, y, 72, 26}, name, t.soft, .Small, true)}
	}
	y += 26
	fill(c, {x, y - 1, b.w - 32, 1}, t.rule)
	if st.job != nil && st.job.task == .Catalog {
		label(
			c,
			{x, y, b.w - 32, STARTER_ROWS * 32},
			"Reading recent projects…" if recent else "Reading templates…",
			t.dim,
			.Body,
			true,
		)
		return
	}
	if st.count == 0 {
		if recent {
			empty := st.catalog == nil || st.catalog.recent.count == 0
			message := "No recent projects" if empty else "No projects match this search"
			label(c, {x, y, b.w - 32, STARTER_ROWS * 32}, message, t.dim, .Body, true)
			return
		}
		empty := st.catalog == nil || len(st.catalog.items) == 0
		message := "No templates match this search"
		if empty {message = "Save a template from the current project to start your collection."}
		label(c, {x, y, b.w - 32, STARTER_ROWS * 32}, message, t.dim, .Body, true)
		return
	}
	r := starter_rows(st, b)
	d := rows_begin(c, r)
	for row in d.first ..< d.end {
		line := Box{x, d.y + (row - d.first) * 32, d.w, 32}
		active := st.row == row
		if over(c, line) {
			starter_hit(a, .Select, row)
			fill(c, line, t.hover)
		} else if active {fill(c, line, t.focus)}
		if active {fill(c, {x, line.y + 4, 2, 24}, t.accent)}
		if recent {
			path := pref.recent_path(st.catalog.recent, st.matches[row])
			folder, project := os.split_path(path)
			title := strings.trim_suffix(project, ".sigproj")
			fitted_label(
				c,
				{x + 10, line.y, 216, line.h},
				title,
				t.fg if active else t.dim,
				.Bold if active else .Body,
			)
			fitted_label(
				c,
				{x + 242, line.y, line.w - 254, line.h},
				short_setting_path(folder),
				t.dim,
				.Caption,
			)
			continue
		}
		item := &st.catalog.items[st.matches[row]]
		label(
			c,
			{x + 10, line.y, 227, line.h},
			item.name,
			t.fg if active else t.dim,
			.Bold if active else .Body,
		)
		if item.error != "" {
			label(c, {x + 242, line.y, 299, line.h}, "Unavailable", t.warn, .Small, true)
			continue
		}
		columns := [4]string {
			fmt.tprintf("%.1f", f64(item.tempo_milli) / 1000),
			fmt.tprint(item.tracks),
			fmt.tprint(item.samples),
			fmt.tprint(item.effects),
		}
		for text, i in columns {label(c, {x + 242 + i * 72, line.y, 72, line.h}, text, t.dim, .Caption, true)}
	}
	rows_end(c, r, d)
}

@(private)
starter_options :: proc(c: ^Canvas, b: Box, st: ^Starter, a: ^Action) {
	t := c.theme
	for title, i in ([2]string{"Full project", "Setup only"}) {
		area := Box{b.x + 16 + i * 273, b.y + 108, 269, 32}
		on := st.setup_only == (i == 1)
		hot := over(c, area)
		fill(c, area, t.hover if hot else t.focus if on else t.rule)
		ink := t.fg if on else t.dim
		icon(
			c,
			{area.x + 6, area.y, 26, area.h},
			.Arrange if i == 0 else .Mix,
			t.accent if on else ink,
		)
		label(c, {area.x + 40, area.y, area.w - 72, area.h}, title, ink, .Bold)
		if on {
			icon(c, {area.x + area.w - 31, area.y, 26, area.h}, .Check, t.accent)
			fill(c, {area.x, area.y + area.h - 1, area.w, 1}, t.accent)
		}
		if hot {starter_hit(a, .Full if i == 0 else .Setup)}
	}
	detail := "Includes the arrangement, instruments, sounds, mixer routing and effects."
	if st.setup_only {detail = "Keeps sounds, tempo, routing and effects. Starts with empty two-bar clips."}
	label(c, {b.x + 16, b.y + 145, b.w - 32, 26}, detail, t.fg)
}

starter_draw :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	st := &e.starter
	b := starter_bounds(c, st)
	t := c.theme
	a^ = {}
	shade(c, {0, 0, c.w, c.h}, t.bg, 164)
	fill(c, b, t.strip)
	outline(c, b, t.keyline)
	titles := [Starter_Mode]string {
		.Browse    = "New from template",
		.Recent    = "Open recent",
		.Save      = "Save template",
		.Recording = "New from recording",
	}
	icon(c, {b.x + 10, b.y + 4, 28, 34}, .Sample if st.mode == .Recording else .File, t.accent)
	label(c, {b.x + 44, b.y + 4, b.w - 88, 34}, titles[st.mode], t.fg, .Title)
	if tool(c, {b.x + b.w - 40, b.y + 6, 30, 30}, .Close, false) {starter_hit(a, .Cancel)}
	fill(c, {b.x + 1, b.y + 42, b.w - 2, 1}, t.rule)
	if st.mode != .Recording {
		starter_field(c, st, {b.x + 16, b.y + 56, b.w - 32, 34}, a)
	}
	bottom := b.y + b.h
	caption := ""
	warning := false
	switch st.mode {
	case .Recent:
		starter_list(c, b, st, a)
		if st.count > 0 && st.job == nil {
			caption = pref.recent_path(st.catalog.recent, st.matches[st.row])
		}
	case .Browse:
		starter_list(c, b, st, a)
		if st.count > 0 {
			item := &st.catalog.items[st.matches[st.row]]
			if item.error !=
			   "" {caption = item.error; warning = true} else {caption = fmt.tprintf("%d of %d     ·     %d clips     %d notes     %d sends", st.row + 1, st.count, item.clips, item.notes, item.routes)}
		}
	case .Save:
		starter_options(c, b, st, a)
		caption = fmt.tprintf(
			"Source    %s    ·    Revision %d",
			e.current.project.name,
			st.revision,
		)
		if !starter_ready(st) &&
		   st.job ==
			   nil {caption = "Choose a short name without trailing spaces or file separators."; warning = true}
	case .Recording:
		_, name := os.split_path(st.source)
		label(c, {b.x + 16, b.y + 51, b.w - 32, 30}, name, t.fg, .Bold)
		label(
			c,
			{b.x + 16, b.y + 82, b.w - 32, 24},
			"Copies the recording into a new project. The original file stays untouched.",
			t.dim,
		)
		caption = "The grid starts at 120 BPM. Changing tempo keeps playback speed."
	}
	if st.status.hint_size >
	   0 {caption = string(st.status.hint[:st.status.hint_size]); warning = st.status.error}
	if st.job != nil && st.job.task != .Catalog {
		caption = "Saving template…" if st.job.task == .Capture else "Creating project…"
	}
	fitted_label(
		c,
		{b.x + 16, bottom - 84, b.w - 32, 26},
		caption,
		t.warn if warning else t.dim,
		.Caption,
	)
	fill(c, {b.x + 1, bottom - 51, b.w - 2, 1}, t.rule)
	if st.mode == .Recent {
		alt := Box{b.x + 12, bottom - 41, 150, 30}
		hot := over(c, alt) && starter_ready(st)
		if hot {starter_hit(a, .Forget)}
		ink := t.accent if hot else (t.dim if starter_ready(st) else t.disabled)
		icon(c, {alt.x, alt.y, 24, alt.h}, .Close, ink)
		label(c, {alt.x + 28, alt.y, alt.w - 28, alt.h}, "Remove from list", ink)
	} else if st.mode != .Recording {
		browse := st.mode == .Browse
		alt := Box{b.x + 12, bottom - 41, 169, 30}
		hot := over(c, alt)
		if hot {starter_hit(a, .Save if browse else .Browse)}
		ink := t.accent if hot else t.dim
		icon(c, {alt.x, alt.y, 24, alt.h}, .Plus if browse else .Left, ink)
		label(
			c,
			{alt.x + 28, alt.y, alt.w - 28, alt.h},
			"Save current as…" if browse else "All templates",
			ink,
		)
	}
	starter_button(
		c,
		a,
		{b.x + b.w - 238, bottom - 41, 82, 30},
		.Cancel,
		"Cancel",
		!st.choosing && (st.job == nil || st.job.task == .Catalog),
	)
	starter_button(
		c,
		a,
		{b.x + b.w - 150, bottom - 41, 134, 30},
		.Submit,
		"Open project" if st.mode == .Recent else ("Save template" if st.mode == .Save else "Create project…"),
		starter_ready(st),
		true,
	)
	if st.choosing ||
	   (st.job != nil && (st.job.task != .Catalog || a.row != int(Starter_Op.Cancel))) {a^ = {}}
}
