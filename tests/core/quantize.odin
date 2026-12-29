package core_tests

import "../../src/session"
import vm "core:mem/virtual"
import "core:testing"

@(test)
quantize :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Sketch")
	edits := []session.Command {
		session.Import{"a", "Keys"},
		session.Import{"b", "Drum"},
		session.Pattern_Create{"p", "Part", 2},
		session.Note_Insert{"p", "early", "a", 120, 60, 90, nil},
		session.Note_Insert{"p", "late", "a", 249, 64, 80, nil},
		session.Note_Insert{"p", "end", "a", 3839, 65, 100, nil},
		session.Note_Insert{"p", "next", "a", 3900, 65, 100, nil},
		session.Note_Insert{"p", "other", "b", 249, 61, 100, nil},
	}
	if !testing.expect(t, session.apply(&s, {commands = edits, origin = "test"}) == "") {return}
	q := session.Note_Quantize{"p", "a", 0, 3840, 240, 50}
	testing.expect(t, session.apply(&s, {commands = []session.Command{q}, origin = "test"}) == "")
	notes := s.project.patterns[0].notes
	testing.expect(t, notes[0].tick == 180 && notes[1].tick == 244 && notes[2].tick == 3719)
	testing.expect(t, notes[3].tick == 3900 && notes[4].tick == 249)
	q.strength = 100
	testing.expect(t, session.apply(&s, {commands = []session.Command{q}, origin = "test"}) == "")
	aligned := s.project.patterns[0].notes
	testing.expect(t, aligned[0].tick == 240 && aligned[1].tick == 240 && aligned[2].tick == 3600)
	testing.expect(t, aligned[1].velocity == 80 && aligned[1].id == "late")
	bad := q
	bad.grid = 0
	testing.expect(
		t,
		session.apply(
			&s,
			{commands = []session.Command{session.Tempo{130000}, bad}, origin = "test"},
		) !=
		"",
	)
	testing.expect(t, s.revision == 3 && s.project.tempo_milli == 120000)
	testing.expect(t, session.travel(&s, false, 3, "test") == "")
	testing.expect(t, s.project.patterns[0].notes[1].tick == 244)
}
