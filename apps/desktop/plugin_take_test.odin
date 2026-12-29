package main

import "../../src/audio"
import smf "../../src/midi"
import "../../src/model"
import "../../src/workspace"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

// Real child, synthetic audio callback. Hold a key across the recording
// boundary and the plan handoff. A restart would lose the sounding voice.
@(private)
plugin_test_take :: proc(t: ^testing.T, c: ^Canvas, dir, format: string) -> bool {
	e := new(Editor)
	defer free(e)
	e.root = fmt.aprintf("%s/Takes-%s.sigproj", dir, format)
	e.manifest = fmt.aprintf("%s/project.json", e.root)
	e.owned_root, e.device, e.octave, e.bars = true, true, KEY_OCTAVE_DEFAULT, 8
	defer close_editor(e)
	blank := format == "clap"
	if !testing.expect(
		t,
		request(e, "new" if blank else "studio", `{"name":"Performance"}`) && refresh(e, true),
	) {return false}
	use_layout(e, workspace.preset(.Studio))
	if !blank {
		if !testing.expect(
			t,
			edit(
				e,
				`{"op":"track.create","id":"send","name":"Parallel"},{"op":"mixer.send","track":"kit","output":"send","gain_db":-12}`,
			),
		) {return false}
		select_clip(e, 0)
		if !testing.expect(t, e.grid.track != nil && e.grid.track.id == "kit") {return false}
	}
	before := e.current.revision
	old_tracks, old_clips := len(e.current.project.tracks), len(e.current.project.clips)
	e.settings.current.recording_offset_frames = 98
	plugin_open(e)
	if !plugin_wait(t, e) {return false}
	plugin_text(e, format)
	plugin_press(c, e, plugin_action(.Open), false, false)
	if !plugin_wait(t, e) || !testing.expect(t, plugin_ready(&e.plugin)) {return false}
	plugin_class(e, 1)
	if !plugin_wait(t, e) || !testing.expect(t, e.plugin.page.reply.has_note_input) {return false}
	plugin_set(&e.plugin, 0, 0.5)
	plugin_key(e, {key = s.K_L, mod = s.KMOD_CTRL})
	if _, ok := plugin_test_level(t, e, 0); !ok {return false}
	anchor := 0
	if !blank {
		anchor = 12345
		transport_seek(&e.rt, anchor)
	}
	plugin_key(e, {key = s.K_Z})
	level, sounded := plugin_test_level(t, e, -1)
	if !sounded {return false}
	first, panel := e.monitor.job, plugin_panel(c)
	update_levels(e, time.tick_now())
	if !testing.expect(t, e.monitor.peak > 0 && e.monitor.reading.value > 0) {return false}
	c.mx, c.my = panel.x + 764, panel.y + 516
	if !testing.expect(t, draw(c, e) == plugin_action(.Record)) {return false}
	toggle := s.KeyboardEvent {
		key = s.K_R,
		mod = s.KMOD_CTRL,
	}
	if blank {plugin_key(e, toggle)} else {plugin_press(c, e, draw(c, e), false, false)}
	r := &e.recorder
	if !testing.expect(t, r.instrument && r.offset == 0 && r.input.job != nil) {return false}
	key := toggle
	key.repeat = true
	plugin_key(e, key)
	// Changing class or opening a preset cannot discard a take.
	plugin_press(c, e, plugin_action(.Class, 1), false, false)
	plugin_key(e, {key = s.K_P, mod = s.KMOD_GUI})
	plugin_key(e, {key = s.K_LEFT, mod = s.KMOD_GUI})
	plugin_key(e, {key = s.K_RIGHT, mod = s.KMOD_CTRL})
	plugin_key(e, {key = s.K_LEFT, mod = s.KMOD_ALT})
	if !testing.expect(
		t,
		e.plugin.job == nil && e.monitor.ready && !sync.atomic_load(&r.input.job.stop),
	) {return false}
	if !instrument_wait(t, &r.input) {return false}
	source := strings.clone(r.input.job.path, context.temp_allocator)
	p := first.region.page
	out: [128][2]f32
	for _ in 0 ..< 10 {
		start := time.tick_now()
		for sync.atomic_load(&p.write) - sync.atomic_load(&p.read) < len(out) {
			if !testing.expect(t, time.tick_since(start) < 4 * time.Second) {return false}
			time.sleep(time.Millisecond)
		}
		process(&e.rt, out[:])
	}
	record_poll(e, 123456789)
	update_levels(e, time.tick_now())
	if !testing.expect(
		t,
		r.view.ready && r.view.frames == 1280 && draw(c, e) == plugin_action(.Record),
	) {return false}
	if path := os.get_env("SIG_PLUGIN_TAKE_SNAPSHOT", context.temp_allocator);
	   !blank && path != "" {
		c.mx, c.my = 0, 0
		draw(c, e)
		testing.expect(t, screenshot(c, path))
		c.mx, c.my = panel.x + 764, panel.y + 516
	}
	if blank {plugin_press(c, e, draw(c, e), false, false)} else {plugin_key(e, toggle)}
	if !testing.expect(
		t,
		wait_placement(e) && e.current.revision == before + 1,
		string(e.report.hint[:e.report.hint_size]),
	) {return false}
	target := e.current.project
	if !testing.expect(
		t,
		len(target.tracks) == max(old_tracks, 1) &&
		len(target.clips) == old_clips + 1 &&
		len(target.audio_clips) == 1,
	) {return false}
	if !blank {
		testing.expect(t, len(target.routes) == 1 && target.routes[0].gain_db == -12)
		testing.expect_value(t, target.clips[old_clips].track, "kit")
	}
	a := target.audio_clips[0]
	testing.expect_value(
		t,
		model.frame(a.origin_tick, target.tempo_milli, RATE) + a.start_frame - a.origin_frame,
		anchor,
	)
	if !verify_instrument_files(t, source, a.frames) {return false}
	if !testing.expect(
		t,
		plugin_current(e) && e.monitor.job == first && e.monitor.retiring != nil,
	) {return false}
	// No new notes. The sounding voice must survive every frame of
	// the transition, not merely return to its old level at the end.
	start := time.tick_now()
	read := sync.atomic_load(&p.read)
	for sync.atomic_load(&p.write) - read < len(out) {
		if !testing.expect(t, time.tick_since(start) < 4 * time.Second) {return false}
		time.sleep(time.Millisecond)
	}
	process(&e.rt, out[:])
	if !testing.expect(t, sync.atomic_load(&p.read) - read == len(out)) {return false}
	for pair, i in out {
		if !testing.expectf(
			t,
			abs(pair.x - level) < 1e-5 && pair.y == -0.5 * pair.x,
			"%s held at %g, frame %d became %v",
			format,
			level,
			i,
			pair,
		) {return false}
	}
	monitor_update(e)
	if !testing.expect(
		t,
		e.rt.active == first.armed && e.monitor.retiring == nil && first.base == e.current,
	) {return false}
	// Start another pass on the same instance, then cancel in the lead.
	// The instrument stays playable and cancellation creates neither file.
	e.settings.current.recording_count_in_bars = 1
	plugin_key(e, toggle)
	if !testing.expect(t, r.instrument && r.input.job != nil) ||
	   !instrument_wait(t, &r.input) {return false}
	cancelled := strings.clone(r.input.job.path, context.temp_allocator)
	device_output(&e.rt, out[:])
	device_output(&e.rt, out[:])
	record_poll(e, 123456900)
	if !testing.expect(
		t,
		sync.atomic_load(&e.rt.click.count.state).phase == .Counting && r.view.frames == 0,
	) {return false}
	if path := os.get_env("SIG_PLUGIN_COUNT_SNAPSHOT", context.temp_allocator);
	   !blank && path != "" {
		c.mx, c.my = 0, 0
		draw(c, e)
		testing.expect(t, screenshot(c, path))
	}
	if blank {plugin_key(e, toggle)} else {plugin_key(e, {key = s.K_SPACE})}
	if !testing.expect(
		t,
		wait_placement(e) &&
		!transport_running(&e.rt) &&
		e.monitor.ready &&
		e.monitor.job == first &&
		e.current.revision == before + 1 &&
		!os.exists(cancelled) &&
		!os.exists(score_leaf(cancelled)),
	) {return false}
	if _, ok := plugin_test_level(t, e, level); !ok {return false}
	plugin_key(e, {key = s.K_BACKSPACE})
	if _, ok := plugin_test_level(t, e, 0); !ok {return false}
	plugin_key(e, {key = s.K_ESCAPE})
	if !plugin_wait(t, e) {return false}
	plugin_close(e)
	dispatch(e, {op = .Undo})
	if !testing.expect(
		t,
		len(e.current.project.clips) == old_clips &&
		len(e.current.project.tracks) == old_tracks &&
		os.exists(source),
	) {return false}
	dispatch(e, {op = .Redo})
	return testing.expect(
		t,
		len(e.current.project.clips) == old_clips + 1 && e.current.revision == before + 3,
	)
}

@(private = "file")
verify_instrument_files :: proc(t: ^testing.T, source: string, frames: int) -> bool {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	wav, err := os.read_entire_file(source, context.allocator)
	if !testing.expect(t, err == nil) {return false}
	pcm, why := audio.parse_wave(wav)
	if !testing.expect(
		t,
		why == "" && frames == 1280 && pcm.frames == frames && pcm.channels == 2,
	) {return false}
	for pair in ([^][2]i16)(raw_data(pcm.data))[:frames] {
		if !testing.expect(t, pair.x > 0 && abs(2 * int(pair.y) + int(pair.x)) <= 1) {return false}
	}
	mid, missing := os.read_entire_file(score_leaf(source), context.allocator)
	if !testing.expect(t, missing == nil) {return false}
	score, issue := smf.decode(mid)
	if !testing.expect(
		t,
		issue == "" && len(score.tracks) == 1 && len(score.tracks[0].notes) == 1,
	) {return false}
	n := score.tracks[0].notes[0]
	return testing.expect(
		t,
		score.tracks[0].name == "Typing" && n.tick == 0 && n.duration > 0 && n.key == 60,
	)
}
