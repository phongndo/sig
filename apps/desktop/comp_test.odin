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
	key_event(e, {key = s.K_Z, mod = TEST_PRIMARY})
	if !testing.expect(t, wait_edits(e) && len(e.current.project.clips) == 3) {return}
	comp_blend(t, c, e, scale, x, y, width, h)
}

// Continue after restoring the unsplit three-clip project. The precise
// ruler ticks below cannot both be recovered by dragging at this zoom.
@(private = "file")
comp_blend :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor, scale, x, y, w, h: int) {
	r := e.space.geometry.panel_rects[.Arrangement]
	btn := r.x + 174 + 110 + 18
	hit :: proc(c: ^Canvas, e: ^Editor, x, y: int) -> Action {
		c.mx, c.my = x, y
		a := draw(c, e)
		panel_press(c, e, a, false, false, {})
		release(e)
		return a
	}
	pair :: proc(c: ^Canvas, e: ^Editor, x, y: int) {
		select_clip(e, 0)
		c.mx, c.my = x, y
		panel_press(c, e, draw(c, e), false, false, s.KMOD_SHIFT)
		release(e)
	}
	e.writes.enabled = false
	cut := Section{model.BAR + 1, 3 * model.BAR - 1}
	testing.expect(t, select_section(e, cut.first, cut.last))
	// Both clips audible: no implicit source and no fallback hard cut.
	if !testing.expect(t, edit(e, `{"op":"clip.mute","id":"close","value":false}`)) {return}
	pair(c, e, x + w / 3, y + h + 10)
	hit(c, e, x + w / 3, y + h + 10)
	rev := e.current.revision
	a := hit(c, e, btn, r.y + 16)
	if !testing.expect(
		t,
		a.op == .UseTake && a.delta == TAKE_FADE && rev == e.current.revision,
	) {return}
	key_event(e, {key = s.K_Z, mod = TEST_PRIMARY})
	pair(c, e, x + w / 3, y + h + 10)
	rev = e.current.revision
	hit(c, e, btn, r.y + 16)
	testing.expect_value(t, e.current.revision, rev)
	hit(c, e, x + w / 3, y + h + 10)
	testing.expect(t, select_section(e, cut.first, cut.first + 23))
	hit(c, e, btn, r.y + 16)
	testing.expect_value(t, e.current.revision, rev)
	testing.expect(t, select_section(e, cut.first, cut.last))
	e.writes.enabled = true
	hit(c, e, btn, r.y + 16)
	if !testing.expect(
		t,
		edit_busy(e) && wait_edits(e) && !e.error,
		string(e.hint[:e.hint_size]),
	) {return}
	p := e.current.project
	if !testing.expect(
		t,
		e.current.plan != nil && len(p.blends) == 1 && len(p.clips) == 7,
	) {return}
	b := model.Blend{"lead", "close", cut.first, cut.last, 5}
	testing.expect_value(t, p.blends[0], b)
	testing.expect(t, !p.clips[0].muted && !p.clips[1].muted && p.clips[2].muted)
	testing.expect_value(t, take_status(e, cut), Take_Status.Blended)
	hit(c, e, btn, r.y + 16)
	testing.expect(t, !edit_busy(e))
	when #config(SIG_COMP_QA, false) {
		testing.expect(t, screenshot(c, fmt.tprintf("build/comp-fades-%d.png", scale)))
	}
	clear_section(&e.rt)
	if !testing.expect(t, refresh(e, true) && e.takes.count == 0) {return}
	c.mx, c.my = x + w / 4 + 14, y + 10
	hover := draw(c, e)
	if !testing.expectf(t, hover.blend, "expected crossed ramps, got %v", hover) {return}
	when #config(SIG_COMP_QA, false) {
		testing.expect(t, screenshot(c, fmt.tprintf("build/comp-recall-%d.png", scale)))
	}
	// Read the actual software-rendered outgoing lane. Both end caps
	// survive sub-pixel fades but the middle loses its full-level ink.
	{
		surface := s.RenderReadPixels(c.renderer, nil)
		if !testing.expect(t, surface != nil) {return}
		defer s.DestroySurface(surface)
		ink := track_color(c, 0)
		for dx in ([2]int{w / 4 + 4, w * 3 / 4 - 4}) {
			testing.expect(
				t,
				pixel_matches(surface, i32((x + dx) * scale), i32((y + h - 7) * scale), ink),
			)
		}
		for dy in 24 ..< h - 7 {
			testing.expect(
				t,
				!pixel_matches(surface, i32((x + w / 2) * scale), i32((y + dy) * scale), ink),
			)
		}
	}
	// Split and trimming have a recovery path. Ordinary clip fades remain live.
	e.frame = model.frame(cut.first + model.PPQ, e.current.project.tempo_milli, RATE)
	testing.expect(t, !can_split_audio(e) && !command_item(e, .ClipSplit).enabled)
	key_event(e, {key = s.K_X, mod = TEST_PRIMARY | s.KMOD_SHIFT})
	testing.expect(t, e.error && string(e.hint[:e.hint_size]) == LOCKED_TAKE_HINT && !edit_busy(e))
	c.mx, c.my = x + w / 4 + 5, y + h + 43
	edge := draw(c, e)
	if !testing.expect_value(t, edge.audio_edge, Audio_Edge.TrimStart) {return}
	panel_press(c, e, edge, false, false, {})
	testing.expect(t, e.drag.action.op == .None && e.error && !edit_busy(e))
	c.my = y + h + 28
	edge = draw(c, e)
	if !testing.expect_value(t, edge.audio_edge, Audio_Edge.FadeIn) {return}
	panel_press(c, e, edge, false, false, {})
	testing.expect_value(t, e.drag.clip.audio.edge, Audio_Edge.FadeIn)
	cancel_drag(e)
	// A zoomed-out header that cannot fit a glyph is itself the target.
	set_timeline(e, {0, 64 * model.BAR})
	hover = hit(c, e, x + w / 64 + 4, y + 10)
	if !testing.expect(t, hover.blend) {return}
	testing.expect(t, selection(&e.rt) == cut && e.grid.clip.id == "close" && e.takes.count == 2)
	hit(c, e, x + w / 64 + 4, y + 10)
	testing.expect_value(t, e.grid.clip.id, "lead")
	set_timeline(e, {0, 4 * model.BAR})
	testing.expect_value(t, take_status(e, {cut.first + 1, cut.last}), Take_Status.PairMismatch)
	// No direct reversal. Choosing the source with Enter is one hard
	// switch, then undo restores both the blend and its two header marks.
	hit(c, e, x + w / 3, y + 10)
	hit(c, e, btn, r.y + 16)
	testing.expect(t, !edit_busy(e) && e.grid.clip.id == "lead")
	key_event(e, {key = s.K_RETURN})
	if !testing.expect(t, edit_busy(e) && wait_edits(e)) {return}
	p = e.current.project
	testing.expect(
		t,
		len(p.blends) == 0 &&
		len(p.clips) == 7 &&
		!p.clips[0].muted &&
		p.clips[1].muted &&
		pair_at(e, 0) == nil,
	)
	key_event(e, {key = s.K_Z, mod = TEST_PRIMARY})
	if !testing.expect(t, wait_edits(e) && pair_at(e, 0) != nil) {return}
	testing.expect(
		t,
		pair_at(e, 0)^ == b && pair_at(e, 1) == pair_at(e, 0) && pair_at(e, 2) == nil,
	)
}
