package main

import "../../src/api"
import "../../src/audio"
import "../../src/model"
import le "core:encoding/endian"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

// Drive the same rendered controls and input routing that a detached
// arrangement uses. Only this test's generated project is ever edited.
verify_audio_gestures :: proc(t: ^testing.T, c: ^Canvas) {
	for scale in 1 ..= 2 {verify_audio_at_scale(t, c, scale)}
}

@(private = "file")
verify_audio_at_scale :: proc(t: ^testing.T, c: ^Canvas, scale: int) {
	if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
	dir, err := os.mkdir_temp("", "sig-audio-edges-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	hz :: 8000
	frames :: hz * 4
	wav := make([]byte, 44 + 4 * frames)
	defer delete(wav)
	header := audio.header(hz, 2, frames)
	copy(wav, header[:])
	for i in 0 ..< frames {
		le.unchecked_put_u16le(wav[44 + 4 * i:], u16((i * 237) % 27000))
		le.unchecked_put_u16le(wav[46 + 4 * i:], u16((i * 59) % 14000))
	}
	file := fmt.tprintf("%s/sample.wav", dir)
	if !testing.expect(t, os.write_entire_file(file, wav) == nil) {return}
	e := new(Editor)
	defer free(e)
	e.root = fmt.tprintf("%s/Audio.sigproj", dir)
	e.manifest = fmt.tprintf("%s/project.json", e.root)
	defer close_editor(e)
	{
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		if !testing.expect_value(t, api.reference(file, e.root, 120000), "") {return}
	}
	if !testing.expect(t, refresh(e, true) && e.current.plan != nil) {return}
	initial_timeline(e)
	set_timeline(e, {0, 2 * model.BAR})
	v := enter_panel(c, .Arrangement, {0, 0, LEFT - SIDE + 800 + PAD, 398}, true)
	defer leave_panel(c, v, true)
	l := layout(c, e)
	if !testing.expect(t, c.w - LEFT - PAD == 800) {return}
	revision := e.current.revision
	testing.expect(t, !can_split_audio(e))
	e.frame = RATE + 7
	testing.expect(t, command_item(e, .ClipSplit).enabled)
	key_event(e, {key = s.K_X, mod = s.KMOD_CTRL | s.KMOD_SHIFT})
	if !testing.expect(
		t,
		e.current.revision == revision + 1 &&
		e.grid.clip_index == 1 &&
		len(e.current.project.audio_clips) == 2,
	) {return}
	testing.expect(t, selected_audio(e).start_frame == 8001 && !can_split_audio(e))
	testing.expect(t, layout(c, e).lane == l.lane)
	c.mx, c.my = LEFT + 203, LANES + 51
	a: Action
	arrangement(c, e, l, &a)
	if !testing.expect(t, a.audio_edge == .TrimStart && a.grip && a.seek != .Line) {return}
	press(c, e, a, false)
	c.mx += 100
	motion(c, e)
	arrangement(c, e, l, &a)
	testing.expect_value(t, e.drag.clip.audio.value, 12001)
	testing.expect_value(t, selected_audio(e).start_frame, 8001)
	key_event(e, {key = s.K_ESCAPE})
	release(e)
	testing.expect_value(t, e.current.revision, revision + 1)
	c.mx -= 100
	arrangement(c, e, l, &a)
	press(c, e, a, false)
	c.mx += 100
	motion(c, e)
	release(e)
	testing.expect_value(t, e.current.revision, revision + 2)
	testing.expect_value(t, selected_audio(e).start_frame, 12001)
	c.mx, c.my = LEFT + 307, LANES + 27
	arrangement(c, e, l, &a)
	if !testing.expect(t, a.audio_edge == .FadeIn) {return}
	press(c, e, a, false)
	c.mx += 80
	motion(c, e)
	arrangement(c, e, l, &a)
	testing.expect(t, e.drag.clip.audio.value == 3200 && selected_audio(e).fade_in == 0)
	release(e)
	testing.expect_value(t, selected_audio(e).fade_in, 3200)
	c.mx = LEFT + 794
	arrangement(c, e, l, &a)
	if !testing.expect(t, a.audio_edge == .FadeOut) {return}
	press(c, e, a, false, s.KMOD_CTRL)
	c.mx -= 47
	motion(c, e)
	release(e)
	testing.expect_value(t, selected_audio(e).fade_out, 47)
	c.mx, c.my = LEFT + 795, LANES + 51
	arrangement(c, e, l, &a)
	if !testing.expect(t, a.audio_edge == .TrimEnd) {return}
	press(c, e, a, false)
	c.mx -= 450
	motion(c, e)
	release(e)
	// A short trim also shortens any overlong fades, as one undo unit.
	short := selected_audio(e)
	testing.expect(t, short.end_frame == 14000 && short.fade_in == 1999 && short.fade_out == 0)
	testing.expect_value(t, e.current.revision, revision + 5)
	key_event(e, {key = s.K_Z, mod = s.KMOD_CTRL})
	restored := selected_audio(e)
	testing.expect(
		t,
		restored.end_frame == frames && restored.fade_in == 3200 && restored.fade_out == 47,
	)
	// A sub-tick edge can straddle a pixel rounding boundary. Verify
	// both the drag outline and the waveform use the same exact anchor.
	commands := fmt.tprint(
		`{"op":"track.create","id":"second","name":"Second"},`,
		`{"op":"clip.align","id":"`,
		restored.id,
		`","frame":12061}`,
		sep = "",
	)
	ok := edit(e, commands)
	if !testing.expectf(t, ok, "%s / %s", commands, string(e.hint[:e.hint_size])) {return}
	set_timeline(e, {0, 2 * model.BAR})
	src := selected_audio(e)
	id := mix_id(src.id)
	src.id, src.sample = string(id.data[:id.n]), "reference"
	start, end := audio_bounds(c, e, src)
	testing.expect_value(t, start, LEFT + 302)
	testing.expect(t, timeline_x(c, e, e.grid.clip.tick) != start)
	before := e.current.revision
	l = layout(c, e)
	c.mx, c.my = LEFT + 400, LANES + 12
	arrangement(c, e, l, &a)
	if !testing.expect(t, a.op == .Move && a.col == e.grid.clip_index) {return}
	press(c, e, a, false)
	c.mx += 1
	c.my += l.lane
	motion(c, e)
	if !testing.expect(t, e.drag.row == 1 && e.drag.value == e.grid.clip.tick) {return}
	arrangement(c, e, l, &a)
	left, right, ghost := clip_ghost_bounds(c, e, &e.drag)
	testing.expect(t, start == left && end == right && ghost == src)
	pending := e.drag
	release(e)
	testing.expect(t, e.grid.clip.track == "second" && selected_audio(e) == src)
	finish_clip(e, pending)
	testing.expect_value(t, e.current.revision, before + 1)
	key_event(e, {key = s.K_Z, mod = s.KMOD_CTRL})
	testing.expect(t, e.grid.clip.track == "reference" && selected_audio(e) == src)

	dispatch(e, {op = .Variation, delta = int(Variation.Repeat)})
	repeat := selected_audio(e)
	testing.expect(
		t,
		repeat.id != src.id &&
		repeat.start_frame == 12001 &&
		repeat.fade_in == 3200 &&
		repeat.fade_out == 47,
	)
}
