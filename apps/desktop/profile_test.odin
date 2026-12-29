package main

import "../../src/config"
import pref "../../src/preferences"
import ws "../../src/workspace"
import "core:os"
import "core:testing"

@(private = "file")
write_profile :: proc(t: ^testing.T, e: ^Editor, source: string, expected: string) -> string {
	context.allocator = context.temp_allocator
	id, why := pref.publish_source(
		e.space.loader.home,
		transmute([]byte)source,
		expected,
		config.MAX_BYTES,
	)
	testing.expectf(t, why == "", "%s", why)
	return id
}

@(test)
reload_native_profile :: proc(t: ^testing.T) {
	root, err := os.mkdir_temp("", "sig-reload-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(root); delete(root)}
	e: Editor
	defer close_editor(&e)
	c := Canvas {
		w = 1216,
		h = 820,
	}
	if !testing.expect(t, open_profile(&c, &e, false, "", root)) {return}
	testing.expect(t, e.space.profile.revision == "none" && e.space.panels[0] == nil)
	rev := write_profile(t, &e, #load("../../examples/config.lua", string), "none")
	l := &e.space.loader
	e.drag.action.op = .Ruler
	testing.expect(t, !sync_settings(&c, &e) && l.worker == nil)
	e.drag = {}
	testing.expect(t, !sync_settings(&c, &e) && l.worker != nil)
	join_profile(l)
	testing.expect(t, sync_settings(&c, &e))
	if !testing.expect(t, e.space.profile.revision == rev && e.space.panels[0] != nil) {return}
	testing.expect(t, c.theme.accent == 0x78cff8 && default_velocity(&e) == 103)
	testing.expect(t, layout_title(&e.space) == "produce" && e.view == .Roll)
	testing.expect(t, e.space.panels[0].id == "deck" && e.settings.dir != root)
	keys := e.shortcuts.keys
	layout := e.space.tree
	bad := write_profile(t, &e, "return sig.config{workspace='missing'}", rev)
	_ = sync_settings(&c, &e)
	join_profile(l)
	testing.expect(t, sync_settings(&c, &e) && e.error)
	testing.expect(
		t,
		e.space.profile.revision == rev && c.theme.accent == 0x78cff8 && e.space.tree == layout,
	)
	testing.expect(t, e.space.panels[0].title == "Channel" && e.shortcuts.keys == keys)
	_ = write_profile(t, &e, "return sig.config{settings={new_velocity=57}}", bad)
	_ = sync_settings(&c, &e)
	join_profile(l)
	testing.expect(t, sync_settings(&c, &e) && !e.error)
	testing.expect(t, e.space.panels[0] == nil && default_velocity(&e) == 57 && e.view == .Steps)
	testing.expect(t, e.shortcuts.keys == pref.key_defaults())
	testing.expect(t, os.remove(l.path) == nil)
	_ = sync_settings(&c, &e)
	join_profile(l)
	testing.expect(t, sync_settings(&c, &e) && e.space.profile.revision == "none")
	testing.expect(t, e.settings.dir == root && e.space.tree == ws.preset(.Studio))
	testing.expect_value(t, default_velocity(&e), 108)
}

@(test)
isolated_config_preview :: proc(t: ^testing.T) {
	root, err := os.mkdir_temp("", "sig-dock-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(root); delete(root)}
	path := pref.source_path(root)
	defer delete(path)
	data := #load("../../examples/config.lua")
	if !testing.expect(t, os.write_entire_file(path, data) == nil) {return}
	c: Canvas
	e: Editor
	defer close_editor(&e)
	if !testing.expect(t, open_profile(&c, &e, false, path, root)) {return}
	testing.expect(t, e.settings.dir == "" && e.space.dir == "" && e.shortcuts.dir == "")
	list_layouts(&e)
	testing.expect(t, len(e.space.names) == 2 && e.space.panels[0] != nil)
	workspace_action(&e, {op = .WorkspaceAction, row = int(Workspace_Cmd.Restore), delta = 0})
	testing.expect(t, e.view == .Mixer && layout_title(&e.space) == "balance")
	testing.expect(
		t,
		os.write_entire_file(path, transmute([]byte)string("while true do end")) == nil,
	)
	e.space.loader.source_stamp = {}
	_ = sync_settings(&c, &e)
	// Teardown must join even an interrupted load without freeing its path.
}
