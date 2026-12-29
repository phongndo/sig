package main

import "../../src/pluginstate"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

// Called only by the isolated synthetic module suite. The child runs
// dummy video and cannot create a visible window.
@(private)
plugin_test_window :: proc(t: ^testing.T, e: ^Editor, c: ^Canvas, dir, format: string) -> bool {
	b := &e.plugin
	panel := plugin_panel(c)
	before := b.page
	revision := e.current.revision

	// Saving and re-opening previous state must never run an editor.
	if !testing.expect(
		t,
		b.job == nil && before.task == .Inspect && len(before.state) > 0,
	) {return false}
	for seed, i in ([2]f64{0.125, 0.25}) {
		plugin_set(b, 0, seed)
		if !plugin_window_launch(t, e, c, false) || !plugin_wait(t, e, true) {return false}
		api := "CLAP" if format == "clap" else "VST3"
		want := fmt.tprintf("No %s editor. Use Sig’s parameter controls.", api)
		if i == 1 {want = fmt.tprintf("invalid %s editor size", api)}
		testing.expect_value(t, string(b.status.hint[:b.status.hint_size]), want)
		testing.expect(t, b.page == before && b.values[0] == seed)
	}
	if format == "clap" {
		plugin_set(b, 0, 0.0625)
		if !plugin_window_launch(t, e, c, false) || !plugin_wait(t, e) {return false}
		testing.expect(t, b.page == before && b.values[0] == 0.0625)
	}
	for seed, i in ([4]f64{0.5, 0.375, 0.4375, 0.1875}) {
		plugin_set(b, 0, seed)
		if !plugin_window_launch(t, e, c, true) {return false}
		c.mx, c.my = panel.x + 780, panel.y + 516
		if i > 0 {c.mx = panel.x + 645}
		a := draw(c, e)
		if !testing.expect(t, a == plugin_action(.Cancel if i == 0 else .UseEdits)) {return false}
		plugin_press(c, e, a, false, false)
		if !plugin_wait(t, e, i != 0) {return false}
		testing.expect(t, b.page == before && b.values[0] == seed)
		if i == 1 {
			want :=
				"cannot capture CLAP state" if format == "clap" else "cannot capture VST3 component state"
			testing.expect_value(t, string(b.status.hint[:b.status.hint_size]), want)
		} else if i == 2 {
			testing.expect_value(
				t,
				string(b.status.hint[:b.status.hint_size]),
				"Plug-in editor exited unexpectedly",
			)
		} else if i == 3 {
			testing.expect_value(
				t,
				string(b.status.hint[:b.status.hint_size]),
				"Saving plug-in editor changes timed out",
			)
		}
	}
	// 0.75 is a pending override over the original file's 0.5. Opening
	// twice requires both the hidden preset flag and the latest host value.
	plugin_set(b, 0, 0.75)
	for value in ([2]f64{0.625, 0.875}) {
		if !plugin_window_launch(t, e, c, true) {return false}
		c.mx, c.my = panel.x + 645, panel.y + 516
		plugin_press(c, e, draw(c, e), false, false)
		if !plugin_wait(t, e) {return false}
		if !testing.expect(
			t,
			b.page.task == .Window && b.values[0] == value && e.current.revision == revision,
		) {return false}
		context.allocator = context.temp_allocator
		state, why := pluginstate.decode(format, b.page.reply.id, b.page.state)
		if !testing.expect(
			t,
			why == "" &&
			state.native &&
			len(state.controls) == 1 &&
			state.controls[0].value == value,
		) {return false}
	}
	path := fmt.tprintf("%s/Editor %s.sigstate", dir, format)
	b.choosing, b.dialog = true, .PluginSave
	plugin_dialog(e, .PluginSave, path)
	if !plugin_wait(t, e) || !testing.expect(t, os.is_file(path)) {return false}
	plugin_set(b, 0, 0.25)
	b.choosing, b.dialog = true, .PluginLoad
	plugin_dialog(e, .PluginLoad, path)
	if !plugin_wait(t, e) || !testing.expect(t, b.values[0] == 0.875) {return false}
	plugin_set(b, 0, 0.5)
	return testing.expect(t, os.remove(path) == nil)
}

@(private)
plugin_window_launch :: proc(t: ^testing.T, e: ^Editor, c: ^Canvas, wait: bool) -> bool {
	p := plugin_panel(c)
	c.mx, c.my = p.x + 730, p.y + 20
	a := draw(c, e)
	if !testing.expect(t, a == plugin_action(.OpenEditor)) {return false}
	plugin_press(c, e, a, false, false)
	if !wait {return true}
	start := time.tick_now()
	b := &e.plugin
	for b.worker != nil &&
	    b.window_status != .Editing &&
	    time.tick_since(start) < 6 * time.Second {
		plugin_poll(e)
		time.sleep(4 * time.Millisecond)
	}
	return testing.expect(
		t,
		b.worker != nil && b.window_status == .Editing,
		string(b.status.hint[:b.status.hint_size]),
	)
}

// Inactive editor -> fresh live worker, with no audio device. The visible
// 0.625 gain and the hidden half-volume flag must both survive the transfer.
@(private)
plugin_window_live :: proc(t: ^testing.T, e: ^Editor, c: ^Canvas, reference: f32) -> bool {
	b := &e.plugin
	plugin_set(b, 0, 0.75)
	if !plugin_window_launch(t, e, c, true) {return false}
	panel := plugin_panel(c)
	c.mx, c.my = panel.x + 645, panel.y + 516
	plugin_press(c, e, draw(c, e), false, false)
	if !plugin_wait(t, e) || !testing.expect(t, b.values[0] == 0.625) {return false}
	plugin_live_toggle(e)
	if _, ok := plugin_test_level(t, e, 0); !ok {return false}
	c.mx, c.my = panel.x + 730, panel.y + 20
	testing.expect(t, draw(c, e) != plugin_action(.OpenEditor))
	plugin_press(c, e, plugin_action(.OpenEditor), false, false)
	if !testing.expect(t, b.job == nil && monitor_view(e).ready) {return false}
	plugin_key(e, {key = s.K_Z})
	if _, ok := plugin_test_level(t, e, reference * 0.625); !ok {return false}
	plugin_key(e, {key = s.K_ESCAPE})
	return(
		plugin_wait(t, e, true) &&
		testing.expect_value(
			t,
			string(b.status.hint[:b.status.hint_size]),
			"Stop live before opening the plug-in editor",
		) \
	)
}
