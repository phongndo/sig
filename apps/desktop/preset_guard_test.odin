package main

import "../../src/plugins"
import "../../src/pluginstate"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"

@(test)
preset_manifest_guard :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-recall-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	id :: "org.test.keys"
	data := pluginstate.encode("clap", {id = id, controls = []pluginstate.Setting{{1, 0.25}}})
	defer delete(data)
	if !testing.expect(t, commit(e, "preset_import", `{"id":"p"}`, {preset_state = data})) {return}
	preset := &e.current.project.plugin_presets[0]
	base := e.current
	borrows := sync.atomic_load(&base.borrows)

	// A valid result belongs to the exact snapshot used for recall.
	// Replacing the file with an identical copy changes its identity.
	response := Plugin_Job {
		task = .Inspect,
		root = e.root,
		base = base,
		inode = e.inode,
		modified = e.modified,
		id = id,
		format = "clap",
		preset = preset^,
		state = data,
		reply = {
			ok = true,
			format = "clap",
			name = "Keys",
			id = id,
			state_kind = "parameters",
			classes = {{id, "Keys"}},
		},
	}
	{
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		if !testing.expect_value(t, plugin_validate(&response), "") {return}
		moved := fmt.aprintf("%s/old.json", dir)
		if !testing.expect(
			t,
			os.rename(e.manifest, moved) == nil &&
			os.write_entire_file(e.manifest, base.validated.manifest) == nil,
		) {return}
		testing.expect_value(t, plugin_validate(&response), PRESET_CHANGED)
		// Same size and revision. Supply matching file stamps so only
		// checking the original bytes will catch the change.
		raw, changed := strings.replace(string(base.validated.manifest), "Held", "Bold", 1)
		if !testing.expect(t, changed && os.write_entire_file(e.manifest, raw) == nil) {return}
		info, why := os.lstat(e.manifest, context.allocator)
		if !testing.expect(t, why == nil) {return}
		e.inode, e.modified = info.inode, info.modification_time
		response.inode, response.modified = e.inode, e.modified
		testing.expect_value(t, plugin_validate(&response), PRESET_CHANGED)
	}

	// Reject the same stale request before starting a child. The manifest
	// stands in for the executable, so a launch attempt would fail differently.
	b := &e.plugin
	b.active, b.inode, b.modified, b.revision = true, e.inode, e.modified, base.revision
	b.catalog, b.page = new(Plugin_Job), new(Plugin_Job)
	b.catalog.catalog.items = []plugins.Descriptor{{path = e.manifest, format = .CLAP}}
	b.files = {
		count   = 1,
		matches = []int{0},
	}
	b.page.path = e.manifest
	b.values = []f64{0.75}
	page := b.page
	old := preset^
	old.sha256 = strings.repeat("c", 64)
	defer delete(old.sha256)
	plugin_inspect(e, id, "", &old)
	testing.expect(t, b.job == nil && b.status.error && b.page == page)
	job := new(Plugin_Job)
	job^ = {
		task     = .Inspect,
		root     = e.root,
		inode    = e.inode,
		modified = e.modified,
		id       = id,
		format   = "clap",
		preset   = preset^,
		path     = e.manifest,
		cli      = e.manifest,
	}
	plugin_launch(e, job)
	if !testing.expect_value(t, sync.atomic_load(&base.borrows), borrows + 1) ||
	   !plugin_wait(t, e, true) {return}
	testing.expect_value(t, string(b.status.hint[:b.status.hint_size]), PRESET_CHANGED)
	testing.expect(t, b.page == page && plugin_ready(b) && b.values[0] == 0.75)
	testing.expect_value(t, sync.atomic_load(&base.borrows), borrows)
	// A valid worker reply can be queued while a different document
	// snapshot with matching stamps and revision becomes current.
	finished := new(Plugin_Job)
	finished^ = response
	b.worker = thread.create_and_start_with_poly_data(finished, proc(_: ^Plugin_Job) {})
	if !testing.expect(t, b.worker != nil) {free(finished); return}
	b.job = finished
	sync.atomic_add(&base.borrows, 1)
	b.status = {}
	{
		replacement := Snapshot {
			revision = base.revision,
			project  = base.project,
		}
		e.current = &replacement
		defer {e.current = base}
		if !plugin_wait(t, e, true) {return}
	}
	testing.expect(t, b.page == page && plugin_ready(b))
	testing.expect_value(t, sync.atomic_load(&base.borrows), borrows)
	// Closing the panel drains the pending worker without adopting a page.
	plugin_inspect(e, id, "", preset)
	testing.expect_value(t, sync.atomic_load(&base.borrows), borrows + 1)
	plugin_close(e)
	testing.expect_value(t, sync.atomic_load(&base.borrows), borrows)
}
