package main

import "../../src/model"
import "core:fmt"
import "core:sync"

PRINT_CHANGED :: "Controls changed. Recall the preset or save a new one and recall it."

@(private)
print_target :: proc(p: ^model.Project, id: string) -> string {
	if model.index(p.tracks, id) < 0 {return "Select a source track."}
	for r in p.routes {if r.destination == id {return "Choose a track without incoming routes or sends."}}
	if len(p.prints) >= model.MAX_PRINTS &&
	   model.print_index(p, id) < 0 {return "Remove a source print first. The project has 16."}
	return ""
}

// Frame-time checks use only the immutable project and recalled page.
// The worker compares the actual state and manifest before running the effect.
@(private)
source_problem :: proc(e: ^Editor) -> string {
	b := &e.plugin
	if !plugin_current(e) {return "Reopen Plug-ins to use the new revision."}
	if b.input != .Track || b.in_mix || !plugin_ready(b) || !b.page.reply.has_audio_input {
		return "Choose an effect and Track → Solo."
	}
	if edit_busy(e) ||
	   record_busy(e) ||
	   e.swap.active {return "Finish the current take or edit first."}
	if monitor_view(e).active {return "Stop listening before printing."}
	if len(e.current.validated.manifest) == 0 {return "Reload the project before printing."}
	p := e.current.project
	id := listen_id(&b.track)
	if why := print_target(p, id); why != "" {return why}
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
	return PRIMARY + "P   Recall a saved effect preset from this project."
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
	return {panel.x + 426, panel.y + 499, 154, 32}
}

@(private)
source_footer :: proc(c: ^Canvas, e: ^Editor, a: ^Action, panel: Box, live: Monitor_View) {
	b := &e.plugin
	box := source_box(panel)
	hot := over(c, box)
	why := source_problem(e)
	enabled := why == ""
	button := "Print source"
	if model.print_index(e.current.project, listen_id(&b.track)) >= 0 {button = "Reprint source"}
	plugin_button(c, a, box, .SourcePrint, .Freeze, button, enabled, true)
	left := panel.x + 16
	hybrid := b.page.reply.has_note_input
	if hybrid && !hot && !b.status.error {
		plugin_live_draw(c, e, a, panel, live, true)
		left = panel.x + PLUGIN_SPLIT + 12
	}
	width := box.x - left - 8
	top, bottom := Box{left, box.y - 3, width, 19}, Box{left, box.y + 15, width, 19}
	first, second :=
		"Before inserts   ·   Original clips kept", PRIMARY + "Shift F   Print at 48 kHz"
	ink := c.theme.fg
	if b.status.error && b.status.hint_size > 0 {
		// A failed print returns under the pointer that launched it.
		// Keep the failure visible even before the next mouse motion.
		first, ink = string(b.status.hint[:b.status.hint_size]), c.theme.warn
		second = "Original clips kept   ·   Alt ← →   Change track"
	} else if hot {
		first = "Print the original source before native inserts at 48 kHz"
		second = "Fader, pan, sends and inserts stay live   ·   " + PRIMARY + "Shift F"
		if button ==
		   "Reprint source" {first = "Replace this print from the original clips at 48 kHz"}
		if !enabled {first, second, ink = why, "Source print   ·   48 kHz before inserts", c.theme.caution}
	} else if b.status.hint_size > 0 {
		first = string(b.status.hint[:b.status.hint_size])
		if hybrid {second = PRIMARY + "Shift F"} else if !enabled {second = why}
	} else if hybrid {
		first, second = "Before inserts", PRIMARY + "Shift F"
	} else if !enabled {
		first, second =
			why,
			"Alt ← →   Track   ·   " +
			PRIMARY +
			"6   In mix   ·   " +
			PRIMARY +
			"Shift Enter   Print WAV"
	} else {
		first = fmt.tprintf("%s   ·   Before inserts", b.page.preset.name)
		second = PRIMARY + "Shift F   Print source   ·   " + PRIMARY + "Shift Enter   Print WAV"
	}
	fitted_label(c, top, first, ink, .Caption)
	fitted_label(c, bottom, second, c.theme.dim, .Small)
}
