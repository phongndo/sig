package main

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import s "vendor:sdl3"

@(test)
compare_sound_non_destructive :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-compare-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := Editor {
		root       = fmt.aprintf("%s/Studio.sigproj", dir),
		manifest   = fmt.aprintf("%s/Studio.sigproj/project.json", dir),
		device     = true,
		owned_root = true,
		bars       = 8,
	}
	defer close_editor(&e)
	if !testing.expect(t, request(&e, "studio", `{"name":"Test"}`) && refresh(&e, true)) {return}
	select_clip(&e, 0)
	testing.expect_value(t, e.grid.pattern.id, "main")
	e.grid.row = model.index(e.current.project.samples, "kick")
	old := e.current
	home := 1167
	transport_seek(&e.rt, home)
	sync.atomic_store(&e.rt.once, true)
	key_event(&e, {key = s.K_S})
	testing.expect(t, e.swap.active && e.swap.count > 0 && e.swap.uses > 1)
	testing.expect(t, selection(&e.rt) == Section{0, e.grid.pattern.length})
	key_event(&e, {key = s.K_DOWN})
	testing.expect(t, e.swap.selected_b && e.current == old)
	testing.expect(t, e.rt.preview_pending == nil)
	buf: [257][2]f32
	process(&e.rt, buf[:])
	testing.expect(t, e.rt.active == e.swap.variant && old.borrows == 0)
	// Toggle faster than a processing block, republishing an active slot.
	for _ in 0 ..< 32 {
		key_event(&e, {key = s.K_A})
		key_event(&e, {key = s.K_B})
		testing.expect(t, e.swap.variant.borrows == 2 && old.borrows == 0)
		process(&e.rt, buf[:])
		testing.expect(t, e.swap.variant.borrows == 1 && e.rt.cursor.frame > 0)
	}
	// Repeated B replacements must never recycle the source or interrupt A.
	for _ in 0 ..< 3 {
		for i in 0 ..< len(old.project.samples) {
			compare_sound(&e, i)
			process(&e.rt, buf[:])
			testing.expect(t, e.current == old && e.current.revision == 1)
			testing.expect_value(t, e.grid.pattern.id, "main")
		}
	}
	key_event(&e, {key = s.K_ESCAPE})
	process(&e.rt, buf[:])
	testing.expect(
		t,
		e.rt.active == old && old.borrows == 1 && !e.swap.active && !transport_running(&e.rt),
	)
	testing.expect(t, sync.atomic_load(&e.rt.once) && selection(&e.rt) == Section{})
	testing.expect_value(t, e.rt.cursor.frame, home)

	key_event(&e, {key = s.K_S})
	compare_sound(&e, model.index(e.current.project.samples, "clap"))
	process(&e.rt, buf[:])
	heard := e.swap.variant.plan
	key_event(&e, {key = s.K_RETURN})
	testing.expect(t, !e.swap.active && e.current.revision == 2)
	testing.expect_value(t, e.current.project.samples[e.grid.row].id, "clap")
	for n in e.grid.pattern.notes {testing.expect(t, n.sample != "kick")}
	// The audition is held by the callback until its next process call.
	ca, cb: audio.Cursor
	reference: [257][2]f32
	for _ in 0 ..< 43 {
		audio.process(heard, &ca, buf[:], false)
		audio.process(e.current.plan, &cb, reference[:], false)
		testing.expect(t, buf == reference)
	}
	process(&e.rt, buf[:])
	dispatch(&e, {op = .Undo})
	has_kick := false
	for n in e.grid.pattern.notes {has_kick = has_kick || n.sample == "kick"}
	testing.expect(t, has_kick && e.current.revision == 3)

	// A simultaneous remote write must supersede an armed B.
	e.grid.row = model.index(e.current.project.samples, "kick")
	begin_swap(&e)
	compare_sound(&e, model.index(e.current.project.samples, "hat"))
	testing.expect(
		t,
		request(
			&e,
			"apply",
			`{"version":1,"commands":[{"op":"project.tempo","tempo_milli":111000}]}`,
		),
	)
	keep_swap(&e)
	testing.expect(t, e.error && e.current.revision == 3 && !e.swap.active)
	testing.expect(t, refresh(&e, false) && e.current.revision == 4)
	testing.expect_value(t, e.current.project.tempo_milli, 111000)
}
