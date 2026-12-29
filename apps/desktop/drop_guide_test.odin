package main

import "../../src/midi"
import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import s "vendor:sdl3"

@(test)
drop_layer_projection :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	tracks: [9]model.Track
	for &track, i in tracks {track.id = fmt.tprintf("row%d", i)}
	e.current = &e.slots[0]
	e.current.project = &model.Project{tracks = tracks[:]}
	e.nav.timeline = {130, 3360}
	g := &e.space.geometry
	g.visible[.Arrangement] = true
	g.panel_rects[.Arrangement] = {87, 215, GUTTER + 840 + PAD, 199}
	x, y := 87 + GUTTER + 150, 215 + 60
	// A partial first row and a partial fourth. A fresh wheel packet
	// since the last paint must not shift the destination on contact.
	wheel_rows(e, .Arrangement, -1.25, 10, true)
	advance_rows(&Canvas{}, e, &e.nav.tracks, 10)
	wheel_rows(e, .Arrangement, -6, 11, true)
	for at, i in ([4]int{0, 30, 31, 138}) {
		expected := [4]int{0, 0, 1, 3}
		cue := file_target(e, x, y + at, false, true)
		testing.expect(t, cue.track == mix_id(tracks[expected[i]].id) && cue.tick == 730)
	}
	testing.expect_value(t, e.nav.tracks.motion.offset, 12.5)
	testing.expect(t, !file_target(e, x, y + 139, true, true).valid)
	testing.expect(t, !file_target(e, x - 151, y, true, true).valid)
	testing.expect(t, !file_target(e, x + 690, y, true, true).valid)
	testing.expect(t, file_target(e, x, y - 1, true, true).track.n == 0)
	e.automation.open = true
	testing.expect(t, file_target(e, x, y + 138, true, true).track.n == 0)
	e.automation.open = false
	e.nav.tracks = {}
	e.first_track = 0
	e.current.project.tracks = tracks[:1]
	testing.expect(t, file_target(e, x, y + 86, true, true).track.n == 0)
	e.file_target = file_target(e, x, y, false)
	testing.expect(t, e.file_target.track.n == 0 && !e.file_target.snapped)
	testing.expect(t, update_file_guide(e, true, true))
	testing.expect(
		t,
		e.file_target.track == mix_id("row0") &&
		e.file_target.snapped &&
		e.file_target.tick == 960,
	)
	testing.expect(t, !update_file_guide(e, true, true))
	// A change from a concurrent reload cannot silently retarget a file.
	e.current.project.tracks = tracks[1:2]
	testing.expect(t, update_file_guide(e, true, true) && e.file_target.stale)
	testing.expect(t, !update_file_guide(e, true, true))
	testing.expect(
		t,
		drop_on_timeline(e, "tone.wav", x, y, true, true) && e.error && !record_busy(e),
	)
	testing.expect(t, file_target(e, x, y + 1, true, true).track == mix_id("row1"))
	testing.expect(t, update_file_guide(e, false, false) && !e.file_target.stale)
}

@(test)
drop_layer_import :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-layer-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	wav := fmt.tprintf("%s/tone.wav", dir)
	edit(e, `{"op":"track.create","id":"room","name":"Room"}`)
	g := &e.space.geometry
	g.visible[.Arrangement] = true
	g.panel_rects[.Arrangement] = {70, 162, GUTTER + 840 + PAD, 240}
	x, y := 70 + GUTTER + 150, 162 + 60 + 98
	view := Time_Window{130, 3360}
	e.nav.timeline = view
	base := e.current.revision
	if !testing.expect(
		t,
		drop_on_timeline(e, wav, x, y, true, true) && wait_placement(e) && !e.error,
		string(e.hint[:e.hint_size]),
	) {return}
	p := e.current.project
	testing.expect(
		t,
		e.current.revision == base + 1 && len(p.tracks) == 2 && len(p.audio_clips) == 1,
	)
	testing.expect(t, e.grid.clip.track == "room" && e.grid.clip.tick == 960)
	dispatch(e, {op = .Undo})
	testing.expect(
		t,
		len(e.current.project.tracks) == 2 &&
		len(e.current.project.audio_clips) == 0 &&
		os.exists(wav),
	)

	// A save and later navigation cannot change the captured ID or tick.
	e.writes.enabled = true
	dispatch(e, {op = .Tempo, delta = 1})
	e.nav.timeline = view
	if !testing.expect(t, edit_busy(e) && drop_on_timeline(e, wav, x, y, false, true)) {return}
	testing.expect(
		t,
		e.writes.import_file.track == mix_id("room") && e.writes.import_file.tick == 730,
	)
	e.nav.timeline = {}
	e.first_track = 0
	finish_edits(e)
	e.writes.enabled = false
	if !testing.expect(t, wait_placement(e) && !e.error, string(e.hint[:e.hint_size])) {return}
	testing.expect(
		t,
		e.grid.clip.track == "room" &&
		e.grid.clip.tick == 730 &&
		len(e.current.project.tracks) == 2,
	)
	dispatch(e, {op = .Undo})

	// Plain audio and even modified MIDI drops create separate tracks.
	e.nav.timeline = view
	if !testing.expect(t, drop_on_timeline(e, wav, x, y) && wait_placement(e) && !e.error) {return}
	testing.expect(
		t,
		len(e.current.project.tracks) == 3 &&
		e.grid.clip.track != "room" &&
		e.grid.clip.tick == 730,
	)
	dispatch(e, {op = .Undo})
	mid := fmt.tprintf("%s/One.MIDI", dir)
	if !write_single_note(t, mid) {return}
	e.nav.timeline = view
	if !testing.expect(
		t,
		drop_on_timeline(e, mid, x, y, true, true) && !e.error,
		string(e.hint[:e.hint_size]),
	) {return}
	testing.expect(
		t,
		len(e.current.project.tracks) == 3 &&
		e.grid.clip.track != "room" &&
		e.grid.clip.tick == 960 &&
		e.grid.clip.muted &&
		!e.grid.track.muted &&
		e.view == .Roll,
	)
	// A muted transcript over a take exports its played notes, never the
	// C4 note used internally to trigger the audio clip.
	import_audio(e, wav, 0, mix_id("room"))
	if !testing.expect(t, wait_placement(e) && !e.error) {return}
	testing.expect(t, command_item(e, .FileExportMidi).enabled)
	dispatch(e, {op = .ExportMidi})
	finish_export(e, true)
	{
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		hint := string(e.hint[:e.hint_size])
		suffix := "   ·   Skipped 1 audio clip"
		if !testing.expect(t, !e.error && strings.has_suffix(hint, suffix), hint) {return}
		rel := strings.trim_suffix(strings.trim_prefix(hint, "Exported   "), suffix)
		data, read_err := os.read_entire_file(fmt.tprintf("%s/%s", e.root, rel), context.allocator)
		if !testing.expect(t, read_err == nil) {return}
		score, why := midi.decode(data)
		if !testing.expect(t, why == "" && len(score.tracks) == 1, why) {return}
		notes := score.tracks[0].notes
		if !testing.expect_value(t, len(notes), 1) {return}
		testing.expect_value(t, notes[0], midi.Note{960, 60, 90, 960})
	}
	dispatch(e, {op = .Undo})
	dispatch(e, {op = .Undo})
	testing.expect(t, len(e.current.project.tracks) == 2 && len(e.current.project.clips) == 1)

	// Undo the tempo, then queue the file behind removal of its destination.
	dispatch(e, {op = .Undo})
	e.writes.enabled = true
	dispatch(e, {op = .Undo})
	if !testing.expect(t, edit_busy(e) && drop_on_timeline(e, wav, x, y, false, true)) {return}
	finish_edits(e)
	testing.expect(t, e.error && !record_busy(e) && e.writes.import_file.path == "")
	testing.expect(
		t,
		len(e.current.project.tracks) == 1 && len(e.current.project.audio_clips) == 0,
	)
}

@(private = "file")
write_single_note :: proc(t: ^testing.T, path: string) -> bool {
	note :=
		"MThd\x00\x00\x00\x06\x00\x00\x00\x01\x00\x60" +
		"MTrk\x00\x00\x00\x0c\x00\x90\x3c\x5a\x60\x80\x3c\x00\x00\xff\x2f\x00"
	return testing.expect(t, os.write_entire_file(path, note) == nil)
}

@(test)
assign_muted_transcript :: proc(t: ^testing.T) {
	root, err := os.mkdir_temp("", "sig-assign-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(root); delete(root)}
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, root) {return}
	defer close_editor(e)
	mid := fmt.tprintf("%s/one.mid", root)
	if !write_single_note(t, mid) {return}
	import_audio(e, fmt.tprintf("%s/tone.wav", root), 0)
	if !testing.expect(t, wait_placement(e) && !e.error) {return}
	testing.expect(t, !command_item(e, .SoundsCompare).enabled)
	if !testing.expect_value(t, e.grid.row, 1) {return}
	import_score(e, mid)
	if !testing.expect(t, !e.error && e.grid.clip.muted, string(e.hint[:e.hint_size])) {return}
	testing.expect(t, strings.contains(string(e.hint[:e.hint_size]), "recording"))
	testing.expect(t, command_item(e, .SoundsCompare).enabled)
	base := e.current.revision
	for accept in ([2]bool{false, true}) {
		e.device = !accept // also exercise offline assignment
		key_event(e, {key = s.K_S})
		if !testing.expect(t, e.swap.active && e.swap.silent) {return}
		key_event(e, {key = s.K_UP})
		testing.expect(t, e.swap.selected_b && e.swap.target == 0 && e.swap.variant == nil)
		key_event(e, {key = s.K_A})
		testing.expect(t, !e.swap.selected_b)
		key_event(e, {key = s.K_B})
		testing.expect(t, e.swap.selected_b && !transport_running(&e.rt))
		key_event(e, {key = s.K_RETURN if accept else s.K_ESCAPE})
		testing.expect(t, !e.swap.active && e.grid.clip.muted && !transport_running(&e.rt))
		testing.expect(t, e.current.revision == base + int(accept))
		row := 0 if accept else 1
		testing.expect_value(t, e.grid.pattern.notes[0].sample, e.current.project.samples[row].id)
	}
	dispatch(e, {op = .Undo})
	testing.expect_value(t, e.grid.pattern.notes[0].sample, e.current.project.samples[1].id)
	testing.expect(t, e.grid.clip.muted)
	// Loading a replacement focuses its own empty row. The unambiguous
	// muted source can be reassigned without first finding it again.
	drop(e, fmt.tprintf("%s/tone.wav", root))
	if !testing.expect_value(t, e.grid.row, 2) {return}
	begin_swap(e)
	testing.expect(t, e.swap.silent && e.swap.source == 1 && e.swap.selected_b)
	keep_swap(e)
	testing.expect_value(t, e.grid.pattern.notes[0].sample, e.current.project.samples[2].id)
	testing.expect(t, e.grid.clip.muted && !transport_running(&e.rt))
}
