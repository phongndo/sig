package main

import "../../src/model"
import ws "../../src/workspace"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

@(private = "file")
channel_fixture :: proc(t: ^testing.T, dir: string) -> string {
	// Format zero, 480 PPQ, 3/4 at 100 BPM. Channel 16 has an actual
	// note, pitch bend, pressure, modulation and a delayed pedal lift.
	events ::
		"\x00\xff\x51\x03\x09\x27\xc0\x00\xff\x58\x04\x03\x02\x18\x08" +
		"\x00\xff\x03\x09Soft keys\x00\xbf\x01\x23\x00\x9f\x3c\x65" +
		"\x05\xef\x7f\x7f\x08\xdf\x19\x08\xbf\x40\x7f" +
		"\x78\x8f\x3c\x00\x10\xbf\x40\x00\x00\xff\x2f\x00"
	data := strings.builder_make(context.temp_allocator)
	strings.write_string(&data, "MThd\x00\x00\x00\x06\x00\x00\x00\x01\x01\xe0MTrk\x00\x00\x00")
	strings.write_byte(&data, len(events))
	strings.write_string(&data, events)
	path := fmt.tprintf("%s/Pedal.mid", dir)
	if !testing.expect(t, os.write_entire_file(path, strings.to_string(data)) == nil) {return ""}
	return path
}

@(test)
expressive_midi :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-expression-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_composer(t, e, dir) {return}
	defer close_editor(e)
	cmd := command_item(e, .FileMidiExpression)
	testing.expect(t, cmd.enabled && cmd.action.op == .ImportExpression)
	testing.expect(t, !command_item(e, .TrackMidiChannel).enabled)
	e.writes.enabled = true
	path := channel_fixture(t, dir)
	import_score(e, path, expression = true)
	if !testing.expect(t, wait_edits(e) && !e.error, string(e.hint[:e.hint_size])) {return}
	g := &e.grid
	p := e.current.project
	if !testing.expect(t, e.current.revision == 1 && g.track != nil && g.pattern != nil) {return}
	testing.expect(t, len(p.samples) == 1 && p.samples[0].kind == model.SOUND_MIDI)
	testing.expect(t, g.track.midi_channel == 16 && !g.clip.muted && e.view == .Roll)
	testing.expect(t, p.tempo_milli == 100000 && p.meter == model.Meter{3, 4})
	if !testing.expect(t, len(g.pattern.expression) == 5 && len(g.pattern.notes) == 1) {return}
	testing.expect(t, g.pattern.expression[1].value == 16383)
	testing.expect(t, g.pattern.notes[0].duration == 282)
	open_commands(e)
	palette_input(&e.palette, "Track MIDI")
	key_event(e, {key = s.K_RETURN})
	if !testing.expect(t, channel_current(e) && e.channel.value == 16) {return}
	key_event(e, {key = s.K_LEFT})
	key_event(e, {key = s.K_UP})
	testing.expect_value(t, e.channel.value, 11)
	key_event(e, {key = s.K_ESCAPE})
	testing.expect(t, !picker_open(e) && !edit_busy(e) && e.current.revision == 1)

	cmd = command_item(e, .TrackMidiChannel)
	dispatch(e, cmd.action)
	key_event(e, {key = s.K_KP_0})
	key_event(e, {key = s.K_RETURN})
	if !testing.expect(t, wait_edits(e) && !e.error && e.current.revision == 2) {return}
	testing.expect(t, g.track.midi_channel == 0 && model.export_channel(g.track^) == 1)
	dispatch(e, cmd.action)
	key_event(e, {key = s.K_1})
	key_event(e, {key = s.K_7})
	key_event(e, {key = s.K_RETURN})
	testing.expect(t, channel_current(e) && !edit_busy(e))
	key_event(e, {key = s.K_1})
	key_event(e, {key = s.K_KP_6})
	key_event(e, {key = s.K_RETURN})
	if !testing.expect(t, wait_edits(e) && !e.error && e.current.revision == 3) {return}
	testing.expect(t, g.track.midi_channel == 16 && len(g.pattern.expression) == 5)
	for channel in ([2]int{0, 16}) {
		dispatch(e, {op = .Undo})
		if !testing.expect(t, wait_edits(e) && !e.error) {return}
		testing.expect(t, g.track.midi_channel == channel && len(g.pattern.expression) == 5)
	}
	dispatch(e, {op = .Undo})
	if !testing.expect(t, wait_edits(e) && !e.error) {return}
	p = e.current.project
	testing.expect(t, len(p.samples) + len(p.patterns) + len(p.clips) + len(p.tracks) == 0)
	testing.expect(t, p.tempo_milli == 120000)

	// An ordinary import occupies channel 16. The opt-in expression
	// import must roll back both the new track and its MIDI-only source.
	import_score(e, path)
	import_score(e, path, expression = true)
	testing.expect(t, e.writes.import_file.kind == .MidiExpression)
	if !testing.expect(t, wait_edits(e) && e.error) {return}
	p = e.current.project
	testing.expect(t, len(p.samples) == 1 && len(p.tracks) == 1)
	testing.expect(t, strings.contains(string(e.hint[:e.hint_size]), "unique MIDI channel"))
	// Move the original track and queue the same import behind the save.
	dispatch(e, cmd.action)
	key_event(e, {key = s.K_3})
	key_event(e, {key = s.K_RETURN})
	import_score(e, path, expression = true)
	if !testing.expect(t, wait_edits(e) && !e.error, string(e.hint[:e.hint_size])) {return}
	p = e.current.project
	if !testing.expect(t, len(p.samples) == 2 && len(p.tracks) == 2) {return}
	testing.expect(t, p.samples[0].kind == model.SOUND_KEYS && len(p.patterns[0].expression) == 0)
	testing.expect(
		t,
		g.row == 1 && p.samples[1].kind == model.SOUND_MIDI && len(g.pattern.expression) == 5,
	)
	// A focus change must never send a pending edit to the wrong track.
	dispatch(e, cmd.action)
	testing.expect(t, e.channel.shared == {3})
	select_clip(e, 0)
	key_event(e, {key = s.K_9})
	key_event(e, {key = s.K_RETURN})
	testing.expect(t, !edit_busy(e) && !picker_open(e) && e.error)
	testing.expect(t, p.tracks[0].midi_channel == 3 && p.tracks[1].midi_channel == 16)
}

@(test)
channel_view :: proc(t: ^testing.T) {
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO}), string(s.GetError())) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c := new(Canvas)
	defer free(c)
	defer close_canvas(c)
	if !testing.expect(t, open_canvas(c, true)) {return}
	dir, err := os.mkdir_temp("", "sig-midi-channel-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_composer(t, e, dir) {return}
	defer close_editor(e)
	import_score(e, channel_fixture(t, dir), expression = true)
	if !testing.expect(t, !e.error && e.grid.track != nil) {return}
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
		use_layout(e, ws.preset(.Studio))
		reveal_panel(e, .Roll)
		c.mx, c.my = -1, -1
		draw(c, e)
		r := panel_bounds(.Inspector, e.space.geometry.panel_rects[.Inspector])
		testing.expect(
			t,
			caption_width(c, .Body, command_item(e, .FileMidiExpression).title) <= 200,
		)
		testing.expect(t, caption_width(c, .Caption, "Plug-ins → Song") <= r.w - 18)
		c.mx, c.my = r.x + r.w / 2, r.y + r.h - 52
		if image := s.RenderReadPixels(c.renderer, nil); testing.expect(t, image != nil) {
			defer s.DestroySurface(image)
			testing.expect(
				t,
				pixel_matches(image, i32((r.x + 11) * scale), i32(c.my * scale), c.theme.armed),
			)
		}
		c.mx, c.my = r.x + r.w - 34, r.y + 12
		hit := draw(c, e)
		if !testing.expect_value(t, hit.op, .MidiChannel) {return}
		panel_press(c, e, hit, false, false, {})
		if !testing.expect(t, channel_current(e)) {return}
		b := channel_box(c)
		c.mx, c.my = b.x + 16 + 3 * 79 + 8, b.y + 10 + 82 + 3 * 37 + 9
		hit = draw(c, e)
		if image := s.RenderReadPixels(c.renderer, nil); testing.expect(t, image != nil) {
			defer s.DestroySurface(image)
			testing.expect(
				t,
				pixel_matches(image, i32(c.mx * scale), i32(c.my * scale), c.theme.accent),
			)
		}
		testing.expect(t, hit.op == .MidiChannel && hit.delta == 16)
		panel_press(c, e, hit, false, false, {})
		testing.expect(t, !picker_open(e) && e.current.revision == 1)
		c.mx, c.my = r.x + r.w / 2, r.y + r.h - 52
		hit = draw(c, e)
		testing.expect(t, hit.op == .Plugin && hit.grip)
		// A click outside the chooser cannot fall through to the instrument.
		dispatch(e, {op = .MidiChannel})
		panel_press(c, e, draw(c, e), false, false, {})
		testing.expect(t, !picker_open(e) && !e.plugin.active)
		// A short, custom dock still offers the channel and Song actions
		// without borrowing the Hold or Assign row.
		viewport := enter_panel(c, .Inspector, {24, 50, 130, 94}, true)
		c.mx, c.my = 60, 40
		hit = {}
		midi_inspector(c, e, &hit, "Long name for the source")
		testing.expect(t, hit.op == .Plugin)
		c.mx, c.my = 104, 12
		hit = {}
		midi_inspector(c, e, &hit, "Long name for the source")
		testing.expect(t, hit.op == .MidiChannel)
		old := e.grid.track
		e.grid.track = nil
		hit = {}
		midi_inspector(c, e, &hit, "Long name for the source")
		testing.expect(t, hit.op == .None)
		e.grid.track = old
		leave_panel(c, viewport, true)
	}
}
