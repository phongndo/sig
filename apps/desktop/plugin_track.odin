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
	plugin_unstage(b)
	b.track = mix_id(tracks[row].id)
	b.status = {}
}

@(private)
plugin_track_problem :: proc(e: ^Editor, task: Plugin_Task) -> string {
	b := &e.plugin
	tracks := e.current.project.tracks
	row := model.index(tracks, listen_id(&b.track))
	if row < 0 {return "Select a track or bus with the arrows."}
	if tracks[row].muted {return "Track muted"}
	plan := e.current.plan
	if plan == nil || plan.length <= 0 {return "No playable arrangement"}
	// A saved-project print ignores temporary listening filters. Only
	// use the editor's routing mask if it reflects the saved mix.
	if e.listen.bus.n == 0 && len(e.listen.lanes) == 0 {
		active := plan.routing.bus_active[row] if plan.routing != nil else plan.source_audible[row]
		if !active {return "No active route to Master"}
	}
	// Master inserts are excluded, so the plan's final tail is not a
	// reliable predictor. The child also checks the exact wet length.
	if plan.length > audio.MAX_STEM_SECONDS * RATE {return "Exceeds the 10-minute limit"}
	if task != .Print && plan.length > PLUGIN_SAMPLE_FRAMES {return PLUGIN_SAMPLE_LIMIT}
	return ""
}

@(private)
plugin_track_stats :: proc(c: ^Canvas, x, top: int, r: ^Plugin_Reply) {
	y := top + 406
	t := c.theme
	label(c, {x + 17, y, 53, 24}, "Preview", t.dim, .Small)
	figures(
		c,
		{x + 71, y, 62, 24},
		fmt.tprintf("%.3f", f64(r.rendered_frames) / RATE),
		t.fg,
		.Small,
	)
	label(c, {x + 137, y, 16, 24}, "s", t.dim, .Small)
	label(c, {x + 175, y, 54, 24}, "Latency", t.dim, .Small)
	figures(c, {x + 229, y, 52, 24}, fmt.tprint(r.latency_frames), t.fg, .Small)
	label(c, {x + 286, y, 55, 24}, "frames", t.dim, .Small)
	label(c, {x + 374, y, 48, 24}, "Tail", t.dim, .Small)
	figures(c, {x + 422, y, 56, 24}, fmt.tprint(r.tail_frames), t.fg, .Small)
	label(
		c,
		{x + 482, y, 82, 24},
		"frames · cap" if r.tail_capped else "frames",
		t.caution if r.tail_capped else t.dim,
		.Small,
	)
}

@(private)
plugin_track_button :: proc(
	c: ^Canvas,
	a: ^Action,
	b: Box,
	cmd: Plugin_Cmd,
	glyph: Icon,
	title: string,
	enabled: bool,
) {
	if enabled {
		if action_button(c, b, glyph, title, cmd == .Add) {a^ = plugin_action(cmd)}
		return
	}
	fill(c, b, c.theme.rule)
	icon(c, {b.x + 6, b.y, 24, b.h}, glyph, c.theme.disabled)
	label(c, {b.x + 34, b.y, b.w - 36, b.h}, title, c.theme.disabled, .Bold)
}

@(private)
plugin_track_draw :: proc(c: ^Canvas, e: ^Editor, a: ^Action, panel: Box) {
	x, y := panel.x + PLUGIN_SPLIT, panel.y
	b, t := &e.plugin, c.theme
	tracks := e.current.project.tracks
	row := model.index(tracks, listen_id(&b.track))
	if tool(c, {x + 13, y + 445, 26, 28}, .Left, false, row > 0) {a^ = plugin_action(.Track, -1)}
	figures(c, {x + 42, y + 445, 28, 28}, fmt.tprint(row + 1), t.fg, .Body)
	label(c, {x + 74, y + 445, 8, 28}, "/", t.soft, .Small)
	label(c, {x + 86, y + 445, 28, 28}, fmt.tprint(len(tracks)), t.dim, .Body)
	if tool(
		c,
		{x + 116, y + 445, 26, 28},
		.Right,
		false,
		row + 1 < len(tracks),
	) {a^ = plugin_action(.Track, 1)}
	print_problem := plugin_track_problem(e, .Print)
	sample_problem := plugin_track_problem(e, .Add)
	if row >= 0 {
		fill(c, {x + 154, y + 447, 3, 24}, track_color(c, row))
		fitted_label(c, {x + 165, y + 439, 257, 20}, tracks[row].name, t.fg, .Bold)
	}
	detail := "Post-fader   ·   48 kHz   ·   Stereo"
	if sample_problem != "" {detail = sample_problem}
	fitted_label(
		c,
		{x + 165, y + 459, 262, 20},
		detail,
		t.caution if sample_problem != "" else t.dim,
		.Small,
	)
	plugin_track_button(
		c,
		a,
		{x + 434, y + 444, 132, 30},
		.Print,
		.Export,
		"Print WAV",
		print_problem == "",
	)
	plugin_track_button(
		c,
		a,
		{x + 317, y + 499, 109, 32},
		.Preview,
		.Play,
		"Preview",
		e.device && sample_problem == "",
	)
	plugin_track_button(
		c,
		a,
		{x + 434, y + 499, 132, 32},
		.Add,
		.Plus,
		"Add sample",
		sample_problem == "",
	)
}
