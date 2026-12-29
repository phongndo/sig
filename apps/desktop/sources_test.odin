package main

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

init_composer :: proc(t: ^testing.T, e: ^Editor, dir: string) -> bool {
	root := fmt.aprintf("%s/Composer.sigproj", dir)
	e^ = Editor {
		root       = root,
		manifest   = fmt.aprintf("%s/project.json", root),
		owned_root = true,
		device     = true,
		octave     = 4,
		take_size  = 1,
	}
	if !testing.expect(t, request(e, "new", `{"name":"Composer"}`) && refresh(e, true)) {
		close_editor(e)
		return false
	}
	return true
}

@(test)
composer_instrument_gesture :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-keys-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)

	e: Editor
	if !init_composer(t, &e, dir) {return}
	defer close_editor(&e)
	e.writes.enabled = true
	dispatch(&e, command_item(&e, .SoundsKeys).action)
	if !testing.expect(t, wait_edits(&e) && !e.error && active_roll(&e)) {return}
	p := e.current.project
	testing.expect(t, e.current.revision == 1 && hold_notes(&e) && e.grid.row == 0)
	testing.expect(t, len(p.clips) == 1 && len(p.tracks) == 1 && len(p.patterns) == 1)
	testing.expect(t, len(p.samples) == 1 && p.samples[0].kind == model.SOUND_KEYS)
	testing.expect(t, envelope(&e, 0) == nil && e.waves[0] == nil)

	ch := mix_channel(&e)
	e.mix.page = .Add
	_, _, enabled, _ := mix_choice(&e, &ch, 1)
	testing.expect(t, enabled && impulse_count(p) == 0) // Unified Convolver always available with built-in IR presets
	e.mix.page = .Impulse
	_, _, enabled, _ = mix_choice(&e, &ch, 0)
	testing.expect(t, !enabled)
	e.mix.page = .Channel

	// A performance is playable before the editor has ever imported a WAV.
	dispatch(&e, {op = .Typing})
	play_typing(&e, s.K_Z, 60)
	buf: [513][2]f32
	testing.expect(t, mix_keys(&e.rt.keys, buf[:]) && block_peak(buf[:]) > 0.01)
	end_typing_note(&e, s.K_Z)
	_ = mix_keys(&e.rt.keys, buf[:])
	testing.expect(t, active_voice_count(&e.rt.keys) == 0)
	end_typing(&e)

	dispatch(&e, {op = .Undo})
	if !testing.expect(t, wait_edits(&e) && !e.error) {return}
	p = e.current.project
	testing.expect(t, len(p.clips) + len(p.patterns) + len(p.samples) + len(p.tracks) == 0)
	dispatch(&e, {op = .Redo})
	if !testing.expect(t, wait_edits(&e) && !e.error) {return}
	dispatch(&e, command_item(&e, .SoundsMidi).action)
	if !testing.expect(t, wait_edits(&e) && !e.error && active_roll(&e)) {return}
	p = e.current.project
	testing.expect(t, len(p.clips) == 1 && len(p.tracks) == 1)
	testing.expect(t, e.grid.row == 1 && p.samples[1].kind == model.SOUND_MIDI)
	dispatch(&e, {op = .Typing})
	play_typing(&e, s.K_Z, 60)
	buf = {}
	_ = mix_keys(&e.rt.keys, buf[:])
	testing.expect(t, block_peak(buf[:]) == 0)
	end_typing_note(&e, s.K_Z)
	testing.expect(t, !e.error)
}

@(test)
composer_undo_cannot_resurrect_sample :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-keys-undo-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e: Editor
	if !init_composer(t, &e, dir) {return}
	defer close_editor(&e)
	path := fmt.tprintf("%s/tone.wav", dir)
	wav := audio.fixture()
	defer delete(wav)
	if !testing.expect(t, os.write_entire_file(path, wav) == nil) {return}
	drop(&e, path)
	if !testing.expect(t, !e.error && envelope(&e, 0) != nil) {return}
	id := strings.clone(e.current.project.samples[0].id)
	defer delete(id)
	if !testing.expect(t, play_key(&e.rt.keys, e.root, id, 60) == "") {return}
	buf: [1024][2]f32
	for _ in 0 ..< 48 {_ = mix_keys(&e.rt.keys, buf[:])}
	dispatch(&e, {op = .Undo})
	if !testing.expect(t, edit(&e, encode(struct {
				op, id, name, kind: string,
			}{"sound.create", id, "Score", model.SOUND_MIDI}))) {return}
	testing.expect(t, envelope(&e, 0) == nil)
	if !testing.expect(
		t,
		play_key(
			&e.rt.keys,
			e.root,
			e.current.project.samples[0].id,
			60,
			kind = model.SOUND_MIDI,
		) ==
		"",
	) {return}
	buf = {}
	_ = mix_keys(&e.rt.keys, buf[:])
	testing.expect(t, block_peak(buf[:]) == 0)
}


@(test)
composer_keyboard_geometry :: proc(t: ^testing.T) {
	for octave in KEY_OCTAVE_MIN ..= KEY_OCTAVE_MAX {
		for w in ([4]int{94, 175, 197, 417}) {
			b := Box{9, 31, w, 61}
			keys: [25]Source_Key
			n := source_keys(&keys, b, octave)
			base := (octave + 1) * 12
			testing.expect_value(t, n, min(25, 128 - base))
			visited: bit_set[0 ..= 127;u128]
			for k in keys[:n] {
				testing.expect(t, k.pitch >= base && k.pitch < base + n && k.pitch not_in visited)
				visited += {k.pitch}
				x := k.box.x + k.box.w / 2
				testing.expect_value(t, source_hit(keys[:n], x, k.box.y + k.box.h - 1), k.pitch)
			}
			for y in ([2]int{b.y, b.y + b.h - 1}) {
				for x in b.x ..< b.x + b.w {testing.expect(t, source_hit(keys[:n], x, y) >= 0)}
			}
			testing.expect(t, source_hit(keys[:n], b.x + b.w, b.y) == -1)
		}
	}
}

@(test)
composer_first_edit :: proc(t: ^testing.T) {
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO}), string(s.GetError())) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true) && configure_snapshot(&c, 1060, 680, 2)) {return}
	for view in ([2]View{.Steps, .Roll}) {
		dir, err := os.mkdir_temp("", "sig-first-note-*", context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(dir)
		defer os.remove_all(dir)
		e: Editor
		if !init_composer(t, &e, dir) {return}
		defer close_editor(&e)
		e.writes.enabled = true
		e.view = view
		e.base = 54
		if view == .Roll {
			grid := roll_control(.Length, detail_layout(&e, c.h, view).split + 48)
			c.mx, c.my = grid.x + 10, grid.y + 8
			choice: Action
			detail(&c, &e, detail_layout(&e, c.h, view), &choice)
			if !testing.expect(
				t,
				choice.op == .RollMenu && Roll_Menu(choice.delta) == .Length,
			) {return}
			dispatch(&e, choice)
			dispatch(&e, {op = .RollOption, delta = 8})
		}
		l := detail_layout(&e, c.h, view)
		b := cell(c.w, 7, l.pad_top, l.pad_height)
		c.mx, c.my = b.x + b.w / 2, l.pad_top + 10
		if view == .Roll {c.my = l.pad_top + l.height * 5 + 5}
		first: Action
		detail(&c, &e, l, &first)
		if !testing.expect_value(t, first.op, .SeedPitch if view == .Roll else .SeedStep) {return}
		testing.expect(t, e.current.revision == 0)
		dispatch(&e, first)
		if !testing.expect(t, wait_edits(&e) && !e.error && e.current.revision == 1) {return}
		if !testing.expect(t, e.grid.pattern != nil && len(e.grid.pattern.notes) == 1) {return}
		n := e.grid.pattern.notes[0]
		testing.expect(
			t,
			n.tick == first.col && n.key == first.delta && n.velocity == default_velocity(&e),
		)
		if view == .Roll {testing.expect(t, n.duration == bar_ticks(&e) - n.tick)}
		// The same physical hit now falls on the new note or step.
		after: Action
		detail(&c, &e, detail_layout(&e, c.h, view), &after)
		if view == .Roll {
			testing.expect(t, after.op == .Pitch && after.delta == 0 && after.row == first.delta)
		} else {
			testing.expect(t, after.op == .Toggle && after.col == 7)
		}
		dispatch(&e, {op = .Undo})
		if !testing.expect(t, wait_edits(&e) && !e.error) {return}
		p := e.current.project
		testing.expect(t, len(p.samples) + len(p.tracks) + len(p.patterns) + len(p.clips) == 0)
	}
}


@(test)
composer_retrospective_typing :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-keys-take-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e: Editor
	if !init_composer(t, &e, dir) {return}
	defer close_editor(&e)
	keys := command_item(&e, .KeysTyping)
	if !testing.expect(t, keys.enabled) {return}
	dispatch(&e, keys.action)
	if !testing.expect(t, e.typing && hold_notes(&e)) {return}
	play_typing(&e, s.K_Z, 60)
	play_typing(&e, s.K_C, 64)
	e.octave += 1
	testing.expect(t, pressed_pitches(&e) == {60, 64})
	buf: [256][2]f32
	if !testing.expect(t, mix_keys(&e.rt.keys, buf[:]) && block_peak(buf[:]) > 0) {return}
	end_typing_note(&e, s.K_Z)
	end_typing_note(&e, s.K_C)
	testing.expect(t, pressed_pitches(&e) == {})
	testing.expect(t, e.take.count == 2 && e.current.revision == 0 && len(e.grid.rows) == 0)
	// Match the simultaneous starts and hold the notes well past our first block.
	for &hit in e.take.notes[:2] {hit.tick, hit.duration = 0, model.PPQ}
	e.writes.enabled = true
	dispatch(&e, {op = .Keep})
	if !testing.expect(t, wait_edits(&e) && !e.error && active_roll(&e)) {return}
	p := e.current.project
	testing.expect(
		t,
		e.current.revision == 1 && len(p.samples) == 1 && p.samples[0].kind == model.SOUND_KEYS,
	)
	testing.expect(t, e.take.count == 0 && len(e.grid.pattern.notes) == 2)
	restored: [256][2]f32
	cursor: audio.Cursor
	audio.process(e.current.plan, &cursor, restored[:], false)
	testing.expect(t, buf == restored)
	for n in e.grid.pattern.notes {
		testing.expect(t, n.sample == p.samples[0].id && n.duration >= 1)
	}
	dispatch(&e, {op = .Undo})
	if !testing.expect(t, wait_edits(&e) && !e.error) {return}
	testing.expect(t, len(e.current.project.samples) == 0 && len(e.grid.rows) == 0)
}

@(test)
source_commands_in_existing_song :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-source-menu-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	testing.expect(t, !hold_notes(&e))
	dispatch(&e, {op = .SourceMenu})
	testing.expect(t, e.browser.adding && browser_rows(&e, {0, 0, 300, 300}).v == nil)
	testing.expect(t, browser_key(&e, {key = s.K_DOWN}) && e.browser.choice == 1)
	testing.expect(t, browser_key(&e, {key = s.K_ESCAPE}) && !e.browser.adding)
	dispatch(&e, {op = .SourceMenu})
	testing.expect(t, browser_key(&e, {key = s.K_RETURN}) && !e.browser.adding)
	testing.expect(t, !e.error && e.grid.row == 1 && hold_notes(&e))
	testing.expect(t, len(e.current.project.tracks) == 1 && len(e.current.project.clips) == 1)
	dispatch(&e, {op = .Hold})
	testing.expect(t, !hold_notes(&e))
	// Keyboard and pointer paths both resolve a filtered IR ordinal
	// to a real file even if the first project row is a synthesizer.
	wav := e.current.project.samples[0]
	p := model.Project {
		samples = []model.Sample{e.current.project.samples[1], wav},
	}
	scratch := e.current^
	scratch.project = &p
	inspect := Editor {
		current = &scratch,
	}
	ch := Mixer_Channel{}
	inspect.mix.page = .Impulse
	action, title, enabled, _ := mix_choice(&inspect, &ch, 0)
	testing.expect(t, impulse_count(&p) == 1 && enabled && action.row == 1 && title == wav.name)
	e.grid.row = 0
	testing.expect(t, !hold_notes(&e))
}

@(test)
composer_keep_mixed_take :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-source-mix-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	p := e.current.project
	id := p.samples[0].id
	remember(&e.take, id, 60, 100, p.tempo_milli, true, 0, .Keys)
	_, _, why := take_batch(&e.take, p, e.current.revision, 2)
	testing.expect(t, strings.contains(why, "changed"))
	e.take = {}
	remember(&e.take, id, 60, 100, p.tempo_milli, true, 0)
	remember(&e.take, "", 67, 200, p.tempo_milli, true, 0, .Keys)
	r := e.current.revision
	e.writes.enabled = true
	dispatch(&e, {op = .Keep})
	if !testing.expect(t, wait_edits(&e) && !e.error && e.current.revision == r + 1) {return}
	p = e.current.project
	if !testing.expect(
		t,
		len(p.samples) == 2 && len(p.tracks) == 3 && len(p.clips) == 3 && len(p.patterns) == 3,
	) {return}
	testing.expect(
		t,
		p.samples[1].kind == model.SOUND_KEYS &&
		p.tracks[1].gain_db == -10 &&
		p.tracks[2].gain_db == 0,
	)
	testing.expect(
		t,
		p.clips[1].tick == p.clips[2].tick &&
		p.patterns[1].notes[0].tick == 100 &&
		p.patterns[2].notes[0].tick == 200 &&
		p.patterns[2].notes[0].sample == p.samples[1].id,
	)
	dispatch(&e, {op = .Undo})
	if !testing.expect(t, wait_edits(&e) && !e.error) {return}
	p = e.current.project
	testing.expect(t, len(p.samples) == 1 && len(p.tracks) == 1 && len(p.clips) == 1)
}

@(test)
composer_score_clock :: proc(t: ^testing.T) {
	// 96 PPQ, 80 BPM, 6/8. A single quarter followed by eleven quarters of rest.
	smf :=
		"MThd\x00\x00\x00\x06\x00\x00\x00\x01\x00\x60" +
		"MTrk\x00\x00\x00\x1c\x00\xff\x51\x03\x0b\x71\xb0\x00\xff\x58\x04\x06\x03\x18\x08" +
		"\x00\x90\x3c\x5a\x60\x80\x3c\x00\x88\x20\xff\x2f\x00"
	for blank in ([2]bool{true, false}) {
		root, err := os.mkdir_temp("", "sig-clock-*", context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(root)
		defer os.remove_all(root)
		path := fmt.tprintf("%s/6 8.mid", root)
		if !testing.expect(t, os.write_entire_file(path, smf) == nil) {return}
		e: Editor
		if !init_composer(t, &e, root) {return}
		defer close_editor(&e)
		if !blank {dispatch(&e, {op = .First})}
		r := e.current.revision
		e.writes.enabled = true
		import_score(&e, path)
		if !testing.expect(
			t,
			wait_edits(&e) && !e.error && e.grid.pattern != nil,
			string(e.hint[:e.hint_size]),
		) {return}
		p := e.current.project
		testing.expect(
			t,
			e.current.revision == r + 1 &&
			len(p.samples) == 1 &&
			p.samples[0].kind == model.SOUND_KEYS,
		)
		testing.expect(
			t,
			len(e.grid.pattern.notes) == 1 && e.grid.pattern.notes[0].duration == model.PPQ,
		)
		if blank {
			testing.expect(
				t,
				p.tempo_milli == 80000 &&
				p.meter == (model.Meter{6, 8}) &&
				e.grid.pattern.length == 11520,
			)
		} else {
			testing.expect(t, p.tempo_milli == 120000 && p.meter == (model.Meter{4, 4}))
		}
		dispatch(&e, {op = .Undo})
		if !testing.expect(t, wait_edits(&e) && !e.error) {return}
		p = e.current.project
		testing.expect(
			t,
			len(p.samples) == 0 && p.tempo_milli == 120000 && p.meter == (model.Meter{4, 4}),
		)
	}
}
