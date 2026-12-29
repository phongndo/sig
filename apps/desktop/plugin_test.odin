package main

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import bridge "../../src/monitor"
import "../../src/preferences"
import "../../src/workspace"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import s "vendor:sdl3"
import "vendor:sdl3/ttf"

@(private)
plugin_wait :: proc(t: ^testing.T, e: ^Editor, expect_error := false) -> bool {
	start := time.tick_now()
	for (e.plugin.worker != nil || e.monitor.stopping || edit_busy(e)) &&
	    time.tick_since(start) < 10 * time.Second {
		plugin_poll(e)
		monitor_update(e)
		edit_poll(e)
		time.sleep(time.Millisecond * 4)
	}
	b := &e.plugin
	return testing.expect(
		t,
		b.worker == nil && !edit_busy(e) && !e.monitor.stopping && b.status.error == expect_error,
		string(b.status.hint[:b.status.hint_size]),
	)
}

// Supply the result normally returned by the native chooser, including
// cancellation. The test runner never opens a system panel.
@(private)
plugin_test_state :: proc(t: ^testing.T, e: ^Editor, c: ^Canvas, dir, format: string) -> bool {
	b := &e.plugin
	panel := plugin_panel(c)
	c.mx, c.my = panel.x + PLUGIN_SPLIT + 500, panel.y + 105
	if !testing.expect(t, draw(c, e) == plugin_action(.SaveState)) {return false}
	c.mx = panel.x + PLUGIN_SPLIT + 376
	if !testing.expect(t, draw(c, e) == plugin_action(.LoadState)) {return false}
	path := fmt.tprintf("%s/Settings %s.sigstate", dir, format)
	open := proc(e: ^Editor, kind: Dialog_Kind, path: string) {
		e.plugin.choosing, e.plugin.dialog = true, kind
		plugin_dialog(e, kind, path)
	}
	open(e, .PluginLoad, "")
	testing.expect(t, !b.choosing && b.worker == nil)
	open(e, .PluginSave, path[:len(path) - len(".sigstate")])
	if !plugin_wait(t, e) || !testing.expect(t, os.is_file(path)) {return false}
	plugin_set(b, 0, 0.125)
	open(e, .PluginSave, path)
	if !plugin_wait(t, e, true) {return false}
	testing.expect_value(t, b.values[0], 0.125)
	open(e, .PluginLoad, path)
	if !plugin_wait(t, e) {return false}
	if !testing.expect(t, b.page.reply.state_kind == "native" && b.values[0] == 0.5) {return false}
	// A rejected file cannot discard the loaded state or pending edits.
	plugin_set(b, 0, 0.75)
	page := b.page
	open(e, .PluginLoad, fmt.tprintf("%s/bad-%s.sigstate", dir, format))
	if !plugin_wait(t, e, true) {return false}
	testing.expect(t, b.page == page && b.values[0] == 0.75)
	plugin_set(b, 0, 0.5)
	// Subsequent preview uses the immutable copy held by the page.
	return testing.expect(t, os.remove(path) == nil)
}

// Run only from tests/pluginhost.py --desktop. Requires the test-only folder
// and CLI produced by that harness. No audio device or user catalog access.
@(test)
plugin_desktop :: proc(t: ^testing.T) {
	when !#config(SIG_PLUGIN_TEST, false) {return}
	dir := os.get_env("SIG_PLUGIN_DIR", context.temp_allocator)
	if !testing.expect(
		t,
		os.is_absolute_path(dir) &&
		os.is_absolute_path(os.get_env("SIG_CLI", context.temp_allocator)),
	) {return}
	if !testing.expect(
		t,
		os.exists(fmt.tprintf("%s/Trusted clap.clap", dir)) &&
		os.exists(fmt.tprintf("%s/Trusted vst3.vst3", dir)),
	) {return}
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO}), string(s.GetError())) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true), string(s.GetError())) {return}
	c.theme = preferences.theme_default()
	e := Editor {
		root       = fmt.aprintf("%s/Render.sigproj", dir),
		manifest   = fmt.aprintf("%s/Render.sigproj/project.json", dir),
		owned_root = true,
		device     = true,
		octave     = KEY_OCTAVE_DEFAULT,
		bars       = 8,
	}
	defer close_editor(&e)
	if !testing.expect(
		t,
		request(&e, "studio", `{"name":"Plug-in test"}`) && refresh(&e, true),
	) {return}
	if !plugin_watchdog(t, &e) {return}
	use_layout(&e, workspace.preset(.Studio))
	select_clip(&e, 0)
	for format in ([2]string{"clap", "vst3"}) {
		rev := e.current.revision
		count := len(e.current.project.samples)
		e.grid.row = model.index(e.current.project.samples, "kick")
		dispatch(&e, {op = .Plugin})
		if !plugin_wait(t, &e) {return}
		b := &e.plugin
		if !testing.expect(t, b.active && b.files.count == 2 && b.page == nil) {return}
		plugin_text(&e, format)
		if !testing.expect(t, b.files.count == 1 && b.worker == nil && b.page == nil) {return}
		panel := plugin_panel(&c)
		c.mx, c.my = panel.x + 760, panel.y + 516
		action := draw(&c, &e)
		if !testing.expect(t, action == plugin_action(.Open)) {return}
		plugin_press(&c, &e, action, false, false)
		if !plugin_wait(t, &e) || !testing.expect(t, plugin_ready(b)) {return}
		if !testing.expect(t, b.page.reply.format == format && b.params.count == 1) {return}
		// Effects never expose or arm the live instrument shortcut.
		plugin_key(&e, {key = s.K_L, mod = s.KMOD_GUI})
		testing.expect(t, !monitor_view(&e).active && !b.status.error)
		plugin_text(&e, "gain")
		testing.expect_value(t, b.params.count, 1)
		plugin_key(&e, {key = s.K_RETURN})
		plugin_text(&e, "0.5")
		plugin_key(&e, {key = s.K_RETURN})
		testing.expect_value(t, b.values[0], 0.5)
		track := plugin_track(&c, 0)
		c.mx, c.my, c.pressed = track.x, track.y + 6, true
		action = draw(&c, &e)
		testing.expect(t, action == plugin_action(.Slider))
		plugin_press(&c, &e, action, false, false)
		testing.expect_value(t, b.values[0], 0.0)
		c.mx, c.pressed = track.x + track.w - 1, false
		plugin_motion(&c, &e)
		testing.expect_value(t, b.values[0], b.page.reply.parameters[0].max)
		plugin_press(&c, &e, action, true, false)
		testing.expect_value(t, b.values[0], b.page.reply.parameters[0].default_value)
		plugin_set(b, 0, 0.5)
		if !plugin_test_state(t, &e, &c, dir, format) {return}
		if !plugin_test_window(t, &e, &c, dir, format) {return}
		if !plugin_test_bank(t, &e, &c, format, false) {return}
		rev = e.current.revision
		if path := os.get_env("SIG_PLUGIN_SNAPSHOT", context.temp_allocator);
		   path != "" && format == "vst3" {
			draw(&c, &e)
			testing.expect(t, screenshot(&c, path))
		}
		plugin_render(&e, .Preview)
		if !plugin_wait(t, &e) {return}
		testing.expect(t, e.rt.preview_pending != nil && e.current.revision == rev)
		plugin_class(&e, 1)
		if !plugin_wait(t, &e) || !testing.expect(t, b.page.reply.has_note_input) {return}
		testing.expect(t, len(b.page.state) == 0 && b.page.reply.state_kind == "")
		if !plugin_test_live(t, &e, &c, dir, format) {return}
		if !plugin_test_bank(t, &e, &c, format, true) {return}
		rev = e.current.revision
		b.duration = 300
		plugin_render(&e, .Preview)
		if !plugin_wait(t, &e) {return}
		if !testing.expect(
			t,
			e.rt.preview_pending != nil && e.rt.preview_pending.plan.frames == RATE * 300 / 1000,
		) {return}
		plugin_key(&e, {key = s.K_L, mod = s.KMOD_CTRL})
		testing.expect(t, monitor_view(&e).active)
		plugin_class(&e, -1)
		testing.expect(t, !monitor_view(&e).active)
		if !plugin_wait(t, &e) {return}
		plugin_set(b, 0, 0.5)
		plugin_key(&e, {key = s.K_RETURN, mod = s.KMOD_CTRL})
		if !plugin_wait(t, &e) {return}
		testing.expect(
			t,
			!b.active &&
			len(e.current.project.samples) == count + 1 &&
			e.current.revision == rev + 1,
		)
		testing.expect(
			t,
			model.index(e.current.project.samples, "kick") >= 0 && e.grid.row == count,
		)
		dispatch(&e, {op = .Undo})
		testing.expect_value(t, len(e.current.project.samples), count)
		plugin_open(&e)
		if !plugin_wait(t, &e) {return}
		plugin_inspect(&e)
		plugin_close(&e)
		testing.expect(t, !b.active && b.worker == nil && b.job == nil)
	}
	if !plugin_test_tracks(t, &e, &c) {return}
	for format, i in ([3]string{"clap", "vst3", "clap"}) {
		clip := "call-5" if i == 1 else "main-0"
		select_clip(&e, model.index(e.current.project.clips, clip))
		count := len(e.current.project.samples)
		rev := e.current.revision
		dispatch(&e, {op = .Plugin})
		if !plugin_wait(t, &e) {return}
		b := &e.plugin
		plugin_text(&e, format)
		plugin_key(&e, {key = s.K_RETURN})
		if !plugin_wait(t, &e) {return}
		plugin_class(&e, 1)
		if !plugin_wait(t, &e) {return}
		plugin_key(&e, {key = s.K_3, mod = s.KMOD_CTRL})
		if !testing.expect(t, b.input == .Lane) {return}
		panel := plugin_panel(&c)
		if i == 1 {
			c.mx, c.my = panel.x + PLUGIN_SPLIT + 300, panel.y + 21
			action := draw(&c, &e)
			if !testing.expect(
				t,
				action == plugin_action(.Input, int(Plugin_Input.Pattern)),
			) {return}
			plugin_press(&c, &e, action, false, false)
			testing.expect(t, b.input == .Pattern)
			if path := os.get_env("SIG_PLUGIN_FREEZE_SNAPSHOT", context.temp_allocator);
			   path != "" {
				draw(&c, &e)
				testing.expect(t, screenshot(&c, path))
			}
		}
		// Restore a CLI-created instrument snapshot while a clip mode is
		// selected. The loaded settings must reach preview and freeze.
		mode := b.input
		b.choosing, b.dialog = true, .PluginLoad
		plugin_dialog(&e, .PluginLoad, fmt.tprintf("%s/%s-first.sigstate", dir, format))
		if !plugin_wait(t, &e) ||
		   !testing.expect(t, b.input == mode && b.values[0] == 0.25) {return}
		testing.expect(t, e.current.revision == rev && b.staged == nil)
		c.mx, c.my = panel.x + 760, panel.y + 516
		action := draw(&c, &e)
		if !testing.expect(t, action == plugin_action(.Add)) {return}
		if i == 1 {
			// One click, without audition, launches the render then commits.
			plugin_press(&c, &e, action, false, false)
			if !plugin_wait(t, &e) {return}
		} else {
			plugin_key(&e, {key = s.K_SPACE})
			if !plugin_wait(t, &e) || !testing.expect(t, b.staged != nil) {return}
			testing.expect(
				t,
				e.rt.preview_pending.plan.frames == model.frame(2 * model.BAR, 106000, RATE),
			)
			take, why := files.read(b.staged.output, 16 << 20)
			if !testing.expect(t, why == "") {return}
			defer delete(take)
			staged := fmt.aprintf("%s", b.staged.dir)
			defer delete(staged)
			if i == 2 {
				// An independent writer advances the head before we accept.
				if !testing.expect(t, request(&e, "redo", "{}")) {return}
				plugin_key(&e, {key = s.K_RETURN, mod = s.KMOD_CTRL})
				testing.expect(t, b.active && b.status.error && b.worker == nil)
				testing.expect(
					t,
					!os.exists(fmt.tprintf("%s/assets/freeze-%d.wav", e.root, rev + 1)),
				)
				plugin_close(&e)
				testing.expect(t, !os.exists(staged))
				continue
			}
			plugin_key(&e, {key = s.K_RETURN, mod = s.KMOD_CTRL})
			if !testing.expect(
				t,
				!b.active && !os.exists(staged) && e.current.revision == rev + 1,
			) {return}
			committed, err := files.read(
				fmt.tprintf("%s/assets/%s.wav", e.root, e.grid.pattern.id),
				16 << 20,
			)
			defer delete(committed)
			testing.expect(t, err == "" && string(take) == string(committed))
		}
		if !testing.expect(
			t,
			!b.active &&
			e.current.revision == rev + 1 &&
			len(e.current.project.samples) == count + 1,
		) {return}
		testing.expect(
			t,
			e.current.plan != nil &&
			e.grid.clip.id == clip &&
			e.grid.pattern.id == e.current.project.samples[count].id,
		)
		if i == 1 {testing.expect(t, len(e.grid.pattern.notes) == 1)}
		dispatch(&e, {op = .Undo})
		testing.expect(t, len(e.current.project.samples) == count && e.current.revision == rev + 2)
	}

}

// The two fixtures produce a steady level and an inverted half-gain right
// channel. Drive the real callback manually and ignore startup and underruns.
@(private)
plugin_test_level :: proc(t: ^testing.T, e: ^Editor, expected: f32) -> (f32, bool) {
	start := time.tick_now()
	out: [128][2]f32
	for time.tick_since(start) < 5 * time.Second {
		monitor_update(e)
		before := monitor_view(e)
		if !before.active {break}
		if !before.ready {time.sleep(time.Millisecond); continue}
		time.sleep(3 * time.Millisecond)
		process(&e.rt, out[:])
		if before.underruns != monitor_view(e).underruns {continue}
		left, right := out[127].x, out[127].y
		if expected < 0 && left > 0 || expected >= 0 && abs(left - expected) < 1e-5 {
			return left, testing.expect(t, right == -0.5 * left)
		}
	}
	b := &e.plugin
	testing.expect(
		t,
		false,
		fmt.tprintf(
			"Expected level %g, got %g. %s",
			expected,
			out[127].x,
			string(b.status.hint[:b.status.hint_size]),
		),
	)
	return 0, false
}

@(private)
plugin_test_live :: proc(t: ^testing.T, e: ^Editor, c: ^Canvas, dir, format: string) -> bool {
	b := &e.plugin
	release_audition(&e.rt)
	plugin_text(e, "lev")
	r := plugin_panel(c)
	c.mx, c.my = r.x + 71, r.y + 512
	if !testing.expect(
		t,
		draw(c, e) == plugin_action(.Live) && !monitor_view(e).active,
	) {return false}
	plugin_key(e, {key = s.K_L, mod = s.KMOD_CTRL | s.KMOD_SHIFT})
	testing.expect(t, !monitor_view(e).active)
	plugin_key(e, {key = s.K_L, mod = s.KMOD_CTRL})
	plugin_key(e, {key = s.K_L, mod = s.KMOD_CTRL, repeat = true})
	plugin_text(e, "l")
	if _, ok := plugin_test_level(t, e, 0); !ok {return false}
	if !testing.expect(
		t,
		e.rt.active == e.monitor.job.armed &&
		e.grid.track != nil &&
		audio.live_track(e.rt.active.plan) ==
			model.index(e.current.project.tracks, e.grid.track.id),
	) {return false}
	if !testing.expect(t, draw(c, e) == plugin_action(.Live)) {return false}
	c.mx = r.x + 262
	if !testing.expect(t, draw(c, e) == plugin_action(.Octave, 1)) {return false}
	plugin_press(c, e, plugin_action(.Octave, 1), false, false)
	testing.expect_value(t, e.octave, KEY_OCTAVE_DEFAULT + 1)
	plugin_key(e, {key = s.K_DOWN, mod = s.KMOD_GUI})
	testing.expect_value(t, e.octave, KEY_OCTAVE_DEFAULT)
	plugin_key(e, {key = s.K_Z})
	plugin_key(e, {key = s.K_Z, repeat = true})
	plugin_text(e, "zz")
	testing.expect_value(t, rename_text(&b.params.query), "lev")
	level, sounded := plugin_test_level(t, e, -1)
	if !sounded {return false}
	serial := b.parameter_serial
	plugin_key(e, {key = s.K_RIGHT})
	testing.expect_value(t, b.parameter_serial, serial + 1)
	plugin_set(b, 0, b.values[0])
	testing.expect_value(t, b.parameter_serial, serial + 1)
	if _, ok := plugin_test_level(t, e, level * 1.02); !ok {return false}
	monitor_update(e)
	pitch, held := monitor_held(e)
	testing.expect(t, pitch == 60 && held == 1)
	if path := os.get_env("SIG_PLUGIN_LIVE_SNAPSHOT", context.temp_allocator);
	   path != "" && format == "vst3" {
		c.mx, c.my = 0, 0
		draw(c, e)
		testing.expect(t, screenshot(c, path))
	}
	// Release belongs to the key-down pitch even across transposition.
	plugin_key(e, {key = s.K_UP, mod = s.KMOD_CTRL})
	testing.expect(t, monitor_key(e, s.K_Z, 0, false))
	if _, ok := plugin_test_level(t, e, 0); !ok {return false}
	if !plugin_midi_loopback(t, e, level * 1.02) {return false}
	plugin_key(e, {key = s.K_DOWN, mod = s.KMOD_CTRL})
	// Playing while dragging is useful for instruments with a short attack.
	track := plugin_track(c, 0)
	c.mx, c.my, c.pressed = track.x + track.w - 1, track.y + 5, true
	plugin_press(c, e, draw(c, e), false, false)
	plugin_key(e, {key = s.K_Q})
	testing.expect(t, b.dragging && b.values[0] == 1)
	if _, ok := plugin_test_level(t, e, level * 2); !ok {return false}
	c.pressed = false
	plugin_motion(c, e)
	// A numeric editor owns text while open. Entering it releases notes.
	plugin_key(e, {key = s.K_RETURN})
	plugin_text(e, "0.5")
	plugin_key(e, {key = s.K_RETURN})
	testing.expect(t, !b.number.active && b.values[0] == 0.5 && monitor_view(e).active)
	if _, ok := plugin_test_level(t, e, 0); !ok {return false}
	plugin_key(e, {key = s.K_SPACE})
	testing.expect(t, transport_running(&e.rt) && b.worker == nil)
	plugin_key(e, {key = s.K_SPACE})
	testing.expect(t, !transport_running(&e.rt))
	plugin_key(e, {key = s.K_BACKSPACE})
	testing.expect_value(t, rename_text(&b.params.query), "lev")
	plugin_key(e, {key = s.K_ESCAPE})
	testing.expect(t, b.active && !monitor_view(e).active)
	if !plugin_wait(t, e) {return false}
	// Invalid native IDs must detach the producer, restore the ordinary song
	// and leave the same instrument immediately available for another try.
	plugin_press(c, e, plugin_action(.Live), false, false)
	if _, ok := plugin_test_level(t, e, 0); !ok {return false}
	p := e.monitor.job.region.page
	if !testing.expect(t, bridge.send_control(p, {0x7fff_ffff, 0.25})) {return false}
	start := time.tick_now()
	out: [128][2]f32
	for monitor_view(e).active && time.tick_since(start) < 5 * time.Second {
		process(&e.rt, out[:])
		monitor_update(e)
		time.sleep(3 * time.Millisecond)
	}
	if !plugin_wait(t, e, true) {return false}
	testing.expect_value(
		t,
		string(b.status.hint[:b.status.hint_size]),
		"Invalid live parameter change. Reopen the plug-in to refresh controls.",
	)
	process(&e.rt, out[:])
	if !testing.expect(
		t,
		e.rt.active == e.current && e.monitor.job == nil && b.active,
	) {return false}
	plugin_press(c, e, plugin_action(.Live), false, false)
	testing.expect(t, monitor_view(e).active)
	plugin_press(c, e, plugin_action(.Search, 1), false, false)
	plugin_text(e, "el")
	if !testing.expect(t, !monitor_view(e).active && rename_text(&b.params.query) == "level") ||
	   !plugin_wait(t, e) {return false}
	if !plugin_window_live(t, e, c, level) {return false}
	return plugin_test_live_recall(t, e, dir, format, level)
}

// The reference note above used the fixture's 0.5 default. Compare the
// actual mixed samples so a correct control readout alone cannot pass.
@(private)
plugin_test_live_recall :: proc(
	t: ^testing.T,
	e: ^Editor,
	dir, format: string,
	reference: f32,
) -> bool {
	b := &e.plugin
	rev := e.current.revision
	path := fmt.tprintf("%s/%s-instrument.sigstate", dir, format)
	b.choosing, b.dialog = true, .PluginLoad
	plugin_dialog(e, .PluginLoad, path)
	if !plugin_wait(t, e) ||
	   !testing.expect(
			   t,
			   b.page.reply.state_kind == "native" && b.page.reply.parameters[0].value == 0.375,
		   ) {return false}
	page := b.page
	for gain, i in ([4]f32{0.375, 0.375, 0.125, 0.375}) {
		if i == 1 {
			// Replace the source with a valid, louder preset for the same class.
			replacement := fmt.tprintf("%s/%s-second.sigstate", dir, format)
			if !testing.expect(t, os.remove(path) == nil && os.rename(replacement, path) == nil) {
				return false
			}
		} else if i == 2 {
			if !testing.expect(t, os.remove(path) == nil) {return false}
		}
		testing.expect_value(t, b.values[0], f64(gain))
		plugin_key(e, {key = s.K_L, mod = s.KMOD_CTRL})
		if _, ok := plugin_test_level(t, e, 0); !ok {return false}
		// Only the explicit edit should require a host override on rearm.
		testing.expect_value(t, e.monitor.job.region.page.initial_count, 1 if i == 2 else 0)
		plugin_key(e, {key = s.K_Z})
		if _, ok := plugin_test_level(t, e, reference * 2 * gain); !ok {return false}
		if i == 1 || i == 2 {
			edit: f32 = 0.125 if i == 1 else 0.375
			plugin_set(b, 0, f64(edit))
			if _, ok := plugin_test_level(t, e, reference * 2 * edit); !ok {return false}
		}
		plugin_key(e, {key = s.K_ESCAPE})
		if !plugin_wait(t, e) ||
		   !testing.expect(
				   t,
				   e.monitor.job == nil && b.page == page && e.current.revision == rev,
			   ) {return false}
	}
	return plugin_test_live_save(t, e, dir, format, reference)
}

// Key 113 latches a half-level switch that neither fixture exposes as a
// parameter. Only the child that received the note can save this setting.
@(private)
plugin_test_live_save :: proc(
	t: ^testing.T,
	e: ^Editor,
	dir, format: string,
	reference: f32,
) -> bool {
	b := &e.plugin
	rev, original := e.current.revision, b.page
	name := fmt.aprintf("%s/Live %s", dir, format)
	defer delete(name)
	path := fmt.aprintf("%s.sigstate", name)
	defer delete(path)
	other := fmt.aprintf("%s/Failed %s.sigstate", dir, format)
	defer delete(other)
	plugin_live_toggle(e)
	if _, ok := plugin_test_level(t, e, 0); !ok {return false}
	if !testing.expect(t, plugin_begin_choice(e, .PluginSave)) {return false}
	plugin_dialog(e, .PluginSave, "")
	if !testing.expect(t, monitor_view(e).ready && b.job == nil) {return false}
	// The chooser releases any held notes. Drain that panic before playing.
	start := time.tick_now()
	for sync.atomic_load(&e.monitor.job.region.page.panic) {
		if !testing.expect(t, time.tick_since(start) < 2 * time.Second) {return false}
		if _, ok := plugin_test_level(t, e, 0); !ok {return false}
	}
	if !testing.expect(t, monitor_key(e, s.K_Z, 113, true)) {return false}
	if _, ok := plugin_test_level(t, e, reference * 0.375); !ok {return false}
	plugin_set(b, 0, 0.125)
	if _, ok := plugin_test_level(t, e, reference * 0.125); !ok {return false}
	// A reset still waiting for the next UI tick must win over the last
	// processed gain, even when it matches the original loaded preset.
	plugin_set(b, 0, 0.375)
	if !testing.expect(t, plugin_begin_choice(e, .PluginSave)) {return false}
	plugin_dialog(e, .PluginSave, name)
	testing.expect(
		t,
		!monitor_view(e).active && b.job != nil && !plugin_begin_choice(e, .PluginSave),
	)
	if !plugin_wait(t, e) || !testing.expect(t, b.page == original && b.job == nil) {return false}
	testing.expect_value(
		t,
		string(b.status.hint[:b.status.hint_size]),
		"Saved live instrument state",
	)
	data, err := files.read(path, PLUGIN_STATE_LIMIT)
	if !testing.expect_value(t, err, "") {return false}
	defer delete(data)
	plugin_test_save_guard(t, dir, format, b.page.reply.id, path, other)
	if !testing.expect(t, plugin_begin_choice(e, .PluginLoad)) {return false}
	plugin_dialog(e, .PluginLoad, path)
	if !plugin_wait(t, e) || !testing.expect(t, b.values[0] == 0.375) {return false}
	plugin_live_toggle(e)
	if _, ok := plugin_test_level(t, e, 0); !ok {return false}
	plugin_key(e, {key = s.K_Z})
	if _, ok := plugin_test_level(t, e, reference * 0.375); !ok {return false}
	plugin_set(b, 0, 0.25)
	if _, ok := plugin_test_level(t, e, reference * 0.25); !ok {return false}
	if !testing.expect(t, plugin_begin_choice(e, .PluginSave)) {return false}
	plugin_dialog(e, .PluginSave, path)
	if !plugin_wait(t, e, true) {return false}
	after, why := files.read(path, PLUGIN_STATE_LIMIT)
	defer delete(after)
	testing.expect(t, why == "" && string(after) == string(data))
	page := b.page
	// A failed native capture must not silently fall back to a fresh instance.
	plugin_live_toggle(e)
	if _, ok := plugin_test_level(t, e, 0); !ok {return false}
	if !testing.expect(t, monitor_key(e, s.K_Q, 114, true)) {return false}
	if _, ok := plugin_test_level(t, e, reference * 0.25); !ok {return false}
	if !testing.expect(t, plugin_begin_choice(e, .PluginSave)) {return false}
	plugin_dialog(e, .PluginSave, other)
	if !plugin_wait(t, e, true) {return false}
	want :=
		"cannot capture CLAP state" if format == "clap" else "cannot capture VST3 component state"
	testing.expect_value(t, string(b.status.hint[:b.status.hint_size]), want)
	// A stale dialog completion must not start a replacement child.
	plugin_live_toggle(e)
	if _, ok := plugin_test_level(t, e, 0); !ok {return false}
	if !testing.expect(t, plugin_begin_choice(e, .PluginSave)) {return false}
	monitor_stop(e)
	if !plugin_wait(t, e) {return false}
	plugin_dialog(e, .PluginSave, other)
	return testing.expect(
		t,
		b.job == nil &&
		b.status.error &&
		b.page == page &&
		b.values[0] == 0.25 &&
		e.current.revision == rev &&
		!os.exists(other),
	)
}

// Even valid bytes must not reach the destination when the child crashes
// after staging, returns without acknowledging the request, or is cancelled.
@(private)
plugin_test_save_guard :: proc(t: ^testing.T, dir, format, id, staged, destination: string) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	page := bridge.Page {
		phase = .Captured,
	}
	save := Plugin_Job {
		task       = .Save,
		format     = format,
		id         = id,
		state_path = destination,
	}
	job := Monitor_Job {
		capture = &save,
		region = {page = &page},
	}
	testing.expect_value(t, monitor_finish(&job, staged, "Child failed"), "Child failed")
	page.phase = .Stopped
	testing.expect_value(
		t,
		monitor_finish(&job, staged, ""),
		"Instrument exited without saving state",
	)
	page.phase = .Captured
	save.cancel = true
	testing.expect_value(t, monitor_finish(&job, staged, ""), "Cancelled")
	save.cancel = false
	save.id = "another-class"
	testing.expect_value(t, monitor_finish(&job, staged, ""), "state class ID mismatch")
	save.id = id
	bad := fmt.tprintf("%s/bad-%s.sigstate", dir, format)
	testing.expect_value(t, monitor_finish(&job, bad, ""), "invalid plug-in state layout")
	save.expected = make(map[u32]Saved_Control)
	save.expected[10] = {0.125, true}
	testing.expect_value(
		t,
		monitor_finish(&job, staged, ""),
		"Unexpected saved instrument control",
	)
	save.expected[10] = {0.375, true}
	save.expected[11] = {0.5, true}
	testing.expect_value(t, monitor_finish(&job, staged, ""), "Missing saved instrument control")
	testing.expect(t, !os.exists(destination))
}

// An idle Sig process with a pipe kept open models a module stuck in a
// native call. The supervisor must regain control even if it never exits.
@(private)
plugin_watchdog :: proc(t: ^testing.T, e: ^Editor) -> bool {
	cli := plugin_cli()
	defer delete(cli)
	read, write, err := os.pipe()
	if !testing.expect(t, err == nil) {return false}
	defer os.close(read)
	defer os.close(write)
	cases := [?]struct {
		listen, stop, capture, cancel: bool,
		want:                          string,
	} {
		{false, true, false, false, "Instrument stopped"},
		{false, false, false, false, "Instrument stopped responding"},
		{false, true, true, false, "Saving live instrument state timed out"},
		{false, true, true, true, "Cancelled"},
		{true, true, false, false, "Effect stopped"},
		{true, false, false, false, "Effect process stopped responding"},
	}
	for check in cases {
		region, ok := bridge.create(128, 120_000, nil)
		if !testing.expect(t, ok) {return false}
		job := Monitor_Job {
			region   = region,
			audition = check.listen,
		}
		defer bridge.close(&job.region)
		args := []string{cli, "mcp", "--project", e.root}
		child, why := os.process_start({command = args, stdin = read})
		if !testing.expect(t, why == nil) {return false}
		save := Plugin_Job {
			cancel = check.cancel,
		}
		if check.capture {job.capture = &save}
		job.region.page.stop = check.stop
		job.region.page.progress = 1
		result := monitor_supervise(&job, child, 50 * time.Millisecond)
		if !testing.expect_value(t, result, check.want) {return false}
	}
	return true
}
