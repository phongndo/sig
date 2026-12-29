package main

import "../../src/audio"
import "../../src/model"
import ws "../../src/workspace"
import le "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:testing"
import s "vendor:sdl3"
import "vendor:sdl3/ttf"

@(test)
comp_takes :: proc(t: ^testing.T) {
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO}), string(s.GetError())) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true)) {return}
	for scale in 1 ..= 2 {comp_desk(t, &c, scale)}
}

// Exercise the rendered hits, drag threshold, ruler and worker publication.
// Distinct generated sources: two full takes and a short third one.
@(private = "file")
comp_desk :: proc(t: ^testing.T, c: ^Canvas, scale: int) {
	if !testing.expect(
		t,
		configure_snapshot(c, 1060 if scale == 1 else 1440, 680 if scale == 1 else 900, scale),
	) {return}
	dir, err := os.mkdir_temp("", "sig-comp-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e := new(Editor)
	defer free(e)
	e.root = fmt.tprintf("%s/Night sky.sigproj", dir)
	e.manifest = fmt.tprintf("%s/project.json", e.root)
	defer close_editor(e)
	if !testing.expect(t, request(e, "new", `{"name":"Night sky"}`)) {return}
	for id, j in ([3]string{"lead", "close", "room"}) {
		frames := 8000 * (4 if j == 2 else 8)
		wav := make([]byte, 44 + 2 * frames)
		defer delete(wav)
		header := audio.header(8000, 1, frames)
		copy(wav, header[:])
		for i in 0 ..< frames {
			level := 1 + ((i / 2000 * 7 + 5 * j) % 11)
			v := ((i * (141 + j) % 4000) - 2000) * level * (2048 - i % 2000) / 2048
			le.unchecked_put_u16le(wav[44 + 2 * i:], u16(v))
		}
		file := fmt.tprintf("%s/%s.wav", dir, id)
		if !testing.expect(t, os.write_entire_file(file, wav) == nil) {return}
		args := encode(struct {
			path, id, name:    string,
			expected_revision: int,
		}{file, id, fmt.tprintf("Vocal %c", 'A' + rune(j)), j})
		if !testing.expect(
			t,
			request(e, "audio_import", args),
			string(e.hint[:e.hint_size]),
		) {return}
	}
	if !testing.expect(t, refresh(e, true) && e.current.plan != nil) {return}
	if !testing.expect(
		t,
		edit(
			e,
			`{"op":"clip.mute","id":"close","value":true},{"op":"clip.mute","id":"room","value":true}`,
		),
	) {return}
	initial_timeline(e)
	set_timeline(e, {0, 4 * model.BAR})
	use_layout(e, ws.preset(.Studio))
	select_clip(e, 0)
	c.mx, c.my = -1, -1
	draw(c, e)
	r := panel_bounds(.Arrangement, e.space.geometry.panel_rects[.Arrangement])
	width := r.w - GUTTER - PAD
	h := arrangement_layout(e, r.h + HEADER).lane
	x, y := r.x + GUTTER, r.y + LANES - HEADER
	start := e.current.revision
	click :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor, x, y, row: int, mod: s.Keymod) {
		c.mx, c.my = x, y
		a := draw(c, e)
		if !testing.expectf(
			t,
			a.take_header && a.col == row,
			"row %v at %v,%v got %v",
			row,
			x,
			y,
			a,
		) {return}
		panel_press(c, e, a, false, false, mod)
		release(e)
	}
	// Shift-drag still moves the clip. Adding Alt still links a copy.
	for mode in ([2]Clip_Mode{.Move, .Link}) {
		c.mx, c.my = x + width / 3, y + h + 10
		mod := s.KMOD_SHIFT
		if mode == .Link {mod |= s.KMOD_ALT}
		panel_press(c, e, draw(c, e), false, false, mod)
		c.mx += width / 6
		panel_motion(c, e)
		testing.expect(t, e.drag.moved && e.drag.clip.mode == mode)
		key_event(e, {key = s.K_ESCAPE})
		release(e)
		testing.expect(
			t,
			e.takes.count == 0 && e.grid.clip_index == 0 && e.current.revision == start,
		)
	}
	click(t, c, e, x + width / 3, y + h + 10, 1, s.KMOD_SHIFT)
	if !testing.expect(
		t,
		e.takes.count == 2 && e.grid.clip_index == 0 && take_status(e, {}) == .NeedRange,
	) {return}
	c.mx, c.my = x + width / 4, y - 12
	ruler := draw(c, e)
	if !testing.expect_value(t, ruler.op, Operation.Ruler) {return}
	panel_press(c, e, ruler, false, false, TEST_PRIMARY)
	c.mx = x + width * 3 / 4
	panel_motion(c, e)
	cut := Section{model.BAR, 3 * model.BAR}
	testing.expect_value(t, display_section(e), cut)
	release(e)
	testing.expect_value(t, selection(&e.rt), cut)
	click(t, c, e, x + width / 3, y + 2 * h + 10, 2, s.KMOD_SHIFT)
	testing.expect_value(t, take_status(e, cut), Take_Status.Short)
	key_event(e, {key = s.K_RETURN})
	testing.expect_value(t, e.current.revision, start)
	click(t, c, e, x + width / 3, y + 2 * h + 10, 2, s.KMOD_SHIFT)
	click(t, c, e, x + width / 3, y + h + 10, 1, {})
	if !testing.expect(
		t,
		e.takes.count == 2 && e.grid.clip_index == 1 && take_status(e, cut) == .Ready,
	) {return}
	key_event(e, {key = s.K_RETURN, repeat = true})
	key_event(e, {key = s.K_RETURN, mod = s.KMOD_SHIFT})
	e.typing = true
	key_event(e, {key = s.K_RETURN})
	e.typing = false
	testing.expect_value(t, e.current.revision, start)
	// At the minimum available width, preserve the regular navigation
	// targets and the check in two adjacent, nonoverlapping cells.
	{
		v := enter_panel(c, .Arrangement, {0, 0, 434, r.h}, true)
		defer leave_panel(c, v, true)
		c.mx, c.my = SIDE + 184, HEADER + 16
		a: Action
		arrangement(c, e, layout(c, e), &a)
		testing.expect_value(t, a.op, Operation.UseTake)
		c.mx = c.w - 230 + 42
		arrangement(c, e, layout(c, e), &a)
		testing.expect(t, a.op == .Scroll && a.delta == 1)
	}
	c.mx, c.my = r.x + 184, r.y + 16
	button := draw(c, e)
	if !testing.expectf(t, button.op == .UseTake, "panel %v got %v", r, button) {return}
	when #config(SIG_COMP_QA, false) {
		fmt.println("comp Editor bytes", size_of(Editor), r)
		testing.expect(t, screenshot(c, fmt.tprintf("build/comp-preview-%d.png", scale)))
	}
	e.writes.enabled = true
	panel_press(c, e, button, false, false, {})
	release(e)
	if !testing.expect(
		t,
		edit_busy(e) && wait_edits(e) && !e.error,
		string(e.hint[:e.hint_size]),
	) {return}
	p := e.current.project
	if !testing.expect(
		t,
		e.current.revision == start + 1 && len(p.clips) == 7 && e.takes.count == 2,
	) {return}
	testing.expect(t, p.clips[0].muted && !p.clips[1].muted && p.clips[2].muted)
	testing.expect(
		t,
		!p.clips[3].muted && !p.clips[4].muted && p.clips[5].muted && p.clips[6].muted,
	)
	testing.expect_value(t, take_status(e, cut), Take_Status.Current)
	testing.expect_value(t, selection(&e.rt), cut)
	key_event(e, {key = s.K_RETURN})
	testing.expect(t, !edit_busy(e))
	when #config(SIG_COMP_QA, false) {
		draw(c, e)
		testing.expect(t, screenshot(c, fmt.tprintf("build/comp-applied-%d.png", scale)))
	}
	// One piece per track. The side cannot silently join this group.
	click(t, c, e, x + width / 8, y + 10, 3, s.KMOD_SHIFT)
	testing.expect(t, e.error && e.takes.count == 2 && e.grid.clip_index == 1)
	click(t, c, e, x + width / 3, y + 10, 0, {})
	key_event(e, {key = s.K_RETURN})
	if !testing.expect(t, edit_busy(e) && wait_edits(e)) {return}
	p = e.current.project
	testing.expect(
		t,
		len(p.clips) == 7 &&
		p.clips[0].id == "lead" &&
		p.clips[1].id == "close" &&
		!p.clips[0].muted &&
		p.clips[1].muted,
	)
	testing.expect_value(t, take_status(e, cut), Take_Status.Current)
	key_event(e, {key = s.K_ESCAPE})
	testing.expect(t, e.takes.count == 0 && selection(&e.rt) == cut)
	key_event(e, {key = s.K_Z, mod = TEST_PRIMARY})
	if !testing.expect(t, wait_edits(e) && e.current.project.clips[0].muted) {return}
	key_event(e, {key = s.K_Z, mod = TEST_PRIMARY})
	if !testing.expect(t, wait_edits(e) && len(e.current.project.clips) == 3) {return}
	select_clip(e, 0)
	click(t, c, e, x + width / 3, y + h + 10, 1, s.KMOD_SHIFT)
	key_event(e, {key = s.K_RETURN})
	if !testing.expect(t, edit_busy(e)) {return}
	key_event(e, {key = s.K_ESCAPE})
	testing.expect(t, wait_edits(e) && len(e.current.project.clips) == 7 && e.takes.count == 0)
	// Even reloading the same revision invalidates a rendered button.
	click(t, c, e, x + width / 3, y + h + 10, 1, s.KMOD_SHIFT)
	click(t, c, e, x + width / 3, y + h + 10, 1, {})
	testing.expect_value(t, take_status(e, cut), Take_Status.Ready)
	if !testing.expect(t, refresh(e, true) && e.takes.count == 0) {return}
	dispatch(e, button)
	testing.expect(t, !edit_busy(e))
}
