package main

import "../../src/files"
import "../../src/model"
import "../../src/plugins"
import "../../src/pluginstate"
import "core:fmt"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

// Called by the isolated plug-in fixture. Check an effect, then the
// instrument of a multi-class module with an internal switch controlled
// only by a MIDI key. A fresh instance cannot reproduce that switch.
@(private)
plugin_test_bank :: proc(
	t: ^testing.T,
	e: ^Editor,
	c: ^Canvas,
	format: string,
	live: bool,
) -> bool {
	b := &e.plugin
	initial := e.current.revision
	count := len(e.current.project.plugin_presets)
	e.writes.enabled = true
	defer {e.writes.enabled = false}
	panel := plugin_panel(c)
	title := fmt.tprintf("%s  ·  %s", "Soft keys" if live else "Mix bus", format)
	gain := 0.375 if live else 0.5
	level: f32
	if live {
		plugin_inspect(e, b.page.reply.id)
		if !plugin_wait(t, e) {return false}
		plugin_set(b, 0, gain)
		plugin_live_toggle(e)
		if _, ok := plugin_test_level(t, e, 0); !ok {return false}
		if !testing.expect(t, monitor_key(e, s.K_Z, 113, true)) {return false}
		ok: bool
		level, ok = plugin_test_level(t, e, -1)
		if !ok {return false}
		plugin_key(e, {key = s.K_S, mod = s.KMOD_CTRL | s.KMOD_SHIFT})
	} else {
		plugin_set(b, 0, gain)
		c.mx, c.my = panel.x + PLUGIN_SPLIT + 244, panel.y + 104
		act := draw(c, e)
		if !testing.expect_value(t, act, plugin_action(.PresetCapture)) {return false}
		plugin_press(c, e, act, false, false)
	}
	if !testing.expect(t, b.bank.mode == .Capture && (b.bank.live != {}) == live) {return false}
	plugin_text(e, title)
	if live {
		// The capture must survive the live child and a failed commit. The
		// second Enter retries the exact payload without a second instance.
		{
			lock, why := files.acquire(e.root)
			if !testing.expect_value(t, why, "") {return false}
			defer files.close(lock)
			plugin_key(e, {key = s.K_RETURN})
			if !plugin_wait(t, e, true) ||
			   !testing.expect(
					   t,
					   b.bank.pending && b.bank.live == {} && e.current.revision == initial,
				   ) {return false}
		}
	}
	plugin_key(e, {key = s.K_RETURN})
	if !testing.expect(t, !live || (edit_busy(e) && b.job == nil)) ||
	   !plugin_wait(t, e) {return false}
	if !testing.expect(
		t,
		b.bank.mode == .Closed &&
		e.current.revision == initial + 1 &&
		plugin_current(e) &&
		len(e.current.project.plugin_presets) == count + 1,
	) {return false}
	v := e.current.project.plugin_presets[count]
	testing.expect_value(t, v.name, title)
	testing.expect_value(t, v.track, e.grid.track.id)
	testing.expect_value(t, v.class_id, b.page.reply.id)
	testing.expect_value(t, v.format, format)
	// Saving must not require manually reloading the preset to play what
	// was just heard. Use an ordinary key, leaving the latch untouched.
	if live {
		plugin_live_toggle(e)
		if _, ok := plugin_test_level(t, e, 0); !ok {return false}
		plugin_key(e, {key = s.K_Z})
		if _, ok := plugin_test_level(t, e, level); !ok {return false}
		monitor_stop(e)
		if !plugin_wait(t, e) {return false}
	}
	testing.expect_value(t, b.page.preset.id, v.id)
	plugin_class(e, -1 if live else 1)
	if !plugin_wait(t, e) || !testing.expect(t, b.page.reply.id != v.class_id) {return false}
	plugin_key(e, {key = s.K_P, mod = s.KMOD_GUI})
	plugin_key(e, {key = s.K_END})
	if !testing.expect(
		t,
		b.bank.mode == .Browse && b.bank.row == count && preset_compatible(e),
	) {return false}
	if path := os.get_env("SIG_PLUGIN_PRESET_SNAPSHOT", context.temp_allocator);
	   path != "" && format == "vst3" && live {
		c.mx, c.my = 0, 0
		draw(c, e)
		testing.expect(t, screenshot(c, path))
	}
	plugin_key(e, {key = s.K_RETURN})
	if !plugin_wait(t, e) ||
	   !testing.expect(
			   t,
			   b.bank.mode == .Closed &&
			   b.page.preset.id == v.id &&
			   b.page.reply.id == v.class_id &&
			   b.values[0] == gain,
		   ) {return false}
	if live {
		plugin_live_toggle(e)
		if _, ok := plugin_test_level(t, e, 0); !ok {return false}
		plugin_key(e, {key = s.K_Z})
		if _, ok := plugin_test_level(t, e, level); !ok {return false}
		monitor_stop(e)
		if !plugin_wait(t, e) {return false}
	}
	return testing.expect_value(t, e.current.revision, initial + 1)
}

// Navigation only needs inert metadata. No module or asset is installed.
@(test)
preset_navigation :: proc(t: ^testing.T) {
	p: model.Project
	items: [16]model.Plugin_Preset
	for &v, i in items {
		v.id = fmt.tprintf("p-%d", i)
		v.name = fmt.tprintf("Piano %02d", i)
		v.format = "clap"
		v.class_id = "org.example.keys"
	}
	p.plugin_presets = items[:]
	slot := Snapshot {
		project = &p,
	}
	e := Editor {
		current = &slot,
	}
	b := &e.plugin
	b.active = true
	plugin_key(&e, {key = s.K_P, mod = s.KMOD_CTRL})
	if !testing.expect(t, b.bank.mode == .Browse && b.bank.count == len(items)) {return}
	plugin_key(&e, {key = s.K_END})
	testing.expect_value(t, b.bank.row, 15)
	testing.expect(t, b.bank.viewport.goal > 0)
	plugin_text(&e, "CLAP 04")
	testing.expect_value(t, b.bank.count, 1)
	if !testing.expect(t, preset_selected(&e) == &items[4]) {return}
	plugin_key(&e, {key = s.K_RETURN})
	testing.expect(t, b.status.error && b.job == nil && b.page == nil)
	mock := Plugin_Job{}
	mock.catalog.items = []plugins.Descriptor{{format = .CLAP, path = "/uninspected.clap"}}
	b.catalog = &mock
	b.files = {
		count   = 1,
		matches = []int{0},
	}
	plugin_key(&e, {key = s.K_RETURN})
	testing.expect(t, b.bank.confirm && b.job == nil)
	plugin_key(&e, {key = s.K_ESCAPE})
	testing.expect(t, !b.bank.confirm && b.bank.mode == .Browse)
	plugin_key(&e, {key = s.K_RETURN})
	plugin_key(&e, {key = s.K_UP})
	testing.expect(t, !b.bank.confirm && b.job == nil)
	b.catalog = nil
	b.files = {}
	plugin_key(&e, {key = s.K_F2})
	plugin_text(&e, "Piano / 藍")
	testing.expect_value(t, rename_text(&b.bank.name), "Piano / 藍")
	plugin_key(&e, {key = s.K_ESCAPE})
	plugin_key(&e, {key = s.K_DELETE})
	testing.expect(t, b.bank.mode == .Remove && b.job == nil)
	e.inode += 1
	testing.expect(t, preset_selected(&e) == nil)
	plugin_key(&e, {key = s.K_RETURN})
	testing.expect(t, b.status.error && !edit_busy(&e) && b.job == nil)
	plugin_key(&e, {key = s.K_ESCAPE})
	plugin_key(&e, {key = s.K_ESCAPE})
	testing.expect(t, b.bank.mode == .Closed && b.active)
}

@(test)
preset_metadata_history :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-preset-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	data := pluginstate.encode(
		"clap",
		{id = "org.test.keys", controls = []pluginstate.Setting{{1, 0.3}}},
	)
	defer delete(data)
	rev := e.current.revision
	// A caller cannot shadow a file argument with captured bytes.
	testing.expect(
		t,
		!commit(&e, "preset_import", `{"id":"p","path":"other.sigstate"}`, {preset_state = data}),
	)
	testing.expect(t, !commit(&e, "preset_import", `{"id":"p"}`, {preset_state = data[:8]}))
	if !testing.expect_value(t, e.current.revision, rev) {return}
	if !testing.expect(
		t,
		commit(&e, "preset_import", `{"id":"p","name":"Keys"}`, {preset_state = data}),
	) {return}
	// Reuse the capture storage. The document may not borrow it.
	for &v in data {v = 0}
	if !testing.expect(
		t,
		len(e.current.project.tracks) > 0 &&
		e.current.project.plugin_presets[0].class_id == "org.test.keys",
	) {return}
	b := &e.plugin
	b.active, b.inode, b.modified, b.revision = true, e.inode, e.modified, e.current.revision
	e.writes.enabled = true
	plugin_key(&e, {key = s.K_P, mod = s.KMOD_CTRL})
	plugin_key(&e, {key = s.K_F2})
	plugin_text(&e, `Soft "keys" / 藍`)
	plugin_key(&e, {key = s.K_RIGHT})
	plugin_key(&e, {key = s.K_RETURN})
	if !testing.expect(t, b.bank.saving && edit_busy(&e)) {return}
	plugin_key(&e, {key = s.K_ESCAPE})
	if !plugin_wait(t, &e) {return}
	v := preset_selected(&e)
	if !testing.expect(
		t,
		v != nil &&
		v.id == "p" &&
		v.name == `Soft "keys" / 藍` &&
		v.track == e.current.project.tracks[0].id,
	) {return}
	testing.expect_value(t, e.current.revision, rev + 2)
	plugin_key(&e, {key = s.K_F2})
	plugin_key(&e, {key = s.K_LEFT})
	plugin_key(&e, {key = s.K_RETURN})
	if !plugin_wait(t, &e) {return}
	testing.expect_value(t, e.current.project.plugin_presets[0].track, "")
	plugin_key(&e, {key = s.K_DELETE})
	plugin_key(&e, {key = s.K_ESCAPE})
	testing.expect_value(t, e.current.revision, rev + 3)
	plugin_key(&e, {key = s.K_DELETE})
	plugin_key(&e, {key = s.K_RETURN})
	if !plugin_wait(t, &e) {return}
	testing.expect(t, len(e.current.project.plugin_presets) == 0 && b.bank.count == 0)
	plugin_close(&e)
	e.writes.enabled = false
	for _ in 0 ..< 3 {if !testing.expect(t, commit(&e, "undo", "{}")) {return}}
	if !testing.expect_value(t, len(e.current.project.plugin_presets), 1) {return}
	v = &e.current.project.plugin_presets[0]
	testing.expect(t, v.name == "Keys" && v.track == "" && v.class_id == "org.test.keys")
	if !testing.expect(t, commit(&e, "redo", "{}")) {return}
	v = &e.current.project.plugin_presets[0]
	testing.expect(t, v.name == `Soft "keys" / 藍` && v.track == e.current.project.tracks[0].id)
}
