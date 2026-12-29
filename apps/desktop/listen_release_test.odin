package main

import bridge "../../src/monitor"
import "../../src/workspace"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import s "vendor:sdl3"
import "vendor:sdl3/ttf"

// The release harness runs this test offline. The CLI imports a constant
// stereo signal and the packaged worker loads the two trusted fixtures.
@(test)
listen_release :: proc(t: ^testing.T) {
	when !#config(SIG_LISTEN_SMOKE, false) {return}
	// Check the mapping lifetime separately from plug-in discovery. The
	// worker must be able to attach between publication and unlink.
	{
		parent, ok := bridge.create(128, 120_000, nil, true)
		if !testing.expect(t, ok) {return}
		defer bridge.close(&parent)
		key := bridge.name(&parent)
		client, opened := bridge.attach(key, true)
		if !testing.expect(t, opened, "Cannot open the published audio mapping") {return}
		defer bridge.close(&client)
		bridge.unlink(&parent)
		late, reopened := bridge.attach(key, true)
		if reopened {bridge.close(&late)}
		if !testing.expect(t, !reopened, "Mapping still open by name after unlink") {return}
		sync.atomic_store(&client.page.wet, u32(731))
		if !testing.expect_value(t, sync.atomic_load(&parent.page.wet), 731) {return}
	}
	dir := os.get_env("SIG_PLUGIN_DIR", context.temp_allocator)
	if !testing.expect(t, os.is_absolute_path(dir)) {return}
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO}), string(s.GetError())) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true), string(s.GetError())) {return}
	e := Editor {
		root       = fmt.aprintf("%s/Listen.sigproj", dir),
		manifest   = fmt.aprintf("%s/Listen.sigproj/project.json", dir),
		owned_root = true,
		device     = true, // Call process directly. No device, MIDI or real-time pacing.
		bars       = 8,
	}
	defer close_editor(&e)
	if !testing.expect(t, refresh(&e, true) && e.current.revision == 1) {return}
	e.outputs.actual_frames = 2048
	use_layout(&e, workspace.preset(.Studio))
	select_clip(&e, 0)
	b := &e.plugin
	for format, i in ([2]string{"clap", "vst3"}) {
		if !testing.expect(t, configure_snapshot(&c, 1060, 680, 1 + i)) {return}
		testing.expect_value(t, string(ttf.GetFontStyleName(c.fonts[.Bold])), "SemiBold")
		for text in ([2]string{"Ctrl B", "Ctrl L"}) {
			width := measure_width(&c, .Small, text)
			testing.expectf(t, width > 0 && width <= 45, "%s width: %d", text, width)
		}
		testing.expect(t, measure_width(&c, .Bold, "Bypass") <= 56)
		testing.expect(t, measure_width(&c, .Bold, "Listen") <= 52)
		testing.expect(t, measure_width(&c, .Small, "Ctrl R") <= 42)
		for title in ([?]string{"Record", "Finish", "Arming", "Saving…", "Cancel"}) {
			testing.expect(t, measure_width(&c, .Bold, title) <= 58, title)
		}
		dispatch(&e, {op = .Plugin})
		if !plugin_wait(t, &e) || !testing.expect_value(t, b.files.count, 2) {return}
		plugin_text(&e, format)
		if !testing.expect_value(t, b.files.count, 1) ||
		   !testing.expect_value(
				   t,
				   plugin_item(b).basename,
				   fmt.tprintf("Sig Test.%s", format),
			   ) {return}
		key_event(&e, {key = s.K_RETURN})
		if !plugin_wait(t, &e) ||
		   !testing.expect(t, plugin_ready(b) && b.page.reply.format == format) {return}
		key_event(&e, {key = s.K_RETURN})
		plugin_text(&e, "0.5")
		key_event(&e, {key = s.K_RETURN})
		if !testing.expect(t, len(b.values) == 1 && b.values[0] == 0.5) {return}
		focus := e.space.focus
		key_event(&e, {key = s.K_5, mod = s.KMOD_LCTRL})
		if !testing.expect(
			t,
			b.input == .Track && b.scope == .Solo && listen_id(&b.track) == "src",
		) {return}
		key_event(&e, {key = s.K_6, mod = s.KMOD_LCTRL})
		if !testing.expect(t, b.scope == .InMix && e.space.focus == focus) {return}
		panel := plugin_panel(&c)
		c.mx, c.my = panel.x + 751, panel.y + 515
		if !testing.expect_value(t, draw(&c, &e), plugin_action(.Listen)) {return}
		key_event(&e, {key = s.K_L, mod = s.KMOD_LCTRL})
		if !listen_samples(t, &e, format, 0.125) {return}
		c.mx, c.my = panel.x + 69, panel.y + 511
		if !testing.expect_value(t, draw(&c, &e), plugin_action(.Bypass)) {return}
		key_event(&e, {key = s.K_B, mod = s.KMOD_LCTRL})
		key_event(&e, {key = s.K_B, mod = s.KMOD_LCTRL, repeat = true})
		if !testing.expect(t, monitor_view(&e).bypassed) ||
		   !listen_samples(t, &e, format, 0.25) {return}
		action := draw(&c, &e)
		if !testing.expect(
			t,
			screenshot(&c, fmt.tprintf("%s/%s-listen.png", dir, format)),
		) {return}
		plugin_press(&c, &e, action, false, false)
		if !testing.expect(t, !monitor_view(&e).bypassed) ||
		   !listen_samples(t, &e, format, 0.125) {return}
		c.mx, c.my = panel.x + 751, panel.y + 515
		if !testing.expect_value(t, draw(&c, &e), plugin_action(.Listen)) {return}
		if i == 0 {
			key_event(&e, {key = s.K_L, mod = s.KMOD_LCTRL})
		} else {
			key_event(&e, {key = s.K_ESCAPE})
		}
		if !testing.expect(
			   t,
			   !monitor_view(&e).active && b.active && b.scope == .InMix && e.space.focus == focus,
		   ) ||
		   !plugin_wait(t, &e) {return}
		quiet: [64][2]f32
		process(&e.rt, quiet[:])
		testing.expect(t, quiet[63] == {} && e.monitor.job == nil && e.rt.audition.current == nil)
		plugin_close(&e)
		if os.get_env("SIG_TEST_SONG", context.temp_allocator) == "1" &&
		   !plugin_test_song(t, &c, dir, format) {return}
		if os.get_env("SIG_TEST_FROZEN", context.temp_allocator) == "1" &&
		   !plugin_test_song(t, &c, dir, format, freeze = true) {return}
		if !plugin_test_take(t, &c, dir, format) {return}
	}
}

// Drain an entire ring after each gesture, including the initial queue and
// the five millisecond crossfade. Only the final block must be steady.
@(private)
listen_samples :: proc(t: ^testing.T, e: ^Editor, format: string, left: f32) -> bool {
	start := time.tick_now()
	out: [256][2]f32
	count := 0
	for count < bridge.CAPACITY {
		monitor_update(e)
		v := monitor_view(e)
		if !v.audition || time.tick_since(start) >= 15 * time.Second {
			status := &e.plugin.status
			testing.expectf(
				t,
				false,
				"%s stream stopped at %d: %s",
				format,
				count,
				string(status.hint[:status.hint_size]),
			)
			return false
		}
		p := e.monitor.job.region.page
		if !v.ready || int(sync.atomic_load(&p.write)) - v.position < len(out) {
			time.sleep(time.Millisecond)
			continue
		}
		process(&e.rt, out[:])
		count += len(out)
	}
	for sample in out {
		if !testing.expectf(
			t,
			sample == [2]f32{left, -left / 2},
			"%s: expected left %g, got %v",
			format,
			left,
			sample,
		) {return false}
	}
	return testing.expect(t, monitor_view(e).underruns == 0 && e.rt.monitor.current == nil)
}
