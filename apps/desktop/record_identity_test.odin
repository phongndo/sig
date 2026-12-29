package main

import "../../src/files"
import bridge "../../src/monitor"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

// A complete, valid WAV of exactly the same size replaces the take after
// the worker finishes. Neither a new leaf nor an exchanged recordings
// directory may sneak through the snapshot guard on an unchanged project.
@(test)
record_replaced_source :: proc(t: ^testing.T) {
	for instrument in ([2]bool{false, true}) {
		a: vm.Arena
		defer vm.arena_destroy(&a)
		context.allocator = vm.arena_allocator(&a)
		dir, err := os.mkdir_temp("", "sig-recorded-*", context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer os.remove_all(dir)
		e := new(Editor)
		e.root = fmt.aprintf("%s/Takes.sigproj", dir)
		e.manifest = fmt.aprintf("%s/project.json", e.root)
		e.device = true
		defer close_editor(e)
		if !testing.expect(t, request(e, "new", `{"name":"Session"}`) && refresh(e, true)) {return}
		original := strings.clone(string(e.current.validated.manifest))
		r := &e.recorder
		if instrument {
			slot := prime_fixture(t, &a, count = 1, live = true)
			if slot == nil {return}
			p := new(bridge.Page)
			keys: bridge.Played_Keys
			bridge.publish_played(p, &keys, 0, []bridge.Note{{0, 60, 90, 12, 3}})
			p.write = bridge.BLOCK
			bridge.connect(&slot.input, p)
			bridge.connect(&e.rt.monitor, p)
			publish(&e.rt, slot)
			if !testing.expect_value(
				t,
				instrument_capture_begin(&r.input, e.root, &e.rt, slot),
				"",
			) {return}
			record_retain(e)
			r.instrument = true
			if !instrument_wait(t, &r.input) {return}
			out: [bridge.BLOCK][2]f32
			process(&e.rt, out[:])
		} else if !testing.expect(t, record_synthetic(e, 0)) {return}
		record_stop(e)
		if !instrument_wait(t, &r.input, true) {return}
		v := capture_poll(&r.input)
		if !testing.expect(t, v.problem == "" && v.path != "", v.problem) {return}
		wav, why := files.read(v.path, 1 << 16)
		if !testing.expect_value(t, why, "") {return}
		wav[len(wav) - 1] ~= 0x40
		if instrument {
			d := fmt.aprintf("%s/recordings", e.root)
			moved := fmt.aprintf("%s/original", dir)
			if !testing.expect(t, os.rename(d, moved) == nil && os.mkdir(d) == nil) {return}
			testing.expect(t, os.exists(fmt.aprintf("%s/%s", moved, score_leaf(r.input.job.leaf))))
		}
		if !testing.expect_value(t, files.publish(v.path, wav, !instrument), "") {return}
		if !testing.expect(t, wait_placement(e)) {return}
		testing.expect(t, e.error && strings.contains(string(e.hint[:e.hint_size]), "WAV changed"))
		manifest, problem := files.read(e.manifest, 1 << 20)
		testing.expect(t, problem == "" && string(manifest) == original)
		testing.expect(t, len(e.current.project.audio_clips) == 0)
		assets, read_err := os.read_directory_by_path(
			fmt.aprintf("%s/assets", e.root),
			2,
			context.allocator,
		)
		testing.expect(t, read_err == nil && len(assets) == 0)
	}
}
