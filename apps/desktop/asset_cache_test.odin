package main

import "../../src/api"
import "../../src/audio"
import "../../src/files"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

// Exercise the actual callback handoff without any devices. An edit and
// an audition share PCM. Replacing the file invalidates the editor's
// envelope and peak pyramid but cannot alter currently playing samples.
@(test)
recording_cache_lifetime :: proc(t: ^testing.T) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	root, err := os.mkdir_temp("", "sig-recording-cache-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	source := fmt.aprintf("%s/test.wav", root)
	wav := audio.fixture()
	if !testing.expect(t, os.write_entire_file(source, wav) == nil) {return}
	e := new(Editor)
	e.root = fmt.aprintf("%s/test.sigproj", root)
	e.manifest = fmt.aprintf("%s/project.json", e.root)
	defer {
		close_editor(e)
		testing.expect(t, e.assets.bytes == 0 && e.assets.head == nil)
	}
	if !testing.expect_value(t, api.reference(source, e.root, 120000), "") {return}
	if !testing.expect(t, refresh(e, true) && e.clip_waves[0] != nil) {return}
	gen := e.waves[0].generation
	peak := e.waves[0].data.peak
	bytes := e.assets.bytes
	testing.expect(t, gen > 0 && bytes > 0 && peak > 0)
	out: [256][2]f32
	process(&e.rt, out[:])
	old := e.rt.active
	if !testing.expect_value(t, audition_sample(&e.rt, e.root, "reference", 60), "") {return}
	testing.expect(t, refresh(e, true) && e.assets.bytes == bytes && e.waves[0].generation == gen)
	dir := files.subdir(e.root, "assets")
	defer files.close(dir)
	for &v in wav[44:] {v = 0}
	if !testing.expect_value(t, files.publish_leaf(dir, "reference.wav", wav, true), "") {return}
	if !testing.expect(t, refresh(e, true) && e.clip_waves[0] != nil) {return}
	testing.expect(t, e.waves[0].generation != gen && e.assets.bytes == 2 * bytes)
	testing.expect(t, e.waves[0].data.peak == 0 && e.clip_waves[0].levels[0][0].high == {})
	previous, ok := audio.plan_sample(old.plan, "reference")
	testing.expect(t, ok && previous.frames[0].x == peak)
	process(&e.rt, out[:])
	testing.expect(t, out[0].x != 0)
	for _ in 0 ..< 10 {process(&e.rt, out[:])}
	testing.expect(t, e.rt.preview_active == nil && e.rt.active == e.current)
	testing.expect(t, refresh(e, true) && e.assets.bytes == bytes)
	files.remove_leaf(dir, "reference.wav")
	testing.expect(t, refresh(e, true) && e.current.plan == nil && e.waves[0] == nil)
	process(&e.rt, out[:])
	testing.expect(t, refresh(e, true) && e.assets.bytes == 0)
}
