package main

import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"

// Run the same edit gestures as the desktop through the persistent session.
// Keep project switching in this test so stale slot pointers are exercised.
@(test)
workstation :: proc(t: ^testing.T) {
	folder, err := os.mkdir_temp("", "sig studio test-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(folder)
	defer os.remove_all(folder)
	root := fmt.tprintf("%s/Test.sigproj", folder)
	e := Editor {
		bars     = 8,
		base     = 54,
		device   = true,
		root     = root,
		manifest = fmt.tprintf("%s/project.json", root),
	}
	defer close_editor(&e)
	if !testing.expect(t, request(&e, "studio", `{"name":"Test"}`) && refresh(&e, true)) {return}
	c := Canvas {
		w = 1440,
		h = 900,
	}
	l := layout(&c, &e)
	testing.expect(
		t,
		e.current.revision == 1 && e.current.plan != nil && e.current.plan.voices > 1,
	)
	testing.expect(t, envelope(&e, 0).frames > 0)
	c.mx, c.my = cell(c.w, 1, 0, 0).x + 5, l.pad_top + 10
	press(&c, &e, {op = .Toggle, row = 0, col = 1}, false)
	c.mx = cell(c.w, 6, 0, 0).x + 5
	motion(&c, &e)
	testing.expect(t, e.current.revision == 1 && current_velocity(&e, 0, 2) == 108)
	release(&e)
	testing.expect(
		t,
		e.current.revision == 2 && e.grid.rows[0][1].top != nil && e.grid.rows[0][2].top != nil,
	)
	dispatch(&e, {op = .Undo})
	testing.expect(
		t,
		e.current.revision == 3 && e.grid.rows[0][1].top == nil && e.grid.rows[0][2].top == nil,
	)
	dispatch(&e, {op = .Redo})
	testing.expect(t, e.grid.rows[0][2].top != nil)
	dispatch(&e, {op = .View, delta = 1})
	select_clip(&e, 8)
	testing.expect(t, e.grid.pattern.id == "air" && e.grid.row == 6)
	n := len(e.grid.pattern.notes)
	l = layout(&c, &e)
	e.visible_keys = l.keys
	c.mx = cell(c.w, 4, 0, 0).x + 5
	c.my = l.pad_top + (e.base + l.keys - 1 - 67) * l.height + 3
	press(&c, &e, {op = .Pitch, row = 67, col = 4, delta = -1}, false)
	release(&e)
	if !testing.expect(t, len(e.grid.pattern.notes) == n + 1) {return}
	note := e.grid.pattern.notes[n]
	testing.expect(t, note.key == 67 && note.tick == STEP * 4)
	press(&c, &e, {op = .Pitch, row = 67, col = 4, delta = n}, false)
	c.mx = cell(c.w, 9, 0, 0).x + 5
	c.my = l.pad_top + (e.base + l.keys - 1 - 65) * l.height + 3
	motion(&c, &e)
	release(&e)
	testing.expect(
		t,
		e.grid.pattern.notes[n].key == 65 && e.grid.pattern.notes[n].tick == STEP * 9,
	)
	press(&c, &e, {op = .Pitch, row = 65, col = 9, delta = n}, true)
	testing.expect(t, len(e.grid.pattern.notes) == n)
	dispatch(&e, {op = .Mute, row = 2})
	testing.expect(t, e.current.project.tracks[2].muted)
	dispatch(&e, {op = .Solo, row = 2})
	testing.expect(t, e.current.plan.voices == 0)
	dispatch(&e, {op = .Fader, row = 2, delta = -43})
	dispatch(&e, {op = .Pan, row = 2, delta = -51})
	testing.expect(t, e.grid.track.gain_db == -4.3 && e.grid.track.pan == -0.51)
	dispatch(&e, {op = .Variation, delta = int(Variation.Unique)})
	if !testing.expect(t, e.grid.pattern.id != "air") {return}
	c.mx, c.my = LEFT + 5, LANES + 2 * l.lane + 5
	press(&c, &e, {op = .Move, row = 2, col = e.grid.clip_index, delta = e.grid.clip.tick}, false)
	c.mx += (c.w - LEFT - PAD) / 8
	c.my += l.lane
	motion(&c, &e)
	release(&e)
	testing.expect(t, e.grid.clip.tick == model.BAR && e.grid.track.id == "motif")
	switch_project(&e, fmt.tprintf("%s/Another", folder), true)
	testing.expect(t, e.current.project.name == "Another" && len(e.current.project.tracks) == 0)
	switch_project(&e, "/missing/sig/never", false)
	testing.expect(t, e.error && e.current.project.name == "Another")
	switch_project(&e, root, false)
	testing.expect(t, e.current.project.name == "Test" && e.current.project.tracks[2].muted)
	if #config(SIG_FRAME_BENCH, false) {
		dispatch(&e, {op = .Mute, row = 2})
		dispatch(&e, {op = .Solo, row = 2})
		scratch: vm.Arena
		defer vm.arena_destroy(&scratch)
		context.temp_allocator = vm.arena_allocator(&scratch)
		samples: [50]i64
		for i in -10 ..< len(samples) {
			vm.arena_free_all(&scratch)
			start := time.tick_now()
			dispatch(&e, {op = .Toggle, row = 0, col = 2})
			if i >= 0 {samples[i] = time.duration_nanoseconds(time.tick_since(start))}
			testing.expect(t, !e.error)
		}
		slice.sort(samples[:])
		fmt.printfln(
			"Desktop edit + save + compile + publish (ns) p50 %d p95 %d max %d",
			samples[24],
			samples[47],
			samples[49],
		)
	}
}

@(test)
relaunch :: proc(t: ^testing.T) {
	home, err := os.mkdir_temp("", "sig-home-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(home)
	defer os.remove_all(home)
	first := default_project(home, true)
	defer delete(first)
	if !testing.expect(t, first != "") {return}
	second := default_project(home, true)
	defer delete(second)
	testing.expect(t, first == second)
	e: Editor
	defer close_editor(&e)
	switch_project(&e, second, false)
	if !testing.expect(t, e.current != nil) {return}
	e.sketch = true
	switch_project(&e, fmt.tprintf("%s/Idea", home), true)
	if !testing.expect(t, e.current.project.name == "Idea" && e.grid.pattern != nil) {return}
	testing.expect(
		t,
		len(e.grid.pattern.notes) == 0 && len(e.grid.rows) == 8 && e.current.undo_depth == 0,
	)
	dispatch(&e, {op = .Toggle, row = 3, col = 0})
	testing.expect(t, e.current.plan != nil && e.current.plan.voices == 1)
	for h in ([5]int{0, 680, 900, 2160, 4096}) {
		c := Canvas {
			w = 1060,
			h = h,
		}
		l := layout(&c, &e)
		testing.expect(t, l.keys >= 1 && l.keys <= 128)
	}
}
