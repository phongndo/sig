package main

import "../../src/model"
import "core:fmt"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

@(test)
listen_stable_lanes_swap_and_reset :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-listen-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	e^ = {
		root       = fmt.aprintf("%s/Studio.sigproj", dir),
		manifest   = fmt.aprintf("%s/Studio.sigproj/project.json", dir),
		device     = true,
		owned_root = true,
		bars       = 8,
	}
	defer close_editor(e)
	if !testing.expect(t, request(e, "studio", `{"name":"Test"}`) && refresh(e, true)) {return}
	select_clip(e, 0)
	e.space.focus = .Sequencer
	p := e.current.project
	kick, snare := model.index(p.samples, "kick"), model.index(p.samples, "snare")
	e.grid.row = kick
	e.roll.focused = true
	rev, undo := e.current.revision, e.current.undo_depth
	original, read_err := os.read_entire_file(e.manifest, context.allocator)
	if !testing.expect(t, read_err == nil) {return}
	defer delete(original)
	key_event(e, {key = s.K_S, mod = s.KMOD_ALT})
	if !testing.expect(t, len(e.listen.lanes) == 1 && !e.error && e.roll.focused) {return}
	testing.expect(t, listen_audible(e, "kit", "kick") && !listen_audible(e, "kit", "snare"))
	for lane in e.current.plan.lanes[:e.current.plan.voices] {
		for note in lane {testing.expect_value(t, note.track, model.index(e.current.project.tracks, "kit"))}
	}
	// A comparison follows the proposed sample lane, then restores A.
	begin_swap(e)
	compare_sound(e, snare)
	if !testing.expect(t, e.swap.selected_b && e.swap.variant.plan.voices > 0) {return}
	end_swap(e, true)
	testing.expect(t, listen_audible(e, "kit", "kick") && !listen_audible(e, "kit", "snare"))
	dispatch(e, listen_button(.Mute, kick))
	testing.expect(t, e.current.plan.voices == 0)
	dispatch(e, listen_button(.Solo, snare))
	testing.expect(t, e.current.plan.voices > 0 && !listen_audible(e, "kit", "kick"))
	dispatch(e, listen_button(.Bus, model.index(e.current.project.tracks, "bass")))
	testing.expect(t, e.current.plan.voices == 0 && e.listen.bus.n > 0)
	key_event(e, {key = s.K_0, mod = s.KMOD_ALT})
	testing.expect(t, len(e.listen.lanes) == 0 && e.listen.bus.n == 0 && e.current.plan.voices > 0)
	testing.expect(t, e.current.revision == rev && e.current.undo_depth == undo)
	after, after_err := os.read_entire_file(e.manifest, context.allocator)
	defer delete(after)
	testing.expect(t, after_err == nil && string(after) == string(original))
	// Monitor survives edits and undo. A new project starts unfiltered.
	dispatch(e, listen_button(.Mute, kick))
	dispatch(e, {op = .Mute, row = 1})
	testing.expect(t, !listen_audible(e, "kit", "kick") && e.current.revision == rev + 1)
	dispatch(e, {op = .Undo})
	testing.expect(t, !listen_audible(e, "kit", "kick") && len(e.listen.lanes) == 1)
	switch_project(e, fmt.tprintf("%s/Second", dir), true)
	testing.expect(t, len(e.listen.lanes) == 0 && e.listen.bus.n == 0)
}
