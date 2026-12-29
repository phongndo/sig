// Project presets are inert. Keep both selections visible until the user
// explicitly asks to open this file with this preset.
package main

import "../../src/model"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"
import "vendor:sdl3/ttf"

@(private = "file")
preset_button :: proc(
	c: ^Canvas,
	a: ^Action,
	box: Box,
	cmd: Plugin_Cmd,
	symbol: Icon,
	title: string,
	enabled := true,
	primary := false,
	danger := false,
) {
	t := c.theme
	hot := enabled && over(c, box)
	ink := t.fg if enabled else t.disabled
	bg := t.hover if hot else t.rule
	if primary && enabled {
		bg = t.fg if hot else t.warn if danger else t.accent
		ink = t.ink
	}
	if hot {
		a^ = plugin_action(cmd)
		if c.pressed {bg, ink = t.armed, t.fg}
	}
	fill(c, box, bg)
	icon(c, {box.x + 6, box.y, 24, box.h}, symbol, ink)
	label(c, {box.x + 34, box.y, box.w - 38, box.h}, title, ink, .Bold)
}

// Keep the end of a pasted name in view. Never split a UTF-8 sequence.
@(private = "file")
preset_field :: proc(c: ^Canvas, a: ^Action, box: Box, entry: ^Rename, search, focused: bool) {
	t := c.theme
	fill(c, box, t.bg)
	if focused {outline(c, box, t.keyline)}
	if over(c, box) {a^ = plugin_action(.PresetSearch if search else .PresetName)}
	x := box.x + 12
	value := rename_text(entry)
	if search {
		icon(c, {box.x + 4, box.y, 26, box.h}, .Search, t.accent if focused else t.soft)
		x = box.x + 33
		if value != "" &&
		   tool(
			   c,
			   {box.x + box.w - 28, box.y + 2, 26, box.h - 4},
			   .Close,
		   ) {a^ = plugin_action(.PresetClear)}
	}
	w := box.x + box.w - x - (32 if search else 12)
	if value == "" {
		if focused {fill(c, {x - 4, box.y + 7, 1, box.h - 14}, t.accent)}
		label(c, {x, box.y, w, box.h}, "Find a preset" if search else "Preset name", t.soft)
		return
	}
	for len(value) > 0 && measure_width(c, .Body, value) > w {
		_, n := utf8.decode_rune_in_string(value)
		value = value[n:]
	}
	if focused {
		used := measure_width(c, .Body, value)
		if entry.selected {fill(c, {x - 2, box.y + 6, used + 4, box.h - 12}, t.armed)} else {
			fill(c, {x + used + 1, box.y + 7, 1, box.h - 14}, t.accent)
		}
	}
	label(c, {x, box.y, w, box.h}, value, t.fg)
}

@(private = "file")
preset_track_label :: proc(c: ^Canvas, p: ^model.Project, box: Box, id: string, ink: u32) {
	row := model.index(p.tracks, id)
	if row < 0 {
		label(c, {box.x + 10, box.y, box.w - 10, box.h}, "Unassigned", c.theme.soft, .Caption)
		return
	}
	fill(c, {box.x, box.y + (box.h - 12) / 2, 3, 12}, track_color(c, row))
	fitted_label(c, {box.x + 10, box.y, box.w - 10, box.h}, p.tracks[row].name, ink, .Body)
}

// The columns stay fixed when a scrollbar appears or a wheel gesture
// lands between rows. Only the row background uses the remaining width.
@(private = "file")
preset_table :: proc(c: ^Canvas, e: ^Editor, a: ^Action, panel: Box) {
	t, b := c.theme, &e.plugin
	bank, p := &b.bank, e.current.project
	x, y := panel.x + PLUGIN_SPLIT, panel.y
	preset_field(c, a, {x + 16, y + 54, 452, 30}, &bank.query, true, b.controls)
	figures(c, {x + 478, y + 54, 33, 30}, fmt.tprint(bank.count), t.fg, .Body)
	label(c, {x + 511, y + 54, 20, 30}, "/", t.soft, .Caption, true)
	total := fmt.tprint(len(p.plugin_presets))
	figures(c, {x + 531, y + 54, 8 * len(total), 30}, total, t.dim, .Body)
	sound := preset_sound(e)
	indent := 22 if sound != nil else 0
	label(c, {x + 18 + indent, y + 93, 208, 29}, "Preset", t.soft, .Small)
	label(c, {x + 259, y + 93, 120, 29}, "Track", t.soft, .Small)
	label(c, {x + 412, y + 93, 64, 29}, "Format", t.soft, .Small, true)
	label(c, {x + 506, y + 93, 54, 29}, "Size", t.soft, .Small, true)
	fill(c, {x + 16, y + 123, 550, 1}, t.rule)
	rows := preset_rows(panel, bank)
	d := rows_begin(c, rows)
	for index in d.first ..< d.end {
		item := &p.plugin_presets[bank.matches[index]]
		box := Box{rows.view.x, d.y + (index - d.first) * rows.step, d.w, rows.step - 1}
		selected := index == bank.row
		hot := over(c, box)
		if hot {a^ = plugin_action(.PresetSelect, index)}
		if selected || hot {fill(c, box, t.focus if selected else t.hover)}
		if selected {fill(c, {box.x, box.y, 2, box.h}, t.accent)}
		ink := t.fg if selected || hot else t.dim
		if sound != nil && item.id == sound.preset {
			icon(c, {x + 13, box.y, 24, box.h}, .Link, t.accent)
		}
		fitted_label(
			c,
			{x + 18 + indent, box.y, 228 - indent, box.h},
			item.name,
			ink,
			.Bold if selected else .Body,
		)
		preset_track_label(c, p, {x + 259, box.y, 146, box.h}, item.track, ink)
		label(
			c,
			{x + 412, box.y, 64, box.h},
			"VST3" if item.format == "vst3" else "CLAP",
			t.accent if selected else t.soft,
			.Small,
			true,
		)
		unit, value := "B", fmt.tprint(item.bytes)
		if item.bytes >=
		   1 <<
			   20 {unit, value = "MiB", fmt.tprintf("%.1f", f64(item.bytes) / (1 << 20))} else if item.bytes >= 1024 {unit, value = "KiB", fmt.tprint(item.bytes / 1024)}
		figures(c, {x + 481, box.y, 54, box.h}, value, t.dim)
		label(c, {x + 540, box.y, 27, box.h}, unit, t.soft, .Small)
	}
	rows_end(c, rows, d)
}

@(private = "file")
preset_details :: proc(c: ^Canvas, e: ^Editor, x, y: int, selected: ^model.Plugin_Preset) {
	t, b := c.theme, &e.plugin
	fill(c, {x + 1, y + 376, 582, 1}, t.rule)
	if selected == nil {return}
	label(c, {x + 18, y + 382, 75, 23}, "Class", t.soft, .Caption)
	fitted_label(c, {x + 96, y + 382, 462, 23}, selected.class_id, t.dim, .Caption)
	label(c, {x + 18, y + 405, 75, 21}, "Plug-in", t.soft, .Caption)
	item := plugin_item(b)
	if item != nil {
		// Show the actual location. Give longer paths a second line.
		path := item.path
		for line in 0 ..< 2 {
			if path == "" {break}
			box := Box{x + 96, y + 405 + line * 18, 462, 20}
			if c.fonts[.Caption] == nil || c.scale <= 0 || line == 1 {
				fitted_label(c, box, path, t.fg, .Caption)
				break
			}
			n: uint
			if !ttf.MeasureString(
				   c.fonts[.Caption],
				   raw_data(path),
				   len(path),
				   i32(f32(box.w) * c.scale),
				   nil,
				   &n,
			   ) ||
			   n == 0 {break}
			if n < uint(len(path)) {
				if slash := strings.last_index_any(path[:n], "/\\");
				   slash > 0 {n = uint(slash + 1)}
			}
			label(c, box, path[:n], t.fg, .Caption)
			path = path[n:]
		}
	} else {
		label(
			c,
			{x + 96, y + 405, 464, 21},
			"Choose the installed plug-in on the left",
			t.dim,
			.Caption,
		)
	}
	hint := "Open only trusted plug-ins and presets. Code runs with your permissions."
	ink := t.dim
	if item != nil && !preset_compatible(e) {
		hint, ink = "The selected plug-in does not match this preset.", t.caution
	} else if b.bank.confirm {
		hint, ink = "Check the path above. This plug-in will run with your permissions.", t.caution
	}
	label(c, {x + 18, y + 448, 545, 26}, hint, ink, .Caption)
}

@(private = "file")
preset_form :: proc(c: ^Canvas, e: ^Editor, a: ^Action, x, y: int, item: ^model.Plugin_Preset) {
	b, t := &e.plugin, c.theme
	bank := &b.bank
	capture := bank.mode == .Capture
	remove := bank.mode == .Remove
	title := "Current sound" if capture else "Saved preset"
	name, kind, class := "", "", ""
	if capture && plugin_ready(b) {
		r := &b.page.reply
		name, kind, class = r.name, r.format, r.id
	} else if item != nil {
		name, kind, class = item.name, item.format, item.class_id
	}
	label(c, {x + 24, y + 60, 500, 26}, title, t.soft, .Caption)
	fitted_label(c, {x + 24, y + 88, 450, 30}, name, t.fg, .Brand)
	label(
		c,
		{x + 476, y + 88, 82, 30},
		"CLAP" if kind == "clap" else "VST3",
		t.accent,
		.Bold,
		true,
	)
	fitted_label(c, {x + 24, y + 119, 534, 22}, class, t.dim, .Caption)
	fill(c, {x + 24, y + 158, 534, 1}, t.rule)
	if remove {
		icon(c, {x + 21, y + 191, 30, 32}, .Trash, t.warn)
		label(c, {x + 62, y + 191, 490, 32}, "Remove this preset from the project?", t.fg, .Title)
		label(
			c,
			{x + 24, y + 247, 535, 24},
			"The saved sound will disappear from this list.",
			t.dim,
		)
		label(
			c,
			{x + 24, y + 272, 535, 24},
			"Clips and rendered audio stay in the project.",
			t.dim,
		)
		return
	}
	label(c, {x + 24, y + 178, 534, 25}, "Preset name", t.dim, .Bold)
	preset_field(c, a, {x + 24, y + 207, 534, 36}, &bank.name, false, true)
	label(c, {x + 24, y + 261, 534, 25}, "Track", t.dim, .Bold)
	r := Box{x + 24, y + 290, 534, 36}
	fill(c, r, t.bg)
	preset_track_label(
		c,
		e.current.project,
		{r.x + 13, r.y, r.w - 96, r.h},
		listen_id(&bank.track),
		t.fg,
	)
	for dir, i in ([2]int{-1, 1}) {
		bx := r.x + r.w - 72 + i * 36
		fill(c, {bx, r.y + 6, 1, 24}, t.rule)
		if tool(
			c,
			{bx + 1, r.y + 1, 34, r.h - 2},
			.Left if dir < 0 else .Right,
			false,
			len(e.current.project.tracks) > 0,
		) {
			a^ = plugin_action(.PresetTrack, dir)
		}
	}
	fill(c, {x + 24, y + 361, 534, 1}, t.rule)
	if capture {
		icon(c, {x + 20, y + 382, 26, 27}, .File, t.accent)
		label(
			c,
			{x + 54, y + 382, 506, 27},
			"The project keeps the sound settings. The plug-in stays on this computer.",
			t.dim,
			.Caption,
		)
		if bank.live !=
		   {} {label(c, {x + 54, y + 410, 505, 24}, "Saving stops live playback of this instrument.", t.caution, .Caption)}
	} else {
		label(
			c,
			{x + 24, y + 382, 534, 27},
			"Editing the name or track leaves the saved sound unchanged.",
			t.dim,
			.Caption,
		)
	}
}

draw_presets :: proc(c: ^Canvas, e: ^Editor, a: ^Action, panel: Box) {
	b, t := &e.plugin, c.theme
	bank := &b.bank
	x, y := panel.x + PLUGIN_SPLIT, panel.y
	browse := bank.mode == .Browse
	current := plugin_current(e)
	title := "Project presets"
	if bank.mode == .Capture {title = "Save in project"}
	if bank.mode == .Edit {title = "Edit preset"}
	if bank.mode == .Remove {title = "Remove preset"}
	sound := preset_sound(e)
	if browse && sound != nil {title = fmt.tprintf("MIDI sound   ·   %s", sound.name)}
	fitted_label(c, {x + 16, y, 251, 42}, title, t.fg, .Title)
	item: ^model.Plugin_Preset
	if current {
		item = preset_selected(e)
		if browse {
			if plugin_ready(b) {
				button := Box{x + 391, y + 7, 147, 28}
				_ = palette_shortcut(
					c,
					button,
					button.x - 12,
					PRIMARY + "Shift S",
					t.soft,
					c.fonts[.Body] != nil && palette_symbols(c),
				)
				preset_button(c, a, button, .PresetCapture, .Plus, "Save in project")
			}
			preset_table(c, e, a, panel)
			if item == nil {
				empty := len(e.current.project.plugin_presets) == 0
				label(
					c,
					{x + 16, y + 194, 550, 32},
					"No presets in this project" if empty else "No matching presets",
					t.fg,
					.Title,
					true,
				)
				hint := "Clear the search or try another name."
				if empty {
					hint = "Open a trusted plug-in, then choose Save preset."
					if plugin_ready(
						b,
					) {hint = "Choose Save in project to keep the current sound here."}
				}
				label(c, {x + 16, y + 228, 550, 26}, hint, t.dim, .Body, true)
			}
			preset_details(c, e, x, y, item)
		} else {preset_form(c, e, a, x, y, item)}
	} else {
		label(c, {x + 16, y + 191, 550, 34}, "The project changed", t.fg, .Title, true)
		label(
			c,
			{x + 16, y + 227, 550, 28},
			"Close and reopen Plug-ins to refresh the presets.",
			t.dim,
			.Body,
			true,
		)
	}
	right := panel.x + 842
	footer := y + 499
	if browse {
		preset_button(
			c,
			a,
			{right - 138, footer, 138, 32},
			.PresetRecall,
			.Power,
			"Trust & load" if bank.confirm else "Load preset",
			item != nil && preset_compatible(e),
			true,
		)
		preset_button(
			c,
			a,
			{right - 247, footer, 101, 32},
			.PresetDelete,
			.Trash,
			"Remove",
			item != nil,
		)
		preset_button(c, a, {right - 337, footer, 82, 32}, .PresetEdit, .Gear, "Edit", item != nil)
		right -= 345
		if sound != nil {
			linked := item != nil && item.id == sound.preset
			preset_button(
				c,
				a,
				{right - 96, footer, 96, 32},
				.PresetLink,
				.Fork if linked else .Link,
				"Unlink" if linked else "Link",
				item != nil && !record_busy(e),
			)
			right -= 104
		}
	} else {
		remove := bank.mode == .Remove
		capture := bank.mode == .Capture
		ok :=
			current &&
			(plugin_ready(b) if capture else item != nil) &&
			(remove || strings.trim_space(rename_text(&bank.name)) != "")
		text :=
			"Remove preset" if remove else "Stop & save" if capture && bank.live != {} else "Save preset" if capture else "Save changes"
		preset_button(
			c,
			a,
			{right - 152, footer, 152, 32},
			.PresetAccept,
			.Trash if remove else .Check,
			text,
			ok,
			true,
			remove,
		)
		right -= 160
	}
	preset_button(
		c,
		a,
		{right - 96, footer, 96, 32},
		.PresetBack,
		.Left,
		"Back" if browse else "Cancel",
	)
	hint :=
		"Tab   Switch lists     ·     Enter   Load     ·     F2   Edit" if browse else "Enter   Confirm     ·     Esc   Cancel"
	if browse && item == nil {hint = "Tab   Switch lists     ·     Esc   Back"}
	if browse &&
	   item != nil &&
	   !preset_compatible(e) {hint = "Tab   Switch lists     ·     F2   Edit"}
	if browse && item != nil {
		first := bank.viewport.offset
		top := f64(bank.row * 31)
		if top + 31 <= first || top >= first + 8 * 31 {
			hint = fmt.tprintf("Selected   %s", item.name)
		} else if sound != nil && b.controls {
			hint = PRIMARY + "J   Link to sound     ·     Tab   Files"
			if sound.preset == item.id {hint = PRIMARY + "J   Unlink sound     ·     Tab   Files"}
		}
	}
	if b.status.hint_size > 0 {hint = string(b.status.hint[:b.status.hint_size])}
	if bank.confirm && item != nil {hint = fmt.tprintf("Load   %s", item.name)}
	fitted_label(
		c,
		{panel.x + 16, footer, right - 128 - panel.x, 32},
		hint,
		t.warn if b.status.error else t.dim,
		.Caption,
	)
}
