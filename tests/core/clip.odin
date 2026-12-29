package core_tests

import "../../src/model"
import "../../src/session"
import vm "core:mem/virtual"
import "core:testing"

@(test)
linear_clips :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	s := session.create("Take")
	seed := []session.Command {
		session.Track_Create{"a", "A"},
		session.Track_Create{"b", "B"},
		session.Import{"vox", "Vox"},
		session.Clip_Create{id = "line", track = "a", tick = 480, length = 1234, name = "Voice"},
		session.Note_Insert{"line", "x", "vox", 90, 64, 92, 100},
		session.Note_Insert{"line", "y", "vox", 250, 60, 120, nil},
		session.Clip_Mute{"line", true},
		session.Clip_Duplicate{id = "answer", source = "line", linked = true},
		session.Note_Remove{"line", "y"},
		session.Clip_Duplicate{id = "layer", source = "answer", track = "b", offset = -1234},
		session.Note_Duration{"layer", "x", 50},
		session.Clip_Duplicate{id = "double", source = "layer", tick = 480, pattern = "third"},
	}
	if !testing.expect_value(t, session.apply(&s, {commands = seed}), "") {return}
	p := s.project
	testing.expect_value(t, len(p.patterns), 3)
	testing.expect_value(t, p.patterns[0].name, "Voice")
	testing.expect_value(t, p.clips[1], model.Clip{"answer", "a", "line", 1714, true})
	testing.expect_value(t, p.clips[2], model.Clip{"layer", "b", "layer", 480, true})
	testing.expect_value(t, p.clips[3], model.Clip{"double", "b", "third", 480, true})
	testing.expect_value(t, len(p.patterns[1].notes), 1)
	testing.expect_value(t, p.patterns[0].notes[0].duration, 100)
	testing.expect_value(t, p.patterns[2].notes[0].duration, 50)

	bad := []session.Command {
		session.Clip_Create{id = "new", track = "x", length = 1},
		session.Clip_Create{id = "bad", track = "a", length = 0},
		session.Clip_Create{id = "new", track = "a", length = 1, pattern = "line"},
		session.Clip_Create{id = "new", track = "a", length = 1, tick = model.MAX_TICK},
		session.Clip_Duplicate{id = "new", source = "line", offset = max(int)},
		session.Clip_Duplicate{id = "new", source = "line", offset = -481},
		session.Clip_Duplicate{id = "new", source = "line", offset = 0, tick = 480},
		session.Clip_Duplicate{id = "new", source = "line", linked = true, pattern = "fresh"},
		session.Clip_Duplicate{id = "layer", source = "line"},
		session.Clip_Duplicate{id = "new", source = "unknown"},
		session.Clip_Resize{id = "line", length = 189},
		session.Clip_Resize{id = "line", length = model.MAX_TICK},
		session.Clip_Resize{id = "line", length = 1500, pattern = "third"},
		session.Clip_Resize{id = "layer", length = 1000, pattern = "fresh"},
	}
	for command in bad {
		testing.expect(t, session.apply(&s, {commands = []session.Command{command}}) != "")
		testing.expect_value(t, s.revision, 1)
		testing.expect_value(t, len(s.project.patterns), 3)
		testing.expect_value(t, s.project.patterns[0].length, 1234)
	}
	resize := []session.Command {
		session.Clip_Resize{id = "line", length = 1234}, // no-op preserves the link
		session.Clip_Resize{id = "line", length = 190}, // own ID already occupied
		session.Clip_Resize{id = "answer", length = 2000},
	}
	if !testing.expect_value(t, session.apply(&s, {commands = resize}), "") {return}
	testing.expect_value(t, s.project.clips[0], model.Clip{"line", "a", "line-1", 480, true})
	testing.expect_value(t, s.project.patterns[3].length, 190)
	testing.expect_value(t, s.project.patterns[3].notes[0], p.patterns[0].notes[0])
	testing.expect_value(t, s.project.patterns[0].length, 2000)
	testing.expect_value(t, p.patterns[0].length, 1234)
	testing.expect_value(t, session.travel(&s, false, 2, "undo"), "")
	testing.expect_value(t, s.project.clips[0].pattern, "line")
	testing.expect_value(t, session.travel(&s, true, 3, "redo"), "")
	testing.expect_value(t, s.project.clips[0].pattern, "line-1")
	testing.expect_value(t, session.validate(&s), "")
}
