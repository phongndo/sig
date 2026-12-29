package main

import "../../src/model"

// The clip, rather than a previously selected mixer strip, identifies
// the destination. A Song pass includes the other clips on that lane.
@(private)
plugin_song_draw :: proc(c: ^Canvas, e: ^Editor, a: ^Action, panel: Box, live: Monitor_View) {
	b, t := &e.plugin, c.theme
	x, y := panel.x + PLUGIN_SPLIT, panel.y + 444
	p := e.current.project
	row := model.index(p.tracks, plugin_audition_track(b))
	source := plugin_source(e)
	if row < 0 || source < 0 {return}
	fill(c, {x + 16, y + 3, 3, 24}, track_color(c, row))
	fitted_label(c, {x + 27, y - 5, 178, 21}, p.tracks[row].name, t.fg, .Bold)
	fitted_label(c, {x + 27, y + 15, 178, 20}, sample_name(p.samples[source].name), t.dim, .Small)
	icon(c, {x + 218, y, 28, 30}, .Mix, t.dim)
	label(c, {x + 252, y - 5, 170, 21}, "Full mix", t.fg, .Bold)
	label(c, {x + 252, y + 15, 170, 20}, "From bar 1", t.dim, .Small)
	plugin_listen_button(
		c,
		a,
		{x + 434, y, 132, 30},
		live,
		e.device && plugin_track_problem(e, .Print) == "" && !edit_busy(e) && !record_busy(e),
	)
}

@(private)
plugin_song_hint :: proc(c: ^Canvas, e: ^Editor, panel: Box) {
	issue := plugin_track_problem(e, .Print)
	if !e.device {issue = "Choose an audio output to listen."}
	if record_busy(e) {issue = "Finish the current take first."}
	if issue == "" && edit_busy(e) {issue = "Waiting for the current edit."}
	hint :=
		PRIMARY +
		"B   Mute instrument     ·     " +
		PRIMARY +
		"3   Lane     ·     " +
		PRIMARY +
		"2   Note"
	label(
		c,
		{panel.x + 17, panel.y + 492, 552, 43},
		issue if issue != "" else hint,
		c.theme.caution if issue != "" else c.theme.dim,
		.Caption,
	)
}
