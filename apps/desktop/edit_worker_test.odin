package main

import "../../src/api"
import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import s "vendor:sdl3"

@(private = "file")
edit_fixture :: proc(dir: string) -> ^Editor {
	e := new(Editor)
	e.root = fmt.aprintf("%s/edit.sigproj", dir)
	e.owned_root = true
	e.manifest = fmt.aprintf("%s/project.json", e.root)
	e.device = true
	assert(request(e, "new", `{"name":"Gesture"}`) && refresh(e, true))
	dispatch(e, {op = .First})
	path := fmt.tprintf("%s/signal.wav", dir)
	wav := audio.fixture()
	defer delete(wav)
	assert(os.write_entire_file(path, wav) == nil)
	drop(e, path)
	assert(!e.error && e.current.revision == 2)
	e.writes.enabled = true
	return e
}

@(private = "file")
wait_edits :: proc(e: ^Editor) -> bool {
	start := time.tick_now()
	for edit_busy(e) {
		if !edit_poll(e) {time.sleep(time.Millisecond)}
		if time.tick_since(start) > 5 * time.Second {return false}
	}
	return true
}

@(test)
editor_rapid_gestures_and_close :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-gesture-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := edit_fixture(dir)
	defer free(e)
	{
		defer close_editor(e)
		dispatch(e, {op = .Toggle})
		dispatch(e, {op = .Velocity, delta = 127})
		dispatch(e, {op = .Undo})
		dispatch(e, {op = .Redo})
		testing.expect(t, edit_busy(e) && e.writes.count == 3 && e.current.revision == 2)
		if !testing.expect(t, wait_edits(e) && !e.error && e.current.revision == 6) {return}
		if !testing.expect(
			t,
			e.grid.rows[0][0].top != nil && e.grid.rows[0][0].top.velocity == 127,
		) {return}
		dispatch(e, {op = .Play})
		buf: [256][2]f32
		process(&e.rt, buf[:])
		testing.expect(t, buf[0].x == 0.5 && e.rt.frame == 256)
		c: Canvas
		for _ in 0 ..< 3 {
			press(&c, e, {op = .Toggle, row = 0, col = 2}, false)
			release(e)
		}
		// The queued gestures must stay on step 3 across navigation.
		dispatch(e, {op = .Column, delta = 1})
		if !testing.expect(t, wait_edits(e) && !e.error && e.current.revision == 9) {return}
		testing.expect(t, e.grid.rows[0][2].count == 1 && e.grid.column == 3)
		process(&e.rt, buf[:])
		testing.expect(t, e.rt.frame == 512 && transport_running(&e.rt))
		dispatch(e, {op = .Mute, row = 0})
		dispatch(e, {op = .Mute, row = 0})
		dispatch(e, {op = .Gain, delta = 1})
		dispatch(e, {op = .Gain, delta = 1})
		dispatch(e, {op = .Undo})
		testing.expect(t, e.writes.count == 4)
	}
	testing.expect(t, !edit_busy(e) && e.writes.count == 0)
	{
		context.allocator = context.temp_allocator
		h, why := api.head(fmt.tprintf("%s/edit.sigproj", dir))
		if !testing.expect_value(t, why, "") {return}
		testing.expect(
			t,
			h.revision == 14 &&
			h.redo_depth == 1 &&
			!h.project.tracks[0].muted &&
			h.project.tracks[0].gain_db == 1,
		)
	}
}

@(test)
editor_rejects_conflicting_writers :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-conflict-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := edit_fixture(dir)
	defer free(e)
	defer close_editor(e)
	old := e.current
	// External project replacement preserving the displayed revision.
	replaced, ok := strings.replace(
		string(old.validated.manifest),
		`"Gesture"`,
		`"Another"`,
		1,
		context.temp_allocator,
	)
	if !testing.expect(
		t,
		ok && files.publish(e.manifest, transmute([]byte)replaced, true) == "",
	) {return}
	dispatch(e, {op = .Tempo, delta = 2})
	dispatch(e, {op = .Undo})
	testing.expect(t, wait_edits(e) && e.error && e.current == old && e.writes.count == 0)
	testing.expect(t, strings.contains(string(e.hint[:e.hint_size]), "cancelled"))
	if !testing.expect(
		t,
		refresh(e, true) && e.current.project.name == "Another" && e.current.revision == 2,
	) {return}
	// A concurrent CLI edit can also arrive after our write but before
	// publication. Don't publish its ancestor or run dependent commands.
	old = e.current
	dispatch(e, {op = .Toggle})
	dispatch(e, {op = .Tempo, delta = 1})
	if !testing.expect(t, wait_worker(e)) {return}
	if !testing.expect(
		t,
		request(
			e,
			"apply",
			`{"version":1,"expected_revision":3,"commands":[{"op":"project.tempo","tempo_milli":133000}]}`,
		),
	) {return}
	testing.expect(t, wait_edits(e) && e.error && e.current == old)
	testing.expect(
		t,
		refresh(e, true) && e.current.revision == 4 && e.current.project.tempo_milli == 133000,
	)
	testing.expect(t, e.grid.rows[0][0].count == 1)
	revision := e.current.revision
	edit(e, `{"op":"track.remove","id":"wrong"}`)
	dispatch(e, {op = .Undo})
	testing.expect(
		t,
		wait_edits(e) && e.error && e.current.revision == revision && e.writes.count == 0,
	)
}

@(test)
editor_publication_during_slow_compile :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-save-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := edit_fixture(dir)
	defer free(e)
	defer close_editor(e)
	old := e.current
	// Hold the PCM cache only in this synthetic test. No stale leases
	// remain in a vacant slot, so only the compiler can need the cache.
	_ = snapshot_slot(e)
	{
		sync.mutex_lock(&e.assets.mutex)
		defer sync.mutex_unlock(&e.assets.mutex)
		dispatch(e, {op = .Toggle})
		if !testing.expect(t, edit_busy(e)) {return}
		start := time.tick_now()
		for {
			info, _ := os.lstat(e.manifest, context.temp_allocator)
			if info.inode != e.inode || info.modification_time != e.modified {break}
			if time.tick_since(start) > 3 * time.Second {testing.expect(t, false); return}
			time.sleep(time.Millisecond)
		}
		testing.expect(t, !edit_poll(e) && e.current == old)
		dispatch(e, {op = .Column, delta = 1})
		testing.expect(t, e.grid.column == 1 && !edit_poll(e))
		testing.expect(t, !refresh(e, false))
	}
	c: Canvas
	press(&c, e, {op = .Toggle, col = 2}, false)
	if !testing.expect(t, wait_worker(e)) {return}
	testing.expect(t, !edit_poll(e) && e.current == old)
	release(e)
	testing.expect(
		t,
		wait_edits(e) && !e.error && e.grid.rows[0][0].count == 1 && e.grid.rows[0][2].count == 1,
	)
}

@(test)
editor_pending_navigation_and_automation :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-zoom-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := edit_fixture(dir)
	defer free(e)
	defer close_editor(e)
	e.view = .Roll
	e.base = 53
	e.bars = 8
	e.device = false
	show_cursor(e, 0, 60)
	for _ in 0 ..< 3 {roll_key(e, {key = s.K_RETURN})}
	if !testing.expect(
		t,
		wait_edits(e) && !e.error && e.roll.focused && len(e.grid.pattern.notes) == 1,
	) {return}
	c := Canvas {
		w = 1060,
		h = 680,
	}
	g := &e.space.geometry
	g.group_count = 2
	g.groups[0].active, g.groups[0].rect = .Arrangement, {20, 40, 790, 199}
	g.groups[1].active, g.groups[1].rect = .Roll, {20, 244, 790, 396}
	for group in g.groups[:2] {g.visible[group.active] = true; g.panel_rects[group.active] = group.rect}
	press(&c, e, {op = .NoteLevel, row = 0, delta = 64}, false)
	release(e)
	press(&c, e, {op = .NoteLevel, row = 0, delta = 100}, false)
	release(e)
	c.mx, c.my = 460, 160
	navigation_pinch(&c, e, {type = .PINCH_BEGIN})
	navigation_pinch(&c, e, {type = .PINCH_UPDATE, scale = 2})
	navigation_pinch(&c, e, {type = .PINCH_END})
	before := pitch_rows(e, detail_layout(e, 396, .Roll)).motion.offset
	wheel := s.MouseWheelEvent {
		mouse_x   = 460,
		mouse_y   = 425,
		y         = -0.25,
		integer_y = SCROLL_BEGAN,
	}
	navigation_wheel(&c, e, wheel, {}, .Contact)
	wheel.integer_y = SCROLL_CHANGED
	navigation_wheel(&c, e, wheel, {}, .Momentum)
	axis := &e.nav.keys
	viewport := timeline_window(e)
	testing.expect(t, axis.motion.offset == before + 5 && viewport.span == 4 * model.BAR)
	if !testing.expect(
		t,
		wait_edits(e) && !e.error && e.grid.pattern.notes[0].velocity == 100,
	) {return}
	testing.expect_value(t, timeline_window(e), viewport)
	testing.expect_value(t, axis.motion.offset, before + 5)
	navigation_wheel(&c, e, wheel, {}, .Momentum)
	testing.expect_value(t, axis.motion.offset, before + 7.5)

	dispatch(e, automation_action(.Toggle))
	if !testing.expect(t, e.automation.open) {return}
	automation_edit(e, encode(struct {
			op, track, parameter: string,
			points:               []model.Automation_Point,
		}{"automation.set", e.grid.track.id, "gain_db", {{960, -6, "linear"}}}), 960)
	testing.expect(t, !e.automation.selected && edit_busy(e))
	testing.expect(t, wait_edits(e))
	testing.expectf(
		t,
		!e.error && e.automation.selected && e.automation.tick == 960,
		"hint=%s err=%v sel=%v tick=%d",
		string(e.hint[:e.hint_size]),
		e.error,
		e.automation.selected,
		e.automation.tick,
	)
}

@(test)
editor_queue_limits_and_deferred_drop :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-drop-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := edit_fixture(dir)
	defer free(e)
	defer close_editor(e)
	dispatch(e, {op = .Tempo, delta = 1})
	for _ in 0 ..= len(e.writes.queue) {dispatch(e, {op = .Tempo, delta = 1})}
	testing.expect(t, e.error && e.writes.count == len(e.writes.queue))
	if !testing.expect(t, wait_edits(e) && e.error) {return}
	testing.expect_value(t, e.current.project.tempo_milli, 137000)
	testing.expect_value(t, e.current.undo_depth, 16)
	dispatch(e, {op = .Undo})
	import_audio(e, fmt.tprintf("%s/signal.wav", dir), 480)
	testing.expect(t, e.writes.import_file.path != "" && !record_busy(e))
	if !testing.expect(t, wait_edits(e) && !e.error && record_busy(e)) {return}
	testing.expect(t, wait_placement(e) && !e.error && len(e.current.project.audio_clips) == 1)
	testing.expect_value(t, e.current.project.tempo_milli, 136000)
}

@(private = "file")
wait_worker :: proc(e: ^Editor) -> bool {
	start := time.tick_now()
	for !thread.is_done(e.writes.job.worker) {
		if time.tick_since(start) > 5 * time.Second {return false}
		time.sleep(time.Millisecond)
	}
	return true
}
