package main

import "../../src/audio"
import "../../src/model"
import "core:fmt"

// A project sample is a bounded WAV. Longer tracks can still be printed
// directly to disk, without materializing the file in the editor.
PLUGIN_SAMPLE_FRAMES :: (audio.MAX_FILE_BYTES - 44) / 4
PLUGIN_SAMPLE_LIMIT :: "Over 16 MiB. Use Print WAV."

@(private)
plugin_cycle_track :: proc(e: ^Editor, delta: int) {
	b := &e.plugin
	if b.input != .Track || !plugin_current(e) || b.job != nil {return}
	tracks := e.current.project.tracks
	row := model.index(tracks, listen_id(&b.track)) + delta
	if row < 0 || row >= len(tracks) {return}
	if monitor_view(e).audition {monitor_stop(e)}
	plugin_unstage(b)
	b.track = mix_id(tracks[row].id)
	b.status = {}
}

@(private)
plugin_track_problem :: proc(e: ^Editor, task: Plugin_Task) -> string {
	b := &e.plugin
	if b.scope ==
	   .Source {if why := print_target(e.current.project, plugin_audition_track(b)); why != "" {return why}}
	if b.scope == .InMix &&
	   task == .Add {return "Choose Solo to add a sample. Use Print mix WAV for the full mix."}
	tracks := e.current.project.tracks
	row := model.index(tracks, plugin_audition_track(b))
	if row < 0 {return "Select a track or bus"}
	if tracks[row].muted {return "Track muted"}
	plan := e.current.plan
	if plan == nil || plan.length <= 0 {return "No playable arrangement"}
	// A saved-project print ignores temporary listening filters. Only
	// use the editor's routing mask if it reflects the saved mix.
	if e.listen.bus.n == 0 && len(e.listen.lanes) == 0 {
		active := plan.routing.bus_active[row] if plan.routing != nil else plan.source_audible[row]
		if !active {return "No active route to Master"}
	}
	// The worker checks the exact wet duration once the plug-in
	// and downstream inserts report their tails.
	if plan.length > audio.MAX_STEM_SECONDS * RATE {return "Over the 10-minute limit"}
	if task != .Print &&
	   plan.length > PLUGIN_SAMPLE_FRAMES {return plugin_sample_limit(b.scope == .InMix)}
	return ""
}

@(private)
plugin_sample_limit :: proc(in_mix: bool) -> string {
	return "Over 16 MiB. Print mix WAV." if in_mix else PLUGIN_SAMPLE_LIMIT
}

// Align frame counts around a fixed plus sign. The mixer value can be
// seven digits wide on a preview close to the sample limit.
@(private)
plugin_track_timing :: proc(c: ^Canvas, x, y, processor: int, mixer: Maybe(int)) {
	figures(c, {x, y, 44, 24}, fmt.tprint(processor), c.theme.fg, .Small)
	if frames, ok := mixer.(int); ok {
		label(c, {x + 48, y, 13, 24}, "+", c.theme.dim, .Small)
		value := fmt.tprint(frames)
		figures(c, {x + 61, y, len(value) * 7, 24}, value, c.theme.fg, .Small)
	} else {
		label(c, {x + 49, y, 55, 24}, "frames", c.theme.dim, .Small)
	}
}

@(private)
plugin_track_stats :: proc(c: ^Canvas, x, top: int, r: ^Plugin_Reply) {
	y := top + 406
	t := c.theme
	label(c, {x + 17, y, 53, 24}, "Preview", t.dim, .Small)
	figures(
		c,
		{x + 71, y, 42, 24},
		fmt.tprintf("%.3f", f64(r.rendered_frames) / RATE),
		t.fg,
		.Small,
	)
	label(c, {x + 117, y, 12, 24}, "s", t.dim, .Small)
	label(c, {x + 140, y, 51, 24}, "Latency", t.dim, .Small)
	plugin_track_timing(c, x + 191, y, r.latency_frames, r.mix_latency_frames)
	label(
		c,
		{x + 306, y, 44, 24},
		"Tail cap" if r.tail_capped else "Tail",
		t.caution if r.tail_capped else t.dim,
		.Small,
	)
	plugin_track_timing(c, x + 350, y, r.tail_frames, r.mix_tail_frames)
	if r.in_mix != nil {label(c, {x + 470, y, 99, 24}, "FX + mix (frames)", t.dim, .Small)}
}

@(private)
plugin_button :: proc(
	c: ^Canvas,
	a: ^Action,
	b: Box,
	cmd: Plugin_Cmd,
	glyph: Icon,
	title: string,
	enabled: bool,
	primary := false,
) {
	if enabled {
		if action_button(c, b, glyph, title, primary) {a^ = plugin_action(cmd)}
		return
	}
	fill(c, b, c.theme.rule)
	icon(c, {b.x + 6, b.y, 24, b.h}, glyph, c.theme.disabled)
	label(c, {b.x + 34, b.y, b.w - 36, b.h}, title, c.theme.disabled, .Bold)
}

@(private)
plugin_track_draw :: proc(c: ^Canvas, e: ^Editor, a: ^Action, panel: Box, live: Monitor_View) {
	x, y := panel.x + PLUGIN_SPLIT, panel.y
	b, t := &e.plugin, c.theme
	tracks := e.current.project.tracks
	row := model.index(tracks, listen_id(&b.track))
	if tool(c, {x + 13, y + 445, 26, 28}, .Left, false, row > 0) {a^ = plugin_action(.Track, -1)}
	figures(c, {x + 39, y + 445, 22, 28}, fmt.tprint(row + 1), t.fg, .Small)
	label(c, {x + 64, y + 445, 6, 28}, "/", t.soft, .Small)
	label(c, {x + 73, y + 445, 23, 28}, fmt.tprint(len(tracks)), t.dim, .Small)
	if tool(
		c,
		{x + 96, y + 445, 26, 28},
		.Right,
		false,
		row + 1 < len(tracks),
	) {a^ = plugin_action(.Track, 1)}
	print_problem := plugin_track_problem(e, .Print)
	sample_problem := print_problem if b.scope == .Source else plugin_track_problem(e, .Preview)
	if row >= 0 {
		fill(c, {x + 128, y + 447, 3, 24}, track_color(c, row))
		fitted_label(c, {x + 138, y + 439, 118, 20}, tracks[row].name, t.fg, .Bold)
	}
	details := [Track_Scope]string {
		.Solo   = "Post-fader  ·  48 kHz",
		.InMix  = "Through Master",
		.Source = "Before inserts",
	}
	detail := sample_problem if sample_problem != "" else details[b.scope]
	ink := t.caution if sample_problem != "" else t.dim
	shortcuts := [3]string {
		PRIMARY + "5   Post-fader",
		PRIMARY + "6   Post-fader",
		PRIMARY + "8   Pre-insert",
	}
	for name, i in ([3]string{"Solo", "In mix", "Source"}) {
		rect := Box{x + 260 + i * 55, y + 444, 54, 30}
		active := int(b.scope) == i
		hover := over(c, rect)
		if hover {detail, ink = shortcuts[i], t.fg}
		hot := !active && hover
		fill(c, rect, t.focus if active else t.hover if hot else t.bg)
		if active {fill(c, {rect.x, rect.y + 29, rect.w, 1}, t.accent)}
		label(c, rect, name, t.accent if active else t.dim, .Bold, true)
		if hot {a^ = plugin_action(.Scope, i)}
	}
	fitted_label(c, {x + 138, y + 459, 118, 20}, detail, ink, .Small)
	if b.scope == .Source {
		title :=
			"Reprint source" if model.print_index(e.current.project, listen_id(&b.track)) >= 0 else "Print source"
		plugin_button(
			c,
			a,
			source_box(panel),
			.SourcePrint,
			.Freeze,
			title,
			source_problem(e) == "",
			!e.device,
		)
	} else {
		plugin_button(
			c,
			a,
			{x + 434, y + 444, 132, 30},
			.Print,
			.Export,
			"Print mix WAV" if b.scope == .InMix else "Print WAV",
			print_problem == "",
			b.scope == .InMix && !e.device,
		)
		plugin_button(
			c,
			a,
			{x + 317, y + 499, 109, 32},
			.Preview,
			.Play,
			"Preview",
			e.device && sample_problem == "",
		)
	}
	if b.scope != .Solo {
		plugin_listen_button(
			c,
			a,
			{x + 434, y + 499, 132, 32},
			live,
			e.device && print_problem == "" && !edit_busy(e) && !record_busy(e),
		)
		return
	}
	plugin_button(
		c,
		a,
		{x + 434, y + 499, 132, 32},
		.Add,
		.Plus,
		"Add sample",
		sample_problem == "",
		true,
	)
}
