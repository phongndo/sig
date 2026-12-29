package main

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "../../src/plugins"
import "../../src/pluginstate"
import "../../src/workspace"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import s "vendor:sdl3"

@(private)
freeze_recall :: proc(t: ^testing.T, e: ^Editor, format: string) -> bool {
	select_clip(e, 0)
	e.grid.row = 0
	dispatch(e, {op = .Plugin, grip = true})
	if !plugin_wait(t, e) {return false}
	b := &e.plugin
	if !testing.expect(
		t,
		b.bank.mode == .Browse && b.page == nil && preset_selected(e) != nil,
	) {return false}
	plugin_key(e, {key = s.K_TAB})
	plugin_text(e, format)
	plugin_key(e, {key = s.K_RETURN})
	plugin_key(e, {key = s.K_RETURN})
	if !testing.expect(t, b.bank.confirm && b.job == nil) {return false}
	plugin_key(e, {key = s.K_RETURN})
	return plugin_wait(t, e) && testing.expect_value(t, plugin_song_problem(e, .Freeze), "")
}

@(private)
freeze_shot :: proc(t: ^testing.T, e: ^Editor, c: ^Canvas, name, format: string) {
	dir := os.get_env("SIG_FREEZE_SNAPSHOT", context.temp_allocator)
	if dir == "" || format != "vst3" {return}
	c.mx, c.my = -1, -1
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
		draw(c, e)
		testing.expect(t, screenshot(c, fmt.tprintf("%s/%s-%d.png", dir, name, scale)))
	}
}

@(private)
freeze_click :: proc(t: ^testing.T, e: ^Editor, c: ^Canvas, op: Operation) -> bool {
	draw(c, e)
	r := panel_bounds(.Inspector, e.space.geometry.panel_rects[.Inspector])
	c.mx = r.x + r.w - (26 if op == .Thaw else 87)
	c.my = r.y + r.h - (83 if r.h >= 123 else 47)
	hit := draw(c, e)
	if !testing.expectf(t, hit.op == op, "wanted %v in %v, got %v", op, r, hit) {return false}
	panel_press(c, e, hit, false, false, {})
	return wait_edits(e) && testing.expect(t, !e.error, string(e.hint[:e.hint_size]))
}

// End of the real offline Song workflow. The linked project preset, CLI
// child, stamped WAV, async commit and mixer are the production paths.
@(private)
plugin_test_freeze :: proc(t: ^testing.T, e: ^Editor, c: ^Canvas, format: string) -> bool {
	e.writes.enabled = true
	defer {e.writes.enabled = false}
	before := e.current.revision
	b := &e.plugin
	e.device = false
	shortcut := s.KeyboardEvent {
		key = s.K_F,
		mod = TEST_PRIMARY | s.KMOD_SHIFT,
	}
	plugin_set(b, 0, 0.5)
	plugin_key(e, shortcut)
	if !testing.expect(
		t,
		b.job == nil && b.status.error && e.current.revision == before,
	) {return false}
	plugin_set(b, 0, 0.25)
	freeze_shot(t, e, c, "freeze", format)
	r := freeze_box(plugin_panel(c))
	c.mx, c.my = r.x + 40, r.y + 15
	if !testing.expect_value(t, draw(c, e), plugin_action(.FreezeLane)) {return false}
	if format ==
	   "vst3" {plugin_press(c, e, draw(c, e), false, false)} else {plugin_key(e, shortcut)}
	if !testing.expect(
		t,
		b.job != nil &&
		b.job.place_lane &&
		b.job.freeze_lane &&
		!b.job.in_mix &&
		b.job.settings == "",
	) {return false}
	if !plugin_wait(t, e) {return false}
	p := e.current.project
	if !testing.expectf(
		t,
		!b.active &&
		e.current.revision == before + 1 &&
		len(p.freezes) == 1 &&
		e.current.plan != nil,
		"freeze %s: %s %s",
		format,
		string(e.hint[:e.hint_size]),
		e.current.problem,
	) {return false}
	f := &p.freezes[0]
	if !testing.expect(
		t,
		f.track == "lead" &&
		f.sample == "part" &&
		!f.bypassed &&
		model.freeze_current(p, f) &&
		len(p.clips) == 2 &&
		len(p.audio_clips) == 0,
	) {return false}
	// No plug-in or device is active. The pre-fader PCM passes through
	// the -6 dB lead fader exactly once and remains aligned at frame 32.
	verify := proc(t: ^testing.T, e: ^Editor, heard: bool) -> bool {
		if !testing.expect(t, e.current.plan != nil, e.current.problem) {return false}
		buf: [96][2]f32
		cursor: audio.Cursor
		audio.process(e.current.plan, &cursor, buf[:], false)
		want := f32(0.0625) if heard else 0
		return testing.expectf(
			t,
			abs(buf[32].x - want) < 0.00005,
			"heard %v, expected %v",
			buf[32],
			want,
		)
	}
	if !verify(t, e, true) || !check_freeze_badge(t, e, c) {return false}
	freeze_shot(t, e, c, "frozen", format)
	if !freeze_click(t, e, c, .FreezeBypass) || !verify(t, e, false) {return false}
	if !testing.expect_value(t, e.freezes.tracks[0].tone, Freeze_Tone.Bypassed) {return false}
	freeze_shot(t, e, c, "bypassed", format)
	if !freeze_click(t, e, c, .FreezeBypass) || !verify(t, e, true) {return false}
	if !edit(e, `{"op":"note.patch","id":"hold","pattern":"a","velocity":103}`) ||
	   !wait_edits(e) ||
	   !verify(t, e, false) {return false}
	if !testing.expect_value(t, freeze_label(e, 0), "Stale") ||
	   !testing.expect_value(t, e.freezes.tracks[0].tone, Freeze_Tone.Stale) {return false}
	freeze_shot(t, e, c, "stale", format)
	if !freeze_recall(t, e, format) {return false}
	plugin_key(e, {key = s.K_RETURN, mod = TEST_PRIMARY})
	if !testing.expect(t, b.job == nil && b.status.error) {return false}
	plugin_key(e, shortcut)
	if !plugin_wait(t, e) ||
	   !testing.expect(
			   t,
			   !b.active && len(e.current.project.freezes) == 1 && freeze_ready(e, 0),
		   ) ||
	   !verify(t, e, true) {return false}
	if !freeze_click(t, e, c, .Thaw) ||
	   !verify(t, e, false) ||
	   !testing.expect_value(t, len(e.current.project.freezes), 0) ||
	   !testing.expect_value(t, e.freezes.tracks[0].tone, Freeze_Tone.None) {return false}
	dispatch(e, {op = .Undo})
	return(
		wait_edits(e) &&
		testing.expect(t, len(e.current.project.freezes) == 1) &&
		verify(t, e, true) \
	)
}

// Exercise both submit_edit paths without a module or any device. Even a
// valid same-size replacement must fail after the worker returned a stamp.
@(test)
freeze_identity :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-freeze-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_composer(t, e, dir) {return}
	defer close_editor(e)
	data := pluginstate.encode(
		"clap",
		{id = "org.test.keys", controls = []pluginstate.Setting{{1, 0.25}}},
	)
	defer delete(data)
	if !testing.expect(
		t,
		commit(e, "preset_import", `{"id":"p"}`, {preset_state = data}) &&
		edit(
			e,
			`{"op":"track.create","id":"lead","name":"Lead"},
		{"op":"sound.create","id":"lane","name":"Keys","kind":"midi"},
		{"op":"sound.preset","sample":"lane","preset":"p"},
		{"op":"pattern.create","id":"pat","name":"Part","bars":1},
		{"op":"note.insert","id":"n","sample":"lane","pattern":"pat","tick":0,"key":60,"velocity":127},
		{"op":"clip.insert","id":"c","track":"lead","pattern":"pat","tick":0}`,
		),
	) {return}
	b := &e.plugin
	b.active, b.input, b.scope = true, .Song, .InMix
	b.revision, b.inode, b.modified = e.current.revision, e.inode, e.modified
	b.catalog, b.page = new(Plugin_Job), new(Plugin_Job)
	b.catalog.catalog.items = []plugins.Descriptor{{path = e.manifest, format = .CLAP}}
	b.files = {
		count   = 1,
		matches = []int{0},
	}
	b.page.path = e.manifest
	b.page.state = data
	b.page.reply = {
		id             = "org.test.keys",
		format         = "clap",
		has_note_input = true,
	}
	b.source_len = copy(b.source[:], "lane")
	b.song_track = mix_id("lead")
	if !testing.expect(t, plugin_song_problem(e, .Freeze) != "") {return}
	b.page.preset = e.current.project.plugin_presets[0]
	if !testing.expect_value(t, plugin_song_problem(e, .Freeze), "") {return}
	job := Plugin_Job {
		task        = .Print,
		place_lane  = true,
		freeze_lane = true,
		preset      = b.page.preset,
		root        = e.root,
		track       = "lead",
		lane        = "lane",
		revision    = b.revision,
		saved       = "renders/take.wav",
	}
	path := fmt.tprintf("%s/%s", e.root, job.saved)
	buf: [44 + 512 * 4]byte
	header := audio.header(RATE, 2, 512)
	copy(buf[:], header[:])
	if !testing.expect_value(t, files.publish(path, buf[:]), "") {return}
	reader, why := files.open_reader(path, len(buf))
	if !testing.expect_value(t, why, "") {return}
	stamp, valid := files.reader_stamp(&reader)
	files.close_reader(&reader)
	if !testing.expect(t, valid) {return}
	job.printed_stamp = stamp
	job.preset.id = "different"
	plugin_song_place(e, &job)
	if !testing.expect(t, b.active && b.status.error && !edit_busy(e)) {return}
	job.preset = b.page.preset
	buf[47] = 23
	if !testing.expect_value(t, files.publish(path, buf[:], true), "") {return}
	for async in ([2]bool{false, true}) {
		e.writes.enabled = async
		plugin_song_place(e, &job)
		if async && !testing.expect(t, edit_busy(e) && !b.active && wait_edits(e)) {return}
		hint := string(e.hint[:e.hint_size])
		testing.expect(
			t,
			e.error &&
			strings.contains(hint, "instrument print changed before freeze") &&
			e.current.revision == job.revision &&
			len(e.current.project.freezes) == 0,
			hint,
		)
	}
}

// The real Song print can be reached from a different clip. A stale hit
// must not act on a replacement snapshot with the same revision number.
@(private)
check_freeze_badge :: proc(t: ^testing.T, e: ^Editor, c: ^Canvas) -> bool {
	select_clip(e, 1)
	if !testing.expect(
		t,
		e.current.freezes != nil && e.current.freezes.tracks[0].tone == .Frozen && e.grid.row == 1,
	) {return false}
	before := e.current.revision
	workspace_action(e, {op = .ClosePanel, delta = int(workspace.Panel.Inspector)})
	draw(c, e)
	if !testing.expect(t, !e.space.geometry.visible[.Inspector]) {return false}
	r := e.space.geometry.panel_rects[.Arrangement]
	lane := e.nav.tracks.step
	y := r.y + LANES - HEADER
	ops := [5]Operation{.Track, .ShowFreeze, .Track, .Mute, .Solo}
	for x, i in ([5]int{90, 110, 110, 135, 161}) {
		c.mx = r.x + x
		c.my = y + (lane / 2 if i >= 3 else lane / 4 + 2)
		if i == 2 {c.my += lane}
		hit := draw(c, e)
		expected := ops[i]
		if !testing.expectf(
			t,
			hit.op == expected,
			"Expected %v at %v,%v (lane %v in %v), saw %v",
			expected,
			c.mx,
			c.my,
			lane,
			r,
			hit,
		) {return false}
	}
	c.mx, c.my = r.x + 110, y + lane / 4 + 2
	e.rename = start_rename(e.current.project.tracks[0], 0)
	rename_hit := draw(c, e)
	e.rename = {}
	if !testing.expect_value(t, rename_hit.op, Operation.Track) {return false}
	old := draw(c, e)
	if !testing.expect(t, refresh(e, true)) {return false}
	dispatch(e, old)
	if !testing.expect(t, e.grid.clip_index == 1 && e.grid.row == 1) {return false}
	panel_press(c, e, draw(c, e), false, false, {})
	draw(c, e)
	return testing.expect(
		t,
		e.grid.clip_index == 0 &&
		e.grid.row == 0 &&
		e.space.focus == .Inspector &&
		e.space.geometry.visible[.Inspector] &&
		e.base > 90 &&
		!e.plugin.active &&
		e.plugin.job == nil &&
		e.monitor.job == nil &&
		!edit_busy(e) &&
		e.current.revision == before,
	)
}

// One track can contain multiple prints. The incoming selection already
// points at a bypassed print. The stale one is on page three, on a row
// that starts outside both the sequencer and pitch viewports.
@(test)
freeze_badge_cycle :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	row_fixture(e)
	defer delete(e.grid.rows)
	sequencer_fixture(e)
	p, g := e.current.project, &e.grid
	p.samples[0].kind, p.samples[63].kind = model.SOUND_MIDI, model.SOUND_MIDI
	p.patterns[0].length = 4 * model.BAR
	p.patterns[0].notes[1] = {
		sample   = p.samples[63].id,
		key      = 108,
		tick     = 2 * model.BAR + STEP,
		velocity = 90,
	}
	lanes := [2]model.Frozen_Lane {
		{track = "0", sample = "hat", bypassed = true},
		{track = "0", sample = p.samples[63].id},
	}
	p.freezes = lanes[:]
	reindex(g, p)
	hit := proc(e: ^Editor) {dispatch(e, {op = .ShowFreeze, row = 0, col = int(e.grid.epoch)})}
	hit(e)
	testing.expect(t, e.freezes.tracks[0].count == 2 && e.freezes.tracks[0].tone == .Stale)
	testing.expect(t, g.row == 63 && g.page == 2 && g.column == 1 && g.first > 0 && e.base > 90)
	hit(e)
	testing.expect(t, g.row == 0 && g.page == 0 && g.first == 0)
	hit(e)
	testing.expect_value(t, g.row, 63)

	// A single print should never reset an already selected bar,
	// viewport or note selection. Suppress warnings on an all-muted lane.
	p.freezes = lanes[1:]
	p.clips[0].muted = true
	e.freezes = index_freezes(p)
	g.page = 3
	reindex(g, p)
	e.roll.focused = true
	before := g.epoch
	hit(e)
	testing.expect(
		t,
		g.page == 3 && g.epoch == before && e.roll.focused && e.freezes.tracks[0].tone == .Muted,
	)
}
