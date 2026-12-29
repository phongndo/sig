package main

import "../../src/model"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import s "vendor:sdl3"

@(test)
retrospective :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-capture-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	root := fmt.tprintf("%s/Jam.sigproj", dir)
	e := Editor {
		root      = root,
		manifest  = fmt.tprintf("%s/project.json", root),
		device    = true,
		octave    = 4,
		take_size = 1,
	}
	defer close_editor(&e)
	if !testing.expect(t, request(&e, "studio", `{"name":"Jam"}`) && refresh(&e, true)) {return}
	e.grid.row = 6
	key_event(&e, {key = s.K_K})
	testing.expect(t, e.typing)
	for key in ([3]s.Keycode{s.K_Z, s.K_C, s.K_B}) {key_event(&e, {key = key})}
	key_event(&e, {key = s.K_B, repeat = true})
	testing.expect(t, e.take.count == 3 && e.current.revision == 1)
	buf: [512][2]f32
	process(&e.rt, buf[:])
	peak: f32
	for x in buf {peak = max(peak, abs(x.x))}
	testing.expect(t, peak > 0.0001 && !transport_running(&e.rt) && e.rt.frame == 0)
	active := 0
	for &v in e.rt.keys.voices {if v.active {active += 1}}
	testing.expect_value(t, active, 3)
	for _ in 3 ..< 16 {testing.expect(t, play_key(&e.rt.keys, root, "keys", 60) == "")}
	testing.expect(t, play_key(&e.rt.keys, root, "keys", 60) != "")
	for _ in 0 ..< 145 {process(&e.rt, buf[:])}
	for &v in e.rt.keys.voices {testing.expect(t, !sync.atomic_load(&v.active))}
	key_event(&e, {key = s.K_K})
	e.take = {}
	tempo := e.current.project.tempo_milli
	for at in ([4]int{0, model.BAR + 37, model.BAR + STEP, 2 * model.BAR + 19}) {
		remember(&e.take, "keys", 61, at, tempo, true, 0)
	}
	keep_take(&e)
	if !testing.expect(
		t,
		e.current.revision == 2 && e.grid.clip.tick == model.BAR,
		fmt.tprint(e.current.revision, e.grid.clip.tick, string(e.hint[:e.hint_size])),
	) {return}
	notes := e.grid.pattern.notes
	testing.expect(t, len(notes) == 3 && notes[0].tick == 37 && notes[2].tick == model.BAR + 19)
	testing.expect(t, e.current.project.tempo_milli == tempo && e.take.count == 0)
	dispatch(&e, {op = .Undo})
	testing.expect(t, len(e.current.project.tracks) == 4 && e.current.revision == 3)
	dispatch(&e, {op = .Redo})
	select_clip(&e, len(e.current.project.clips) - 1)
	dispatch(&e, {op = .Quantize, delta = 100})
	testing.expect(
		t,
		e.grid.pattern.notes[0].tick == 0 && e.grid.pattern.notes[2].tick == model.BAR + 19,
	)
	c := Canvas {
		w = 1440,
		h = 900,
	}
	press(&c, &e, {op = .NoteLevel, row = 2, delta = 57}, false)
	release(&e)
	testing.expect(
		t,
		e.grid.pattern.notes[2].velocity == 57 && e.grid.pattern.notes[2].tick == model.BAR + 19,
	)
	e.rename = start_rename(e.current.project.tracks[0], 0)
	rename_input(&e.rename, "Échos")
	key_event(&e, {key = s.K_RETURN})
	testing.expect(t, e.current.project.tracks[0].name == "Échos" && e.current.revision == 7)
}

@(test)
take_window :: proc(t: ^testing.T) {
	log: Take
	remember(&log, "a", 72, 0, 120000, false, 500)
	remember(&log, "a", 60, 0, 120000, false, 500_000_500)
	testing.expect(t, log.count == 2 && log.last == model.PPQ)
	for i in 0 ..< 300 {remember(&log, "a", 70, i, 120000, true, 0)}
	testing.expect(t, log.count == 256 && log.notes[log.head].tick == 44)
	remember(&log, "a", 72, 3, 120000, true, 0)
	testing.expect(t, log.count == 1 && log.last == 3)
	_, _, err := take_batch(&log, &model.Project{tempo_milli = 120000}, 1, 2)
	testing.expect(t, err != "")
}

@(test)
take_acknowledgement :: proc(t: ^testing.T) {
	log := new(Take)
	defer free(log)
	// A loop wrap, a stop and a tempo change all start a fresh capture.
	// Same timestamp and note count must never match a stale save.
	remember(log, "s", 60, 240, 120000, true, 1)
	for i in 0 ..< 3 {
		through := log.next_seq
		tempo := 120000 if i < 2 else 100000
		remember_held(log, s.K_X, "s", 62, 0, tempo, i == 0, 1)
		take_saved(log, through)
		testing.expect(t, log.count == 1 && log.notes[0].gated)
		testing.expect(t, release_held_hit(log, s.K_X, 100, tempo, i == 0, 200_000_001))
	}
	// The save can finish after the old prefix fell out of the ring.
	through := log.next_seq
	for i in 0 ..< len(log.notes) + 10 {remember(log, "s", 63, i, 120000, true, 0)}
	take_saved(log, through)
	testing.expect(t, log.count == len(log.notes) && log.notes[log.head].tick == 10)
	through = log.next_seq
	remember_held(log, s.K_Z, "s", 60, 300, 120000, true, 0)
	take_saved(log, through)
	testing.expect(t, log.count == 1 && release_held_hit(log, s.K_Z, 372, 120000, true, 0))
	testing.expect_value(
		t,
		log.notes[(log.head + len(log.notes) - 1) % len(log.notes)].duration,
		72,
	)

	// Stopped notes begin at the first retained note even if they arrived
	// before the previous save completed.
	remember(log, "s", 60, 0, 120000, false, 0)
	through = log.next_seq
	remember(log, "s", 61, 0, 120000, false, 1_000_000_000)
	remember_held(log, s.K_X, "s", 62, 0, 120000, false, 1_500_000_000)
	take_saved(log, through)
	testing.expect(t, log.count == 2 && log.notes[1].tick == 0 && log.last == model.PPQ)
	testing.expect(t, release_held_hit(log, s.K_X, 0, 120000, false, 2_000_000_000))
	testing.expect_value(t, log.notes[2].duration, model.PPQ)
}
