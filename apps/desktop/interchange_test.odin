package main

import "../../src/audio"
import "../../src/model"
import "core:bytes"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import s "vendor:sdl3"

@(test)
drop_guide_meter :: proc(t: ^testing.T) {
	e: Editor
	e.grid.meter = {7, 8}
	e.nav.timeline = {130, 3360}
	g := &e.space.geometry
	g.visible[.Arrangement] = true
	g.panel_rects[.Arrangement] = {30, 120, GUTTER + 840 + PAD, 320}
	x, y := 30 + GUTTER, 120 + TABS
	testing.expect_value(t, file_target(&e, x, y, true).tick, 480)
	testing.expect_value(t, file_target(&e, x + 150, y, true).tick, 960)
	testing.expect_value(t, file_target(&e, x + 839, y, true).tick, 3360)
	e.settings.current.clip_snap = {'b', 'a', 'r', 0}
	testing.expect_value(t, file_target(&e, x, y, true).tick, 3360)
	e.settings.current.clip_snap = {'o', 'f', 'f', 0}
	free := file_target(&e, x + 10, y, true)
	testing.expect(t, free.valid && !free.snapped && free.tick == 170)
	g.visible[.Arrangement] = false
	testing.expect(t, !file_target(&e, x, y, true).valid)
}

@(test)
desktop_midi_interchange :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-midi-ui-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)

	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)

	// Build an original staggered chord with explicit durations in ticks.
	pat, s0 := e.grid.pattern.id, e.current.project.samples[0].id
	chord := [3][4]int{{240, 60, 96, 720}, {480, 64, 104, 960}, {960, 67, 112, 1440}}
	b := strings.builder_make(context.temp_allocator)
	for n, i in chord {
		if i > 0 {strings.write_byte(&b, ',')}
		strings.write_string(&b, encode(struct {
				op, id, pattern, sample:       string,
				tick, key, velocity, duration: int,
			}{"note.insert", fmt.tprintf("c%d", i), pat, s0, n[0], n[1], n[2], n[3]}))
	}
	edit(&e, strings.to_string(b))
	if !testing.expect(t, !e.error && len(e.grid.pattern.notes) == 3) {return}

	// Export MIDI asynchronously and verify SMF output cannot be overwritten.
	dispatch(&e, {op = .ExportMidi})
	finish_export(&e, true)
	hint := string(e.hint[:e.hint_size])
	ok_hint := strings.has_prefix(hint, "Exported   renders/") && strings.has_suffix(hint, ".mid")
	if !testing.expect(t, !e.error && ok_hint, hint) {return}
	rel := strings.trim_prefix(hint, "Exported   ")
	mid_path := fmt.tprintf("%s/%s", e.root, rel)
	exported, rerr := os.read_entire_file(mid_path, context.allocator)
	ok_smf := rerr == nil && len(exported) > 14 && string(exported[:4]) == "MThd"
	if !testing.expect(t, ok_smf) {return}
	defer delete(exported)

	name := strings.trim_prefix(rel, "renders/")
	dup_args := encode(struct {
		output:            string,
		expected_revision: int,
	}{name, e.current.revision})
	testing.expect(t, !request(&e, "midi_export", dup_args))
	testing.expect_value(t, string(e.hint[:e.hint_size]), "file exists or cannot publish file")
	if after, aerr := os.read_entire_file(mid_path, context.allocator); aerr == nil {
		defer delete(after)
		testing.expect(t, bytes.equal(exported, after))
	} else {testing.expect(t, false)}

	// Add and select a second sound, change tempo, then drop uppercase .MIDI.
	wav2 := fmt.tprintf("%s/lead.wav", dir)
	wav_bytes := audio.fixture()
	defer delete(wav_bytes)
	if !testing.expect(t, os.write_entire_file(wav2, wav_bytes) == nil) {return}
	drop(&e, wav2)
	ok_wav := !e.error && len(e.current.project.samples) == 2 && e.grid.row == 1
	if !testing.expect(t, ok_wav) {return}
	dispatch(&e, {op = .Tempo, delta = 12})
	testing.expect_value(t, e.current.project.tempo_milli, 132_000)

	upper_midi := fmt.tprintf("%s/CHORD.MIDI", dir)
	if !testing.expect(t, os.write_entire_file(upper_midi, exported) == nil) {return}
	rev, tracks := e.current.revision, len(e.current.project.tracks)
	drop(&e, upper_midi)
	ok_imp := !e.error && e.view == .Roll && e.current.revision == rev + 1
	if !testing.expect(t, ok_imp && len(e.current.project.tracks) == tracks + 1) {return}
	s1 := e.current.project.samples[1].id
	testing.expect_value(t, e.current.project.tempo_milli, 132_000)
	testing.expect_value(t, e.grid.clip.tick, 0)
	if testing.expect_value(t, len(e.grid.pattern.notes), len(chord)) {
		for n, i in chord {
			got := e.grid.pattern.notes[i]
			match := got.sample == s1 && got.tick == n[0] && got.key == n[1]
			testing.expect(t, match && got.velocity == n[2] && got.duration == n[3])
		}
	}

	// Undo removes the import atomically; invalid .MIDI is rejected without side effects.
	dispatch(&e, {op = .Undo})
	testing.expect(t, len(e.current.project.tracks) == tracks && e.current.revision == rev + 2)

	bad_midi := fmt.tprintf("%s/BROKEN.MIDI", dir)
	testing.expect(t, os.write_entire_file(bad_midi, transmute([]byte)string("not-a-midi")) == nil)
	drop(&e, bad_midi)
	bad_ok := e.error && e.current.revision == rev + 2 && len(e.current.project.tracks) == tracks
	testing.expect(t, bad_ok)

	// A drop on a scrolled and zoomed timeline preserves the precise
	// origin and the leading rest. Dropping outside still uses tick zero.
	canvas := Canvas {
		w = 1440,
		h = 900,
	}
	arrange_panels(&canvas, &e)
	panel := e.space.geometry.panel_rects[.Arrangement]
	width := panel.w - GUTTER - PAD
	x, y := panel.x + GUTTER + width / 3, panel.y + TABS + 20
	set_timeline(&e, {11940.5, 8100.25})
	view := timeline_window(&e)
	at := int(time_at(view, width / 3, width) + 0.5)
	before := e.current.revision
	testing.expect(t, !drop_on_timeline(&e, upper_midi, panel.x, y))
	testing.expect(t, !drop_on_timeline(&e, upper_midi, x, panel.y))
	if !testing.expect(t, drop_on_timeline(&e, upper_midi, x, y) && !e.error) {return}
	testing.expect_value(t, e.current.revision, before + 1)
	testing.expect_value(t, e.grid.clip.tick, at)
	testing.expect(t, timeline_window(&e) == view && e.view == .Roll && !e.grid.clip.muted)
	testing.expect_value(t, e.grid.pattern.notes[0].tick, 240)
	testing.expect_value(
		t,
		e.grid.pattern.notes[0].sample,
		e.current.project.samples[e.grid.row].id,
	)
	dispatch(&e, {op = .Undo})
	testing.expect(t, len(e.current.project.tracks) == tracks)

	// The preview and the edit use the same grid, with one independent
	// Undo. Moving over the toolbar or the area after the ruler cancels it.
	set_timeline(&e, view)
	testing.expect(t, !file_target(&e, x, panel.y, true).valid)
	testing.expect(t, !file_target(&e, panel.x + panel.w - PAD, y, true).valid)
	testing.expect_value(t, file_target(&e, x, y, false).tick, at)
	cue := file_target(&e, x, y, true)
	beat := beat_ticks(&e)
	testing.expect(t, cue.valid && cue.snapped && cue.tick != at)
	testing.expect_value(t, cue.tick, ((at + beat / 2) / beat) * beat)
	if !testing.expect(t, drop_on_timeline(&e, upper_midi, x, y, true) && !e.error) {return}
	testing.expect_value(t, e.grid.clip.tick, cue.tick)
	dispatch(&e, {op = .Undo})
	testing.expect_value(t, len(e.current.project.tracks), tracks)

	// Delay the import behind a write. Later panning must not move it.
	e.writes.enabled = true
	dispatch(&e, {op = .Tempo, delta = 4})
	if !testing.expect(t, edit_busy(&e)) {return}
	set_timeline(&e, view)
	if !testing.expect(t, drop_on_timeline(&e, upper_midi, x, y, false, true)) {return}
	testing.expect(t, e.writes.import_file.muted)
	testing.expect_value(t, e.writes.import_file.tick, at)
	timeline_to(&e, 0)
	if !testing.expect(
		t,
		wait_edits(&e) && !e.error && len(e.current.project.tracks) == tracks + 1,
	) {return}
	testing.expect_value(t, e.current.project.clips[len(e.current.project.clips) - 1].tick, at)
	testing.expect_value(t, e.current.project.tempo_milli, 136_000)
	e.writes.enabled = false
	if !testing.expect(
		t,
		e.grid.clip.muted &&
		!e.grid.track.muted &&
		strings.contains(string(e.hint[:e.hint_size]), "muted MIDI"),
	) {return}
	dispatch(&e, {op = .ClipMute})
	testing.expect(t, !e.grid.clip.muted)

	// Shortcuts and drag-in on a blank score, without opening an OS panel.
	mod_gui := s.KMOD_GUI | s.KMOD_SHIFT
	mod_ctl := s.KMOD_CTRL | s.KMOD_SHIFT
	testing.expect(t, keyboard(&e.grid, {key = s.K_I, mod = mod_gui}).op == .ImportMidi)
	testing.expect(t, keyboard(&e.grid, {key = s.K_E, mod = mod_ctl}).op == .ExportMidi)
	testing.expect(t, keyboard(&e.grid, {key = s.K_I, mod = s.KMOD_GUI}).op == .Import)
	testing.expect(t, keyboard(&e.grid, {key = s.K_E, mod = s.KMOD_CTRL}).op == .Export)
	empty: Editor
	if !init_composer(t, &empty, dir) {return}
	defer close_editor(&empty)
	if !testing.expect(t, command_item(&empty, .FileImportMidi).enabled) {return}
	empty.writes.enabled = true
	drop(&empty, upper_midi)
	if !testing.expect(t, wait_edits(&empty) && !empty.error) {return}
	p := empty.current.project
	if !testing.expect(t, len(p.samples) == 1 && empty.current.revision == 1) {return}
	testing.expect(t, p.samples[0].kind == model.SOUND_KEYS)
	testing.expect(t, active_roll(&empty) && len(empty.grid.pattern.notes) > 0)
	testing.expect(t, empty.grid.pattern.notes[0].sample == p.samples[0].id)
	dispatch(&empty, {op = .Undo})
	if !testing.expect(t, wait_edits(&empty) && !empty.error) {return}
	p = empty.current.project
	testing.expect(t, len(p.samples) == 0 && len(p.tracks) == 0 && len(p.clips) == 0)
}
