package main

import "../../src/workspace"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

// Link a saved instrument to a MIDI sound via the same inspector, browser,
// asynchronous writer and confirmation that a musician uses. Verify the
// recalled parameters by playing the result through plugin_test_song.
@(private)
plugin_test_link :: proc(
	t: ^testing.T,
	e: ^Editor,
	c: ^Canvas,
	format: string,
	snapshot: bool,
) -> bool {
	before := e.current.revision
	b := &e.plugin
	e.writes.enabled = true
	defer {e.writes.enabled = false}
	plugin_key(e, {key = s.K_S, mod = TEST_PRIMARY | s.KMOD_SHIFT})
	if !testing.expect(t, b.bank.mode == .Capture) {return false}
	plugin_text(e, "Ribbon")
	plugin_key(e, {key = s.K_RETURN})
	if !plugin_wait(t, e) ||
	   !testing.expect(
			   t,
			   b.bank.mode == .Closed && len(e.current.project.plugin_presets) == 1,
		   ) {return false}
	plugin_key(e, {key = s.K_P, mod = TEST_PRIMARY})
	if !testing.expect(
		t,
		b.bank.mode == .Browse && b.controls && preset_selected(e) != nil,
	) {return false}
	panel := plugin_panel(c)
	c.mx, c.my = panel.x + 449, panel.y + 514
	hit := draw(c, e)
	if !testing.expect_value(t, hit, plugin_action(.PresetLink)) {return false}
	plugin_press(c, e, hit, false, false)
	if !plugin_wait(t, e) ||
	   !testing.expect(
			   t,
			   e.current.revision == before + 2 &&
			   e.current.project.samples[0].preset == e.current.project.plugin_presets[0].id,
		   ) {return false}
	plugin_press(c, e, hit, false, true)
	plugin_key(e, {key = s.K_DELETE})
	if !testing.expect(t, b.bank.mode == .Browse && !edit_busy(e) && b.status.error) {return false}
	for linked in ([2]bool{false, true}) {
		plugin_key(e, {key = s.K_J, mod = TEST_PRIMARY})
		plugin_key(e, {key = s.K_J, mod = TEST_PRIMARY, repeat = true})
		if !plugin_wait(t, e) ||
		   !testing.expect(
				   t,
				   (e.current.project.samples[0].preset != "") == linked && plugin_current(e),
			   ) {return false}
	}
	plugin_close(e)
	dispatch(e, {op = .Plugin, grip = true})
	if !plugin_wait(t, e) ||
	   !testing.expect(
			   t,
			   b.bank.mode == .Browse &&
			   b.controls &&
			   !plugin_ready(b) &&
			   !b.bank.confirm &&
			   preset_selected(e) == &e.current.project.plugin_presets[0] &&
			   e.monitor.job == nil &&
			   e.current.revision == before + 4,
		   ) {return false}
	plugin_key(e, {key = s.K_TAB})
	plugin_text(e, format)
	plugin_key(e, {key = s.K_RETURN})
	if shot := os.get_env("SIG_LINK_SNAPSHOT", context.temp_allocator);
	   snapshot && shot != "" && format == "vst3" {
		c.mx, c.my = 0, 0
		draw(c, e)
		testing.expect(t, screenshot(c, shot))
	}
	plugin_key(e, {key = s.K_RETURN})
	if !testing.expect(t, b.bank.confirm && b.job == nil) {return false}
	plugin_key(e, {key = s.K_RETURN})
	return(
		plugin_wait(t, e) &&
		testing.expect(
			t,
			plugin_ready(b) &&
			b.input == .Song &&
			b.scope == .InMix &&
			b.page.preset.id == e.current.project.samples[0].preset &&
			b.values[0] == 0.25 &&
			e.monitor.job == nil &&
			e.current.revision == before + 4,
		) \
	)
}

// Run the shipped editor -> CLI -> plug-in path using synthetic callbacks.
// The selected MIDI clip and the previously selected mixer strip disagree.
// Only the plug-in can make sound at frame zero. Only Keys can at the fifth eighth of this 5/8 bar.
@(private)
plugin_test_song :: proc(t: ^testing.T, c: ^Canvas, dir, format: string, freeze := false) -> bool {
	e := new(Editor)
	defer free(e)
	e.root = fmt.aprintf("%s/%s-%s.sigproj", dir, "Freeze" if freeze else "Song", format)
	e.manifest = fmt.aprintf("%s/project.json", e.root)
	e.owned_root, e.device, e.octave, e.bars = true, true, KEY_OCTAVE_DEFAULT, 8
	defer close_editor(e)
	if !testing.expect(
		t,
		request(e, "new", `{"name":"Song pass"}`) && refresh(e, true),
	) {return false}
	use_layout(e, workspace.preset(.Studio))
	if !testing.expect(
		t,
		edit(
			e,
			`{"op":"project.meter","numerator":5,"denominator":8},
{"op":"project.tempo","tempo_milli":100000},
{"op":"track.create","id":"lead","name":"Lead"},
{"op":"track.midi_channel","id":"lead","channel":16},
{"op":"mixer.set","track":"lead","gain_db":-6.020599913279624,"pan":0},
{"op":"track.create","id":"keys","name":"Backing"},
{"op":"sound.create","id":"part","name":"Score","kind":"midi"},
{"op":"sound.create","id":"piano","name":"Electric","kind":"keys-v1"},
{"op":"pattern.create","id":"a","name":"Head","bars":1},
{"op":"pattern.create","id":"b","name":"Answer","bars":1},
{"op":"note.insert","id":"n","sample":"part","pattern":"a","tick":0,"duration":8,"key":116,"velocity":127},
{"op":"expression.insert","pattern":"a","id":"wheel","tick":4,"kind":"mod","value":127,"phase":"before"},
{"op":"expression.insert","pattern":"a","id":"pedal","tick":8,"kind":"sustain","value":127,"phase":"before"},
{"op":"expression.insert","pattern":"a","id":"touch","tick":12,"kind":"pressure","value":0,"phase":"before"},
{"op":"expression.insert","pattern":"a","id":"bend","tick":16,"kind":"bend","value":8192,"phase":"before"},
{"op":"expression.insert","pattern":"a","id":"up","tick":24,"kind":"sustain","value":0,"phase":"before"},
{"op":"note.insert","id":"hold","sample":"part","pattern":"a","tick":32,"duration":928,"key":60,"velocity":127},
{"op":"note.insert","id":"m","sample":"piano","pattern":"b","tick":1920,"duration":480,"key":67,"velocity":90},
{"op":"clip.insert","id":"first","pattern":"a","track":"lead","tick":0},
{"op":"clip.insert","id":"second","pattern":"b","track":"keys","tick":0}`,
		),
	) {return false}
	select_clip(e, 0)
	e.grid.row = 0
	e.mix.selected, e.mix.track = true, mix_id("keys")
	b := &e.plugin
	plugin_open(e)
	if !plugin_wait(t, e) {return false}
	plugin_text(e, format)
	plugin_press(c, e, plugin_action(.Open), false, false)
	if !plugin_wait(t, e) {return false}
	plugin_class(e, 1)
	if !plugin_wait(t, e) ||
	   !testing.expect(
			   t,
			   b.input == .Song &&
			   b.scope == .InMix &&
			   plugin_can_listen(b) &&
			   e.monitor.job == nil,
		   ) {return false}
	plugin_set(b, 0, 0.25)
	if !plugin_test_link(t, e, c, format, !freeze) {return false}
	if freeze {return plugin_test_freeze(t, e, c, format)}
	before := e.current.revision
	plugin_key(e, {key = s.K_3, mod = TEST_PRIMARY})
	if !testing.expect(t, b.input == .Lane && b.scope == .Solo) {return false}
	plugin_key(e, {key = s.K_7, mod = TEST_PRIMARY})
	panel := plugin_panel(c)
	c.mx, c.my = panel.x + PLUGIN_SPLIT + 485, panel.y + 457
	if !testing.expect(t, draw(c, e) == plugin_action(.Listen)) {return false}
	plugin_press(c, e, draw(c, e), false, false)
	defer monitor_reap(e, true)
	if !testing.expect(
		t,
		e.monitor.job != nil &&
		e.monitor.job.audition &&
		e.monitor.job.track == "lead" &&
		e.monitor.job.lane == "part" &&
		e.monitor.job.armed == nil,
	) {return false}
	start := time.tick_now()
	lead, keys, muted := false, false, false
	total, read := 0, 0
	block: [256][2]f32
	for time.tick_since(start) < 12 * time.Second {
		monitor_update(e)
		v := monitor_view(e)
		if !v.active {break}
		if !v.ready || read == v.frames {time.sleep(time.Millisecond); continue}
		p := e.monitor.job.region.page
		if read == 0 && !testing.expect_value(t, v.latency, 301) {return false}
		total = v.frames
		count := min(len(block), total - read)
		if int(sync.atomic_load(&p.write)) - read <
		   count {time.sleep(300 * time.Microsecond); continue}
		if read >= 1024 && !muted {
			if shot := os.get_env("SIG_SONG_SNAPSHOT", context.temp_allocator);
			   shot != "" && format == "vst3" {
				c.mx, c.my = 0, 0
				draw(c, e)
				testing.expect(t, screenshot(c, shot))
			}
			plugin_key(e, {key = s.K_B, mod = TEST_PRIMARY})
			if !testing.expect(
				t,
				monitor_view(e).bypassed && !monitor_key(e, s.K_Z, 60, true),
			) {return false}
			muted = true
		}
		process(&e.rt, block[:count])
		for frame, i in block[:count] {
			// 30 frames/tick. Channel 16 halves key 116. Check the
			// first block boundaries after the bridge's startup ramp.
			at := read + i
			if at >= 32 && at < 1024 {
				level: f32
				switch at {
				case 32 ..< 120:
					level = 0.0625
				case 120 ..< 360, 960 ..< 1024:
					level = 0.25
				case 480 ..< 720:
					level = 0.125
				}
				if !testing.expectf(
					t,
					frame == [2]f32{level, -level / 2},
					"%s Song frame %d got %v expected left %g",
					format,
					at,
					frame,
					level,
				) {return false}
			}
			if abs(frame.x) > 0.001 {
				if read + i < 1024 {lead = true}
				if read + i >= 1920 * 30 {keys = true}
			}
		}
		read += count
	}
	if !testing.expectf(
		t,
		read == total &&
		lead &&
		keys &&
		muted &&
		!b.status.error &&
		!monitor_view(e).active &&
		e.current.revision == before &&
		!transport_running(&e.rt),
		"Song %s %d/%d, lead %v keys %v. %s",
		format,
		read,
		total,
		lead,
		keys,
		string(b.status.hint[:b.status.hint_size]),
	) {return false}
	plugin_key(e, {key = s.K_L, mod = TEST_PRIMARY})
	if !testing.expect(t, monitor_view(e).audition) {return false}
	// A quick replay may be held briefly while the preceding child closes.
	start = time.tick_now()
	for monitor_view(e).active &&
	    !monitor_view(e).ready &&
	    time.tick_since(start) < 5 * time.Second {
		monitor_update(e)
		time.sleep(time.Millisecond)
	}
	if !testing.expect(
		t,
		monitor_view(e).ready && monitor_view(e).position == 0 && !monitor_view(e).bypassed,
	) {return false}
	// Changing source must stop the pass without arming a live instrument.
	plugin_key(e, {key = s.K_2, mod = TEST_PRIMARY})
	if !testing.expect(t, b.input == .Note && b.scope == .Solo && !monitor_view(e).active) ||
	   !plugin_wait(t, e) {return false}

	// No audio device is needed for either kind of print. A full mix or
	// stem export must never modify the arrangement.
	e.device = false
	plugin_key(e, {key = s.K_7, mod = TEST_PRIMARY})
	if shot := os.get_env("SIG_STEM_SNAPSHOT", context.temp_allocator);
	   shot != "" && format == "vst3" {
		c.mx, c.my = 0, 0
		draw(c, e)
		testing.expect(t, screenshot(c, shot))
	}
	c.mx, c.my = panel.x + PLUGIN_SPLIT + 305, panel.y + 457
	if !testing.expect(t, draw(c, e) == plugin_action(.Stem)) {return false}
	plugin_press(c, e, draw(c, e), false, false)
	if !testing.expect(
		   t,
		   b.job != nil && b.job.lane == "part" && !b.job.in_mix && !b.job.place_lane,
	   ) ||
	   !plugin_wait(t, e) {return false}
	plugin_key(e, {key = s.K_RETURN, mod = TEST_PRIMARY | s.KMOD_SHIFT})
	if !testing.expect(t, b.job != nil && b.job.in_mix && !b.job.place_lane) ||
	   !plugin_wait(t, e) {return false}
	if !testing.expect(
		t,
		e.current.revision == before && len(e.current.project.audio_clips) == 0,
	) {return false}

	// Add the dry instrument on its own track. It should pass through
	// that track's inserts once and stay in sync from frame zero.
	e.settings.current.recording_offset_frames = 789
	plugin_key(e, {key = s.K_RETURN, mod = TEST_PRIMARY})
	if !testing.expect(t, b.job != nil && !b.job.in_mix && b.job.place_lane) ||
	   !plugin_wait(t, e) {return false}
	if !testing.expect(
		t,
		!b.active && e.recorder.job != nil && wait_placement(e),
		string(e.hint[:e.hint_size]),
	) {return false}
	p := e.current.project
	if !testing.expect(
		t,
		e.current.revision == before + 1 &&
		len(p.audio_clips) == 1 &&
		len(p.clips) == 3 &&
		p.clips[2].track == "lead" &&
		p.clips[2].tick == 0 &&
		p.audio_clips[0].start_frame == 0 &&
		p.clips[0].id == "first" &&
		!p.clips[0].muted,
		string(e.hint[:e.hint_size]),
	) {return false}
	dispatch(e, {op = .Undo})
	if !plugin_wait(t, e) {return false}
	return testing.expect(
		t,
		len(e.current.project.audio_clips) == 0 &&
		len(e.current.project.clips) == 2 &&
		e.current.project.patterns[0].notes[0].sample == "part",
	)
}
