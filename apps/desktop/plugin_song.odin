package main

import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:strings"
import "core:sync"

@(private)
Song_Print :: enum {
	Place,
	Freeze,
	Stem,
	Mix,
}

// Scored playback follows the clip destination even if a different mixer
// strip is selected. The isolated stem never needs the backing files.
@(private)
plugin_song_problem :: proc(e: ^Editor, mode: Song_Print) -> string {
	b := &e.plugin
	if !plugin_current(e) {return "Reopen Plug-ins to use the new revision."}
	if edit_busy(e) ||
	   record_busy(e) ||
	   e.swap.active {return "Finish the current take or edit first."}
	if mode == .Mix {return plugin_track_problem(e, .Print)}
	p := e.current.project
	track, lane := plugin_audition_track(b), plugin_audition_lane(b)
	if model.index(p.tracks, track) < 0 {return "Select a MIDI track."}
	if mode == .Freeze {return freeze_problem(e)}
	if mode == .Place {
		if i := model.freeze_index(p, track, lane); i >= 0 && !p.freezes[i].bypassed {
			return "Bypass or thaw this lane before adding another copy."
		}
	}
	return ""
}

@(private)
plugin_song_print :: proc(e: ^Editor, mode: Song_Print) {
	b := &e.plugin
	if b.input != .Song || !plugin_can_listen(b) || b.job != nil || !plugin_number_done(b) {return}
	if monitor_view(e).active {
		notice(&b.status, "Stop listening before printing.", true)
		return
	}
	if why := plugin_song_problem(e, mode); why != "" {notice(&b.status, why, true); return}
	job := plugin_configure(b, .Print)
	if job == nil {return}
	if mode == .Freeze {
		if job.settings != "" {
			plugin_release(job)
			notice(&b.status, FREEZE_CHANGED, true)
			return
		}
		// Borrow the recalled identity alongside the exact same state bytes.
		// The page remains alive until the job has joined.
		job.freeze_lane, job.preset = true, b.page.preset
	}
	{
		context.allocator = vm.arena_allocator(&job.arena)
		job.track = strings.clone(plugin_audition_track(b))
		job.lane = strings.clone(plugin_audition_lane(b))
		job.root = strings.clone(e.root)
		job.inode, job.modified, job.revision = e.inode, e.modified, e.current.revision
		job.in_mix, job.place_lane = mode == .Mix, mode == .Place || mode == .Freeze
		track := e.current.project.tracks[model.index(e.current.project.tracks, job.track)]
		job.filename = plugin_filename(track.name, b.page.reply.name)
		if job.in_mix {job.filename = fmt.aprintf("mix-%s", job.filename)}
	}
	plugin_unstage(b)
	plugin_launch(e, job)
}

// A stem has already been published without overwrite. Only add that exact
// file to the exact revision the musician heard. A failed placement keeps
// the WAV intact and leaves the MIDI and plug-in controls alone.
@(private)
plugin_song_place :: proc(e: ^Editor, job: ^Plugin_Job) {
	b := &e.plugin
	why := plugin_song_problem(e, .Freeze if job.freeze_lane else .Place)
	if why == "" &&
	   (b.input != .Song ||
			   sync.atomic_load(&job.cancel) ||
			   (job.freeze_lane && (job.preset != b.page.preset || job.settings != "")) ||
			   job.in_mix ||
			   !job.place_lane ||
			   job.root != e.root ||
			   job.revision != e.current.revision ||
			   job.track != plugin_audition_track(b) ||
			   job.lane != plugin_audition_lane(b) ||
			   job.printed_stamp == {} ||
			   job.saved == "") {
		why = "Cannot verify the WAV or its destination."
	}
	if why == "" && job.reply.clipped_frames > 0 {
		why = fmt.tprintf("%d clipped frames. Reduce instrument gain.", job.reply.clipped_frames)
	}
	if why != "" {
		notice(&b.status, fmt.tprintf("%s Kept %s", why, job.saved), true)
		return
	}
	path := fmt.tprintf("%s/%s", e.root, job.saved)
	if job.freeze_lane {freeze_attach(e, job, path); return}
	record_retain(e)
	e.recorder.track = mix_id(job.track)
	placement_start(e, path, stamp = job.printed_stamp)
	if e.recorder.job != nil {plugin_close(e)} else {b.status = e.report}
}

@(private)
plugin_song_draw :: proc(c: ^Canvas, e: ^Editor, a: ^Action, panel: Box, live: Monitor_View) {
	b, t := &e.plugin, c.theme
	x, y := panel.x + PLUGIN_SPLIT, panel.y + 444
	p := e.current.project
	row := model.index(p.tracks, plugin_audition_track(b))
	source := plugin_source(e)
	if row < 0 || source < 0 {return}
	fill(c, {x + 16, y + 3, 3, 24}, track_color(c, row))
	fitted_label(c, {x + 27, y - 5, 118, 21}, p.tracks[row].name, t.fg, .Bold)
	line := fmt.tprintf(
		"Ch %d   %s",
		model.export_channel(p.tracks[row]),
		sample_name(p.samples[source].name),
	)
	fitted_label(c, {x + 27, y + 15, 118, 20}, line, t.dim, .Small)
	dry := !live.active && plugin_song_problem(e, .Stem) == ""
	mix := plugin_song_problem(e, .Mix) == ""
	plugin_button(
		c,
		a,
		{x + 154, y, 108, 30},
		.Add,
		.Plus,
		"Add audio",
		dry && plugin_song_problem(e, .Place) == "",
	)
	plugin_button(c, a, {x + 268, y, 73, 30}, .Stem, .Export, "Stem", dry)
	plugin_button(c, a, {x + 347, y, 81, 30}, .Print, .Export, "Mix", !live.active && mix)
	plugin_listen_button(c, a, {x + 434, y, 132, 30}, live, e.device && mix)
	if !live.active && b.job == nil {freeze_button(c, e, a, panel)}
}

@(private)
plugin_song_hint :: proc(c: ^Canvas, e: ^Editor, panel: Box) {
	issue := plugin_song_problem(e, .Mix)
	x, y := panel.x + PLUGIN_SPLIT, panel.y + 444
	hint :=
		PRIMARY +
		"Enter   Add audio     ·     " +
		PRIMARY +
		"Shift Enter   Print mix     ·     " +
		PRIMARY +
		"2   Play live"
	if over(c, freeze_box(panel)) {
		issue = plugin_song_problem(e, .Freeze)
		hint = "Replace this lane’s instrument with a pre-fader print. Keep the editable MIDI."
	} else if over(c, {x + 154, y, 108, 30}) {
		issue = plugin_song_problem(e, .Place)
		hint = "Layer a stem on this track at bar 1. Keep the MIDI. Undo removes the audio."
	} else if over(c, {x + 268, y, 73, 30}) {
		issue = plugin_song_problem(e, .Stem)
		hint = "Save just this instrument before track effects and fader, starting at bar 1."
	} else if over(c, {x + 347, y, 81, 30}) {
		hint = "Save the full song with this instrument, the other tracks and mixer effects."
	} else if over(c, {x + 434, y, 132, 30}) {
		if !e.device {issue = "Choose an audio output to listen."}
		hint = "Listen from bar 1. " + PRIMARY + "B mutes just the instrument."
	} else if issue == "" && !e.device {
		hint = "Render offline, or choose an audio output to listen."
	}
	fitted_label(
		c,
		{panel.x + 17, panel.y + 492, 548, 43},
		issue if issue != "" else hint,
		c.theme.caution if issue != "" else c.theme.dim,
		.Caption,
	)
}
