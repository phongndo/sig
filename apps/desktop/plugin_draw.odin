package main

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode/utf8"

@(private)
plugin_action :: proc(cmd: Plugin_Cmd, delta := 0) -> Action {
	return {op = .PluginAction, row = int(cmd), delta = delta}
}

@(private)
plugin_search :: proc(c: ^Canvas, a: ^Action, r: Box, list: ^Plugin_Filter, params, focus: bool) {
	fill(c, r, c.theme.bg)
	if focus {outline(c, r, c.theme.keyline)}
	icon(c, {r.x + 3, r.y, 26, r.h}, .Search, c.theme.accent if focus else c.theme.soft)
	text := rename_text(&list.query)
	hint := "Find a parameter" if params else "Find a plug-in"
	label(
		c,
		{r.x + 32, r.y, r.w - 60, r.h},
		text if text != "" else hint,
		c.theme.fg if text != "" else c.theme.soft,
	)
	if over(c, r) {a^ = plugin_action(.Search, int(params))}
	if text != "" &&
	   tool(
		   c,
		   {r.x + r.w - 26, r.y + 2, 24, r.h - 4},
		   .Close,
	   ) {a^ = plugin_action(.Clear, int(params))}
}

@(private)
plugin_list_draw :: proc(c: ^Canvas, b: ^Plugin_Browser, a: ^Action, panel: Box) {
	x, y := panel.x, panel.y
	list := &b.files
	plugin_search(c, a, {x + 12, y + 54, 219, 30}, list, false, !b.controls)
	if tool(c, {x + 234, y + 54, 30, 30}, .Loop) {a^ = plugin_action(.Refresh)}
	r := plugin_rows(panel, b, false)
	d := rows_begin(c, r)
	for index in d.first ..< d.end {
		item := &b.catalog.catalog.items[list.matches[index]]
		box := Box{x + 1, d.y + (index - d.first) * 29, d.w, 28}
		selected := index == list.row
		hot := over(c, box)
		if hot || selected {fill(c, box, c.theme.focus if selected else c.theme.hover)}
		if selected {fill(c, {box.x, box.y, 2, box.h}, c.theme.accent)}
		if hot {a^ = plugin_action(.Select, index)}
		fitted_label(
			c,
			{x + 16, box.y, 193, box.h},
			item.name,
			c.theme.fg if selected else c.theme.dim,
			.Bold if selected else .Body,
		)
		label(
			c,
			{x + 212, box.y, 50, box.h},
			"VST3" if item.format == .VST3 else "CLAP",
			c.theme.accent if selected else c.theme.soft,
			.Small,
			true,
		)
	}
	rows_end(c, r, d)
	if list.count == 0 &&
	   b.catalog != nil {label(c, {x + 16, y + 98, 240, 28}, "No matches", c.theme.soft)}
}

@(private)
plugin_trust_draw :: proc(c: ^Canvas, b: ^Plugin_Browser, a: ^Action, panel: Box) {
	x, y := panel.x + PLUGIN_SPLIT + 20, panel.y
	item := plugin_item(b)
	if item == nil {
		if b.job != nil {return}
		if b.catalog != nil && len(b.catalog.catalog.items) > 0 {
			label(c, {x, y + 64, 530, 30}, "Try another name or format", c.theme.dim, .Title)
			return
		}
		label(c, {x, y + 64, 530, 30}, "No CLAP or VST3 plug-ins found", c.theme.fg, .Title)
		label(
			c,
			{x, y + 99, 530, 24},
			"Install a plug-in in a standard folder, then refresh.",
			c.theme.dim,
		)
		label(c, {x, y + 124, 530, 24}, "Add another plug-in folder in Settings.", c.theme.dim)
		return
	}
	label(c, {x, y + 64, 530, 28}, item.name, c.theme.fg, .Brand)
	label(
		c,
		{x, y + 94, 530, 22},
		"VST3" if item.format == .VST3 else "CLAP",
		c.theme.accent,
		.Bold,
	)
	fill(c, {x, y + 132, 540, 1}, c.theme.rule)
	icon(c, {x, y + 148, 24, 22}, .Folder, c.theme.soft)
	label(c, {x + 29, y + 148, 490, 22}, "File location", c.theme.dim, .Bold)
	remaining := item.path
	for line in 0 ..< 5 {
		if remaining == "" {break}
		n := min(len(remaining), 66)
		for n > 0 && n < len(remaining) && !utf8.rune_start(remaining[n]) {n -= 1}
		label(c, {x, y + 178 + line * 21, 536, 21}, remaining[:n], c.theme.fg, .Caption)
		remaining = remaining[n:]
	}
	if remaining != "" {label(c, {x, y + 284, 536, 21}, "…", c.theme.soft)}
	fill(c, {x, y + 358, 540, 1}, c.theme.rule)
	label(c, {x, y + 376, 532, 24}, "Open only plug-ins you trust.", c.theme.fg, .Bold)
	label(
		c,
		{x, y + 401, 532, 24},
		"The plug-in runs in a separate process with your permissions.",
		c.theme.dim,
	)
	label(
		c,
		{x, y + 426, 532, 24},
		"Preview changes or add a new sample. The original stays intact.",
		c.theme.dim,
	)
	if action_button(
		c,
		{x + 393, y + 499, 147, 32},
		.Power,
		"Open plug-in",
		true,
	) {a^ = plugin_action(.Open)}
}

@(private)
plugin_param_draw :: proc(
	c: ^Canvas,
	b: ^Plugin_Browser,
	a: ^Action,
	panel: Box,
	live: Monitor_View,
) {
	x, y := panel.x + PLUGIN_SPLIT, panel.y
	r := &b.page.reply
	list := &b.params
	fitted_label(c, {x + 17, y + 48, 330, 24}, r.name, c.theme.fg, .Title)
	if len(b.page.state) > 0 {
		path := b.page.state_path
		name := path[strings.last_index_any(path, "/\\") + 1:]
		if b.page.preset.id != "" {name = b.page.preset.name}
		kind := "State" if r.state_kind == "native" else "Parameters"
		fitted_label(
			c,
			{x + 17, y + 69, 330, 18},
			fmt.tprintf("%s  ·  %s", kind, name),
			c.theme.accent,
			.Small,
		)
	} else {
		label(c, {x + 17, y + 69, 330, 18}, r.vendor, c.theme.soft, .Small)
	}
	if len(r.classes) > 1 {
		order := 0
		for item, i in r.classes {if item.id == r.id {order = i + 1; break}}
		label(
			c,
			{x + 352, y + 53, 140, 27},
			fmt.tprintf("Class  %d / %d", order, len(r.classes)),
			c.theme.dim,
			.Caption,
			true,
		)
		if tool(c, {x + 501, y + 52, 28, 28}, .Left) {a^ = plugin_action(.Class, -1)}
		if tool(c, {x + 535, y + 52, 28, 28}, .Right) {a^ = plugin_action(.Class, 1)}
	}
	plugin_search(
		c,
		a,
		{x + 16, y + 91, 186, 28},
		list,
		true,
		b.controls && !b.number.active && (!live.active || live.audition),
	)
	plugin_button(
		c,
		a,
		{x + 207, y + 91, 116, 28},
		.PresetCapture,
		.Plus,
		"Save preset",
		!live.audition,
	)
	if action_button(
		c,
		{x + 328, y + 91, 108, 28},
		.Folder,
		"Load state",
	) {a^ = plugin_action(.LoadState)}
	plugin_button(
		c,
		a,
		{x + 441, y + 91, 125, 28},
		.SaveState,
		.Export,
		"Stop & save" if live.active && !live.audition else "Save state",
		!live.audition,
	)
	if list.count == 0 {
		label(
			c,
			{x + 18, y + 137, 540, 28},
			"No published controls" if len(r.parameters) == 0 else "No matching parameters",
			c.theme.soft,
		)
	}
	rows := plugin_rows(panel, b, true)
	d := rows_begin(c, rows)
	for index in d.first ..< d.end {
		i := list.matches[index]
		p := &r.parameters[i]
		track := plugin_track(c, index - d.first)
		track.y += d.y - rows.view.y
		box := Box{x + 8, track.y, 560, track.h}
		selected := list.row == index && b.controls
		hot := over(c, box)
		if selected || hot {fill(c, box, c.theme.focus if selected else c.theme.hover)}
		if hot {a^ = plugin_action(.Param, index)}
		changed := b.values[i] != p.value
		col := c.theme.accent if changed else c.theme.dim
		if !p.writable {col = c.theme.soft}
		fitted_label(
			c,
			{x + 17, box.y, 196, box.h},
			p.name,
			c.theme.fg if selected else col,
			.Body,
		)
		f := 0.0
		if p.max > p.min {f = clamp((b.values[i] - p.min) / (p.max - p.min), 0, 1)}
		w := int(math.round(f * f64(track.w - 1)))
		fill(c, {track.x, track.y + 14, track.w, 3}, c.theme.keyline)
		fill(c, {track.x, track.y + 14, w, 3}, c.theme.accent if p.writable else c.theme.soft)
		fill(
			c,
			{track.x + w - 2, track.y + 8, 4, 15},
			c.theme.fg if p.writable else c.theme.disabled,
		)
		if p.writable && over(c, track) {a^ = plugin_action(.Slider, index)}
		field := Box{x + 448, box.y + 3, 81, box.h - 6}
		if b.number.active && b.number.row == i {
			fill(c, field, c.theme.armed if b.number.selected else c.theme.bg)
			outline(c, field, c.theme.accent)
			label(c, inset(field, 2), rename_text(&b.number), c.theme.fg, .Body, true)
		} else {
			if p.writable &&
			   over(c, field) {fill(c, field, c.theme.bg); a^ = plugin_action(.Number, index)}
			figures(c, inset(field, 3), fmt.tprintf("%.6g", b.values[i]), col, .Body)
		}
		if p.writable &&
		   b.values[i] != p.default_value &&
		   tool(c, {x + 536, box.y + 2, 27, 26}, .Undo) {a^ = plugin_action(.Default, index)}
	}
	rows_end(c, rows, d)
	if (live.audition || r.has_note_input && b.scope == .Solo) && b.status.hint_size > 0 {
		fitted_label(
			c,
			{x + 17, y + 406, 540, 24},
			string(b.status.hint[:b.status.hint_size]),
			c.theme.warn if b.status.error else c.theme.dim,
			.Caption,
		)
	} else if b.input == .Track && b.staged != nil && !live.audition {
		plugin_track_stats(c, x, y, &b.staged.reply)
	} else if i := plugin_index(list); i >= 0 {
		p := &r.parameters[i]
		info := fmt.tprintf(
			"ID %d    ·    %g to %g    ·    Default %g%s",
			p.id,
			p.min,
			p.max,
			p.default_value,
			"" if p.writable else "    ·    Read-only",
		)
		label(c, {x + 17, y + 406, 538, 24}, info, c.theme.soft, .Small)
	}
}

@(private)
plugin_output_draw :: proc(c: ^Canvas, e: ^Editor, a: ^Action, panel: Box, live: Monitor_View) {
	b := &e.plugin
	x, y := panel.x + PLUGIN_SPLIT, panel.y
	r := &b.page.reply
	fill(c, {x, y + 435, 583, 1}, c.theme.rule)
	if live.active && !live.audition {
		plugin_take_draw(c, e, a, panel, live)
		return
	}
	source := plugin_source(e)
	usable := plugin_input_available(b, b.input) && plugin_current(e)
	freeze := b.input == .Lane || b.input == .Pattern
	if !plugin_current(e) {
		label(
			c,
			{x + 16, y + 445, 540, 28},
			"Project changed. Reopen Plug-ins to use the new revision.",
			c.theme.warn,
		)
	} else if b.input == .Song {
		plugin_song_draw(c, e, a, panel, live)
		return
	} else if b.input == .Track {
		plugin_track_draw(c, e, a, panel, live)
		return
	} else if freeze && usable {
		icon(c, {x + 13, y + 445, 26, 28}, .Piano, c.theme.accent)
		clip := string(b.clip[:b.clip_len])
		label(c, {x + 46, y + 445, 166, 28}, clip, c.theme.fg, .Bold)
		name := "All notes"
		if b.input == .Lane &&
		   source >= 0 {name = sample_name(e.current.project.samples[source].name)}
		label(c, {x + 218, y + 445, 226, 28}, name, c.theme.dim)
		label(
			c,
			{x + 451, y + 445, 109, 28},
			fmt.tprintf("%g BPM", f64(e.current.project.tempo_milli) / 1000),
			c.theme.soft,
			.Caption,
			true,
		)
	} else if b.input == .Sample && r.has_audio_input && source >= 0 {
		icon(c, {x + 13, y + 445, 26, 28}, .Sample, c.theme.accent)
		label(c, {x + 46, y + 445, 84, 28}, "Source", c.theme.soft, .Caption)
		label(
			c,
			{x + 128, y + 445, 433, 28},
			sample_name(e.current.project.samples[source].name),
			c.theme.fg,
			.Bold,
		)
	} else if r.has_note_input {
		icon(c, {x + 13, y + 445, 26, 28}, .Piano, c.theme.accent)
		label(c, {x + 46, y + 445, 76, 28}, "Note", c.theme.soft, .Caption)
		if tool(
			c,
			{x + 116, y + 445, 28, 28},
			.Minus,
			false,
			b.key > 0,
		) {a^ = plugin_action(.Key, -1)}
		label(c, {x + 146, y + 445, 58, 28}, key_name(b.key), c.theme.fg, .Bold, true)
		if tool(
			c,
			{x + 207, y + 445, 28, 28},
			.Plus,
			false,
			b.key < 127,
		) {a^ = plugin_action(.Key, 1)}
		label(c, {x + 310, y + 445, 77, 28}, "Duration", c.theme.soft, .Caption)
		if tool(
			c,
			{x + 399, y + 445, 28, 28},
			.Minus,
			false,
			b.duration > 100,
		) {a^ = plugin_action(.Duration, -100)}
		label(
			c,
			{x + 430, y + 445, 96, 28},
			fmt.tprintf("%d ms", b.duration),
			c.theme.fg,
			.Bold,
			true,
		)
		if tool(
			c,
			{x + 531, y + 445, 28, 28},
			.Plus,
			false,
			b.duration < 8000,
		) {a^ = plugin_action(.Duration, 100)}
	} else {
		label(
			c,
			{x + 16, y + 445, 540, 28},
			"Select a project sound before opening this effect." if r.has_audio_input else "No supported input bus",
			c.theme.warn,
		)
	}
	if !usable {return}
	if e.device &&
	   action_button(
		   c,
		   {x + 317, y + 499, 109, 32},
		   .Play,
		   "Preview",
	   ) {a^ = plugin_action(.Preview)}
	if action_button(
		c,
		{x + 434, y + 499, 132, 32},
		.Plus,
		"Freeze clip" if freeze else "Add sample",
		true,
	) {a^ = plugin_action(.Add)}
}

plugin_draw :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	b := &e.plugin
	if !b.active {return}
	a^ = {}
	panel := plugin_panel(c)
	x, y := panel.x, panel.y
	shade(c, {0, HEADER, c.w, c.h - HEADER - FOOT}, c.theme.line, 137)
	fill(c, panel, c.theme.strip)
	fill(c, {x + PLUGIN_SPLIT + 1, y + 43, 582, 439}, c.theme.panel)
	outline(c, panel, c.theme.keyline)
	fill(c, {x + 1, y + 42, 858, 1}, c.theme.rule)
	fill(c, {x + PLUGIN_SPLIT, y + 43, 1, 440}, c.theme.rule)
	fill(c, {x + 1, y + 482, 858, 1}, c.theme.rule)
	opened := b.bank.mode != .Closed
	plugin_list_draw(c, b, a, panel)
	if opened && b.bank.mode != .Browse {
		shade(c, {x + 1, y + 43, PLUGIN_SPLIT - 1, 438}, c.theme.line, 128)
		a^ = {}
	}
	// Fixed-width tabs keep the targets still as either list is filtered.
	for title, index in ([2]string{"Plug-ins", "Presets"}) {
		tab := Box{x + 1 + index * 138, y + 1, 137, 41}
		active := opened == (index == 1)
		enabled := !active && e.current != nil && (!opened || b.bank.mode == .Browse)
		if enabled && over(c, tab) {
			fill(c, tab, c.theme.hover)
			a^ = plugin_action(.PresetToggle)
		}
		if active {fill(c, {tab.x + 8, y + 41, tab.w - 16, 2}, c.theme.accent)}
		ink := c.theme.fg if active else c.theme.dim if enabled else c.theme.soft
		icon(
			c,
			{tab.x + 7, y + 8, 26, 26},
			.Gear if index == 0 else .Folder,
			c.theme.accent if active else ink,
		)
		label(c, {tab.x + 36, y, 60, 42}, title, ink, .Bold)
		n :=
			b.files.count if index == 0 else len(e.current.project.plugin_presets) if e.current != nil else 0
		more := index == 0 && b.catalog != nil && b.catalog.catalog.truncated
		text := fmt.tprintf("%d+", n) if more else fmt.tprint(n)
		figures(c, {tab.x + 94, y, 30, 42}, text, c.theme.soft)
	}
	ready := plugin_ready(b)
	live := monitor_view(e)
	if opened {
		draw_presets(c, e, a, panel)
	} else {
		if ready && (b.page.reply.has_note_input || b.page.reply.has_audio_input) {
			xx := x + PLUGIN_SPLIT + 16
			label(c, {xx, y, 58, 42}, "Source", c.theme.soft, .Caption)
			xx += 58
			for name, i in ([5]string{"Sample", "Note", "Lane", "Pattern", "Track"}) {
				mode := Plugin_Input(i)
				// A silent MIDI lane has no WAV to process. Keep every other
				// tab in place when offering the complete arrangement.
				title := name
				if mode == .Sample && b.song_track.n > 0 {
					mode, title = .Song, "Song"
				}
				rect := Box{xx, y + 7, 65, 28}
				allowed := plugin_input_available(b, mode) && plugin_current(e)
				hot := allowed && over(c, rect)
				selected := mode == b.input
				if hot || selected {fill(c, rect, c.theme.focus if selected else c.theme.hover)}
				if selected {fill(c, {xx, y + 34, rect.w, 1}, c.theme.accent)}
				col := c.theme.accent if selected else c.theme.dim if allowed else c.theme.disabled
				label(c, rect, title, col, .Bold, true)
				if hot {a^ = plugin_action(.Input, i)}
				xx += rect.w + 1
			}
			if live.audition {
				col := c.theme.caution if live.bypassed else c.theme.accent
				icon(c, {x + 695, y + 7, 26, 28}, .Mix, col)
				label(
					c,
					{x + 727, y, 88, 42},
					"Muted" if live.bypassed && b.input == .Song else "Bypassed" if live.bypassed else "Listening" if live.ready else "Starting…",
					col,
					.Bold,
				)
			} else if live.active {
				pitch, count := monitor_held(e)
				label(c, {x + 718, y, 30, 42}, "Live", c.theme.accent, .Bold)
				label(
					c,
					{x + 750, y, 36, 42},
					key_name(pitch) if pitch >= 0 else "—",
					c.theme.fg,
					.Bold,
					true,
				)
				if count >
				   1 {label(c, {x + 788, y, 32, 42}, fmt.tprintf("+%d", count - 1), c.theme.dim, .Small)}
			}
		} else {
			label(
				c,
				{x + PLUGIN_SPLIT + 16, y, 462, 42},
				"Render to a new sample",
				c.theme.dim,
				.Caption,
			)
		}
		if ready &&
		   !live.active &&
		   b.job == nil &&
		   action_button(c, {x + 688, y + 7, 126, 28}, .Expand, "Open editor", true) {
			a^ = plugin_action(.OpenEditor)
		}
		if ready {
			plugin_param_draw(c, b, a, panel, live)
			plugin_output_draw(c, e, a, panel, live)
		} else {plugin_trust_draw(c, b, a, panel)}
	}
	if b.bank.saving {
		a^ = {}
		fill(c, {x + 1, y + 483, 858, 62}, c.theme.strip)
		label(c, {x + 17, y + 496, 548, 36}, "Saving project…", c.theme.fg, .Bold)
	} else if b.job != nil {
		a^ = {}
		shade(c, {x + 1, y + 43, 858, 502}, c.theme.line, 172)
		if opened {fill(c, {x + 1, y + 483, 858, 62}, c.theme.strip)}
		msg := "Rendering…"
		if b.job.task == .Scan {msg = "Finding plug-ins…"}
		if b.job.task == .Inspect {msg = "Opening plug-in…"}
		if b.job.task == .Save {msg = "Saving state…"}
		if b.job.task == .Print {
			msg = "Printing post-fader WAV…"
			if b.job.lane !=
			   "" {msg = "Rendering instrument to track…" if b.job.place_lane else "Printing instrument WAV…"}
		}
		if b.job.freeze_lane {msg = "Freezing MIDI lane…"}
		if b.job.source_print {msg = "Printing source before inserts…"}
		if b.job.in_mix {msg = "Printing mix WAV…" if b.job.task == .Print else "Rendering mix preview…"}
		cancel := "Cancel"
		if b.job.task == .Window {
			fill(c, {x + 1, y + 483, 858, 62}, c.theme.strip)
			switch b.window_status {
			case .Opening:
				msg = "Opening plug-in editor…"
			case .Saving:
				msg = "Capturing editor changes…"
			case .Restoring:
				msg = "Checking edited sound…"
			case .Editing:
				msg = "Edit in the plug-in window  ·  Closing it discards changes"
				cancel = "Discard"
				if action_button(c, {x + 589, y + 499, 133, 32}, .Check, "Use edits", true) {
					a^ = plugin_action(.UseEdits)
				}
			}
		}
		label(c, {x + 17, y + 496, 548, 36}, msg, c.theme.fg, .Bold)
		if action_button(
			c,
			{x + 730, y + 499, 112, 32},
			.Stop,
			cancel,
		) {a^ = plugin_action(.Cancel)}
	} else if opened {
		// Presets own the footer while the browser is open.
	} else if ready && live.audition {
		plugin_listen_draw(c, a, panel, live, b.input == .Song)
	} else if ready && b.input == .Track && b.scope == .Source && plugin_current(e) {
		source_footer(c, e, panel)
	} else if ready && b.page.reply.has_note_input && b.scope == .Solo {
		plugin_live_draw(c, e, a, panel, live)
	} else if ready && b.input == .Song && plugin_current(e) && over(c, freeze_box(panel)) {
		plugin_song_hint(c, e, panel)
	} else if b.status.hint_size > 0 {
		fitted_label(
			c,
			{x + 16, y + 492, 558, 43},
			string(b.status.hint[:b.status.hint_size]),
			c.theme.warn if b.status.error else c.theme.dim,
			.Caption,
		)
	} else if ready && b.input == .Song && plugin_current(e) {
		plugin_song_hint(c, e, panel)
	} else {
		hint := "↑ ↓   Select     ·     Enter   Open     ·     Esc   Close"
		if ready {hint = "Tab   Focus     ·     ← →   Adjust     ·     Enter   Value     ·     Right-click   Reset"}
		if ready && plugin_input_available(b, .Track) && plugin_current(e) {
			hint =
				"Tab   Focus   ·   ← →   Adjust   ·   Enter   Value   ·   " +
				PRIMARY +
				"5   Solo   ·   " +
				PRIMARY +
				"6   In mix   ·   " +
				PRIMARY +
				"8   Source"
			if b.input == .Track {
				mode := "5   Solo" if b.scope == .InMix else "6   In mix"
				preview :=
					"   ·   Space   Preview" if e.device && b.controls && b.params.query.buf_len == 0 && plugin_track_problem(e, .Preview) == "" else ""
				print :=
					"   ·   " + PRIMARY + "Shift Enter   Print" if plugin_track_problem(e, .Print) == "" else ""
				hint = fmt.tprintf(
					"Alt ← →   Track   ·   %s%s   ·   " + PRIMARY + "8   Source%s%s",
					PRIMARY,
					mode,
					preview,
					print,
				)
			}
		}
		label(c, {x + 16, y + 492, 558, 43}, hint, c.theme.dim, .Caption)
	}
	if e.recorder.instrument && !opened {
		// File changes and preset recalls can retire the live worker.
		shade(c, {x + 1, y + 1, PLUGIN_SPLIT - 1, 481}, c.theme.line, 135)
		shade(c, {x + PLUGIN_SPLIT + 1, y + 1, 402, 41}, c.theme.line, 135)
		shade(c, {x + PLUGIN_SPLIT + 206, y + 89, 362, 32}, c.theme.line, 135)
		if ready &&
		   len(b.page.reply.classes) >
			   1 {shade(c, {x + PLUGIN_SPLIT + 497, y + 51, 71, 30}, c.theme.line, 135)}
		if a.op == .PluginAction && !plugin_record_control(Plugin_Cmd(a.row)) {a^ = {}}
	}
	if tool(c, {x + 821, y + 7, 29, 28}, .Close) {a^ = plugin_action(.Close)}
}
