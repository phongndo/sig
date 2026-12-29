package main

import "../../src/model"
import "core:fmt"
import "core:sync"

PRINT_CHANGED :: "Controls changed. Save a new preset or recall the original."

@(private)
print_target :: proc(p: ^model.Project, id: string) -> string {
	if model.index(p.tracks, id) < 0 {return "Select a source track."}
	for r in p.routes {if r.destination == id {return "Choose a track without incoming routes or sends."}}
	return ""
}

// Frame-time checks use only the immutable project and recalled page.
// The worker compares the actual state and manifest before running the effect.
@(private)
source_problem :: proc(e: ^Editor) -> string {
	b := &e.plugin
	if !plugin_current(e) {return "Reopen Plug-ins to use the new revision."}
	if b.input != .Track ||
	   b.scope != .Source ||
	   !plugin_ready(b) ||
	   !b.page.reply.has_audio_input {
		return "Choose an effect and Track → Source   ·   " + PRIMARY + "8"
	}
	if edit_busy(e) ||
	   record_busy(e) ||
	   e.swap.active {return "Finish the current take or edit first."}
	if monitor_view(e).active {return "Stop listening before printing."}
	if len(e.current.validated.manifest) == 0 {return "Reload the project before printing."}
	p := e.current.project
	id := listen_id(&b.track)
	if why := print_target(p, id); why != "" {return why}
	if len(p.prints) >= model.MAX_PRINTS &&
	   model.print_index(p, id) < 0 {return "Remove a source print first. The project has 16."}
	page := b.page
	row := model.index(p.plugin_presets, page.preset.id)
	if row >= 0 {
		v := p.plugin_presets[row]
		if page.reply.id == v.class_id &&
		   page.reply.format == v.format &&
		   page.preset.sha256 == v.sha256 &&
		   len(page.state) == v.bytes &&
		   v.bytes > 0 {
			if b.overrides != 0 {return PRINT_CHANGED}
			return ""
		}
	}
	return PRIMARY + "Shift S   Save preset   ·   " + PRIMARY + "P   Recall a project preset"
}

@(private)
attach_source :: proc(e: ^Editor, job: ^Plugin_Job) {
	b := &e.plugin
	why := source_problem(e)
	if why == "" &&
	   (!job.source_print ||
			   sync.atomic_load(&job.cancel) ||
			   job.preset != b.page.preset ||
			   job.path != b.page.path ||
			   job.parameter_serial != b.parameter_serial ||
			   job.root != e.root ||
			   job.revision != e.current.revision ||
			   job.track != listen_id(&b.track) ||
			   job.printed_stamp == {} ||
			   job.saved == "" ||
			   plugin_validate(job) != "") {
		why = "Cannot verify source print. Try again."
	}
	if why != "" {notice(&b.status, fmt.tprintf("%s  Kept %s", why, job.saved), true); return}
	args := encode(struct {
		track, preset, path, media_sha256: string,
		expected_revision:                 int,
	} {
		job.track,
		job.preset.id,
		fmt.tprintf("%s/%s", e.root, job.saved),
		job.reply.media_sha256,
		job.revision,
	})
	if !submit_edit(
		e,
		"track_print",
		args,
		stamp = job.printed_stamp,
	) {b.status = e.report; return}
	plugin_close(e)
	on_edited(e, true, proc(e: ^Editor, _: bool) {
		notice(e, "Source printed   ·   Original clips kept   ·   Mixer → FX → Source print")
	})
}

@(private)
source_box :: proc(panel: Box) -> Box {
	return {panel.x + PLUGIN_SPLIT + 434, panel.y + 444, 132, 30}
}

@(private)
source_footer :: proc(c: ^Canvas, e: ^Editor, panel: Box) {
	b := &e.plugin
	first, second :=
		"Listen in the full mix   ·   Before native inserts, fader and sends", source_problem(e)
	ink := c.theme.fg
	if second == "" {second = PRIMARY + "Shift F   Print source   ·   Original clips kept"}
	if b.status.hint_size > 0 {
		first = string(b.status.hint[:b.status.hint_size])
		if b.status.error {ink = c.theme.warn}
	}
	if over(c, source_box(panel)) && !b.status.error {
		first = "Print the original track with this effect   ·   48 kHz stereo"
	} else if !e.device && b.status.hint_size == 0 {
		first = "Listen needs audio output. Printing works offline."
	}
	fitted_label(c, {panel.x + 16, panel.y + 496, 554, 19}, first, ink, .Caption)
	fitted_label(c, {panel.x + 16, panel.y + 515, 554, 19}, second, c.theme.dim, .Small)
}
