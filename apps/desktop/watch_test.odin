package main

import "../../src/audio"
import "../../src/model"
import ws "../../src/workspace"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:testing"

@(private = "file")
watch_fixture :: proc(dir: string) -> ^Editor {
	e := new(Editor)
	e.root = fmt.aprintf("%s/Ångström live.sigproj", dir)
	e.manifest = fmt.aprintf("%s/project.json", e.root)
	e.owned_root = true
	if os.make_directory(e.root) != nil ||
	   os.write_entire_file(e.manifest, `{}`) !=
		   nil {panic("cannot create temporary watch fixture")}
	info, err := os.lstat(e.manifest, context.allocator)
	assert(err == nil)
	e.modified, e.inode = info.modification_time, info.inode
	p := new(model.Project)
	p.tempo_milli = 120000
	p.samples = make([]model.Sample, 2)
	p.samples[0].id, p.samples[1].id = "kick", "clap"
	p.patterns = make([]model.Pattern, 1)
	p.patterns[0] = {
		id     = "pattern",
		length = 8 * model.BAR,
		notes  = make([]model.Note, 2),
	}
	p.patterns[0].notes[0] = {
		sample   = "kick",
		key      = 60,
		velocity = 127,
	}
	p.patterns[0].notes[1] = {
		sample   = "clap",
		key      = 60,
		velocity = 127,
		tick     = 2 * model.BAR,
	}
	p.tracks = make([]model.Track, 2)
	p.tracks[0].id, p.tracks[1].id = "first", "second"
	p.clips = make([]model.Clip, 2)
	p.clips[0] = {
		id      = "one",
		pattern = "pattern",
		track   = "first",
	}
	p.clips[1] = {
		id      = "two",
		pattern = "pattern",
		track   = "second",
		tick    = 8 * model.BAR,
	}
	e.current = new(Snapshot)
	e.current.project = p
	e.current.plan = new(audio.Plan)
	e.current.plan.length = 32 * RATE
	e.current.plan.frames = 33 * RATE
	use_layout(e, ws.preset(.Studio))
	select_clip(e, 1)
	return e
}

@(test)
watch_roundtrip :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	dir, err := os.mkdir_temp("", "sig watch-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(dir)
	e := watch_fixture(dir)
	e.grid.row, e.grid.column = 1, 13
	e.first_sound, e.first_track = 1, 1
	e.base, e.visible_keys, e.roll.zoom = 32, 18, 2
	e.view, e.space.focus, e.roll.expanded = .Roll, .Roll, true
	set_timeline(e, {47211.123456789, 14918.52181335})
	set_roll_window(e, {2 * model.BAR + 50.751234, 4301.234567})
	section := Section{100, 11000}
	if !testing.expect(t, select_section(e, section.first, section.last)) {return}
	sync.atomic_store(&e.rt.once, true)
	frame := 32 * RATE + 123
	transport_seek(&e.rt, frame)
	testing.expect(t, !watch_save(e, dir, "2"))
	reload := fmt.aprintf("%s/reload", dir)
	if !testing.expect(t, os.write_entire_file(reload, "go") == nil) {return}
	testing.expect(t, !watch_save(e, dir, ""))
	testing.expect(t, !os.exists(fmt.aprintf("%s/view.json", dir)))
	if !testing.expect(t, watch_save(e, dir, "2")) {return}

	next := new(Editor)
	next.current = e.current
	next.root = e.root
	use_layout(next, ws.preset(.Studio))
	select_clip(next, 0)
	if !testing.expect(t, watch_read(next, dir)) {return}
	testing.expect_value(t, next.nav.timeline, e.nav.timeline)
	testing.expect_value(t, next.nav.piano, e.nav.piano)
	testing.expect_value(t, next.grid.clip.id, "two")
	testing.expect_value(t, next.grid.row, 1)
	testing.expect_value(t, next.grid.column, 13)
	testing.expect_value(t, next.grid.page, 2)
	testing.expect(t, next.grid.rows[1][0].top != nil && next.grid.rows[0][0].top == nil)
	testing.expect(t, next.first_sound == 1 && next.first_track == 1)
	testing.expect(t, next.roll.zoom == 2 && next.roll.expanded && next.view == .Roll)
	testing.expect(
		t,
		next.space.focus == .Roll &&
		next.base == 32 &&
		next.visible_keys == 18 &&
		!next.roll.center,
	)
	testing.expect_value(t, selection(&next.rt), section)
	testing.expect(t, sync.atomic_load(&next.rt.once) && !transport_running(&next.rt))
	testing.expect_value(t, display_frame(next), frame)
	e.view, e.space.focus, e.roll.expanded = .Mixer, .Arrangement, false
	sync.atomic_store(&e.rt.once, false)
	transport_seek(&e.rt, 5000)
	testing.expect(t, watch_save(e, dir, "2") && watch_read(next, dir))
	testing.expect(t, !sync.atomic_load(&next.rt.once) && display_frame(next) == 5000)
	testing.expect_value(t, selection(&next.rt), section)
	idx, _, found := ws.find(&next.space.tree, .Mixer)
	testing.expect(
		t,
		found && next.space.tree.nodes[idx].active == .Mixer && next.space.focus == .Arrangement,
	)
	next.root = fmt.aprintf("%s/different.sigproj", dir)
	testing.expect(t, !watch_read(next, dir))
}

@(test)
watch_idle :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	testing.expect(t, watch_can_switch(e, ""))
	e.owned_root = true
	testing.expect(
		t,
		!watch_can_switch(e, "") && !watch_can_switch(e, "1") && watch_can_switch(e, "2"),
	)
	for flag in ([]^bool{&e.typing, &e.rename.active, &e.swap.active, &e.palette.active, &e.plugin.active, &e.settings.active, &e.starter.active, &e.starter.choosing, &e.nav.pinching, &e.browser.searching, &e.space.menu, &e.midi.menu}) {
		flag^ = true
		testing.expect(t, !watch_can_switch(e, "2"))
		flag^ = false
	}
	e.rt.preview_slots[1].borrowed = true
	testing.expect(t, !watch_can_switch(e, "2"))
	e.rt.preview_slots[1].borrowed = false
	e.drag.action.op = .Move
	testing.expect(t, !watch_can_switch(e, "2"))
	e.drag = {}
	e.take.count = 1
	testing.expect(t, !watch_can_switch(e, "2"))
	e.take = {}
	transport_play(&e.rt)
	testing.expect(t, !watch_can_switch(e, "2"))
}

@(test)
watch_validation :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	dir, err := os.mkdir_temp("", "sig watch-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(dir)
	e := watch_fixture(dir)
	for path in ([]string{"", "relative.sigproj", fmt.aprintf("%s/../s.sigproj", dir), fmt.aprintf("%s/bad\x00.sigproj", dir), fmt.aprintf("%s/bad\n.sigproj", dir)}) {
		testing.expect(t, !watch_path(path))
	}
	view := fmt.aprintf("%s/view.json", dir)
	reload := fmt.aprintf("%s/reload", dir)
	testing.expect(t, os.write_entire_file(reload, "go") == nil)
	testing.expect(t, os.make_directory(view) == nil)
	testing.expect(t, !watch_save(e, dir, "2") && os.exists(reload))
	testing.expect(t, os.remove(view) == nil)
	for raw in ([]string{`{`, `{"protocol":3}`, `{"protocol":2,"project":"relative.sigproj"}`, `{"bars":9223372036854775808}`, string(make([]byte, WATCH_LIMIT + 1))}) {
		testing.expect(t, os.write_entire_file(view, raw) == nil)
		testing.expect(t, !watch_read(e, dir))
	}
	legacy := `{"x":0,"y":5,"w":1440,"h":900,"start":10,"bars":4,"first_track":0,"first_sound":0,"base":44,"page":2,"frame":22,"clip":"two","sample":"clap"}`
	testing.expect(t, os.write_entire_file(view, legacy) == nil)
	sync.atomic_store(&e.rt.once, true)
	if !testing.expect(t, watch_read(e, dir)) {return}
	testing.expect(
		t,
		e.start == 10 && e.bars == 4 && e.base == 44 && e.grid.page == 2 && e.grid.row == 1,
	)
	testing.expect(
		t,
		e.grid.rows[1][0].top != nil && display_frame(e) == 22 && sync.atomic_load(&e.rt.once),
	)
	e.inode += 1
	testing.expect(t, !watch_save(e, dir, "2"))
}
