package core_tests

import "../../src/model"
import "../../src/session"
import "core:fmt"
import vm "core:mem/virtual"
import "core:slice"
import "core:testing"
import "core:time"

@(private = "file")
phrase_state :: proc(notes: []model.Note) -> session.State {
	s := session.create("Phrase")
	s.project.patterns = slice.clone([]model.Pattern{{"p", "Roll", 16 * model.BAR, notes, nil}})
	s.project.samples = slice.clone(
		[]model.Sample {
			{id = "a", name = "A", kind = model.SOUND_KEYS},
			{id = "b", name = "B", kind = model.SOUND_MIDI},
		},
	)
	return s
}

@(private = "file")
phrase_apply :: proc(s: ^session.State, commands: ..session.Command) -> string {
	return session.apply(s, {origin = "phrase", commands = commands})
}

@(test)
phrase_matches_explicit_targets_in_every_mode :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// Only low, high, last match. The earlier gate overlaps the range.
	s := phrase_state(
		[]model.Note {
			{"early", "a", 98, 64, 90, 800, ""},
			{"low", "a", 100, 60, 80, 90, ""},
			{"other", "b", 100, 65, 90, 90, ""},
			{"quiet", "a", 100, 64, 79, 90, ""},
			{"high", "a", 100, 70, 100, 90, ""},
			{"outside", "a", 200, 71, 90, 40, ""},
			{"last", "a", 300, 62, 95, 800, ""},
			{"after", "a", 400, 62, 95, 0, ""},
		},
	)
	for mode in session.transform_modes() {
		amount := 5 if mode.nonzero else 0
		by_id, by_range := s, s
		id := session.Note_Transform {
			pattern = "p",
			mode    = mode.name,
			amount  = amount,
			ids     = []string{"last", "high", "low"},
		}
		if mode.name == "legato" {id.end_tick = 400}
		r := session.Note_Phrase {
			pattern      = "p",
			mode         = mode.name,
			amount       = amount,
			start_tick   = 100,
			end_tick     = 400,
			sample       = "a",
			min_key      = 60,
			max_key      = 70,
			min_velocity = 80,
			max_velocity = 100,
		}
		testing.expect_value(t, phrase_apply(&by_id, id), "")
		testing.expect_value(t, phrase_apply(&by_range, r), "")
		notes := by_range.project.patterns[0].notes
		for n, i in notes {
			testing.expect_value(t, n, by_id.project.patterns[0].notes[i])
			if n.id != "low" && n.id != "high" && n.id != "last" {
				testing.expect_value(t, n, s.project.patterns[0].notes[i])
			}
		}
		switch mode.name {
		case "legato":
			testing.expect_value(t, notes[1].duration, 200)
			testing.expect_value(t, notes[4].duration, 200)
			testing.expect_value(t, notes[6].duration, 100)
		case "strum":
			testing.expect_value(t, notes[4].tick, 105)
		}
	}
}

@(test)
phrase_uses_current_draft_and_patch_is_partial :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	first := model.Note{"x", "a", 50, 67, 88, 100, ""}
	s := phrase_state([]model.Note{first, {"y", "b", 4, 65, 77, 80, ""}})
	op := session.Note_Phrase {
		pattern  = "p",
		mode     = "transpose",
		amount   = 3,
		sample   = "b",
		end_tick = 10,
	}
	testing.expect_value(
		t,
		phrase_apply(
			&s,
			session.Note_Remove{"p", "y"},
			session.Note_Patch{pattern = "p", id = "x", sample = "b", tick = 0, duration = 0},
			session.Note_Insert{"p", "y", "b", 5, 0, 100, 20},
			op,
		),
		"",
	)
	after := []model.Note{{"x", "b", 0, 70, 88, 0, ""}, {"y", "b", 5, 3, 100, 20, ""}}
	for n, i in after {testing.expect_value(t, s.project.patterns[0].notes[i], n)}
	testing.expect_value(t, session.travel(&s, false, s.revision, "undo"), "")
	testing.expect_value(t, s.project.patterns[0].notes[0], first)
	testing.expect_value(t, session.travel(&s, true, s.revision, "redo"), "")
	for n, i in after {testing.expect_value(t, s.project.patterns[0].notes[i], n)}

	rev := s.revision
	invalid := []session.Command {
		session.Note_Patch{pattern = "p", id = "x"},
		session.Note_Patch{pattern = "p", id = "z", key = 3},
		session.Note_Patch{pattern = "p", id = "x", velocity = 0},
		session.Note_Patch{pattern = "p", id = "x", sample = "missing"},
		session.Note_Phrase{pattern = "p", mode = "reverse", start_tick = 10, end_tick = 20},
		session.Note_Phrase{pattern = "p", mode = "reverse", start_tick = 5, end_tick = 5},
		session.Note_Phrase{pattern = "p", mode = "reverse", end_tick = 16 * model.BAR + 1},
		session.Note_Phrase{pattern = "p", mode = "reverse", end_tick = 10, sample = ""},
		session.Note_Phrase {
			pattern = "p",
			mode = "reverse",
			end_tick = 10,
			min_key = 61,
			max_key = 60,
		},
		session.Note_Phrase{pattern = "p", mode = "reverse", end_tick = 10, min_velocity = 0},
		session.Note_Transform {
			pattern = "p",
			mode = "legato",
			ids = []string{"x", "y"},
			end_tick = 5,
		},
		session.Note_Transform {
			pattern = "p",
			mode = "reverse",
			ids = []string{"x"},
			end_tick = 10,
		},
	}
	for bad in invalid {
		testing.expect(
			t,
			phrase_apply(&s, session.Note_Patch{pattern = "p", id = "x", key = 12}, bad) != "",
		)
		testing.expect_value(t, s.revision, rev)
		for n, i in after {testing.expect_value(t, s.project.patterns[0].notes[i], n)}
	}
}

@(private = "file")
dense_phrase :: proc() -> session.State {
	notes := make([]model.Note, model.MAX_NOTES)
	for &n, i in notes {n = {fmt.aprintf("n%d", i), "a", i, 60, 80, 60, ""}}
	s := phrase_state(notes)
	s.project.patterns[0].length = model.MAX_NOTES + 128
	return s
}

@(test)
phrase_work_bounds :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	s := dense_phrase()
	p := session.Note_Phrase {
		pattern  = "p",
		mode     = "legato",
		end_tick = session.MAX_TRANSFORM_IDS + 1,
	}
	testing.expect(t, phrase_apply(&s, p) != "")
	p.end_tick -= 1
	testing.expect_value(t, phrase_apply(&s, p), "")
	p.end_tick = 1
	commands := make([]session.Command, session.MAX_NOTE_SCANS / model.MAX_NOTES + 1)
	for &cmd in commands {cmd = p}
	testing.expect(t, phrase_apply(&s, ..commands) != "")
	testing.expect_value(t, phrase_apply(&s, ..commands[:len(commands) - 1]), "")
}

@(test)
phrase_benchmark :: proc(t: ^testing.T) {
	if !#config(SIG_PHRASE_BENCH, false) {return}
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	s := dense_phrase()
	ids := make([]string, session.MAX_TRANSFORM_IDS)
	for &id, i in ids {id = s.project.patterns[0].notes[i].id}
	cases := []session.Command {
		session.Note_Transform{pattern = "p", mode = "legato", ids = ids, end_tick = len(ids)},
		session.Note_Phrase{pattern = "p", mode = "legato", end_tick = len(ids)},
	}
	for cmd, index in cases {
		batch := session.Batch {
			origin   = "benchmark",
			commands = []session.Command{cmd},
			dry_run  = true,
		}
		times: [31]i64
		for i in -3 ..< len(times) {
			mark := vm.arena_temp_begin(&a)
			begin := time.tick_now()
			why := session.apply(&s, batch)
			if i >= 0 {times[i] = i64(time.tick_since(begin))}
			testing.expect_value(t, why, "")
			vm.arena_temp_end(mark)
		}
		slice.sort(times[:])
		label := "note.transform" if index == 0 else "note.phrase"
		fmt.printf(
			"%s %d of %d notes, median %d us, p95 %d us\n",
			label,
			len(ids),
			model.MAX_NOTES,
			times[15] / 1000,
			times[29] / 1000,
		)
	}
}
