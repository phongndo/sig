package core_tests

import "../../src/model"
import "../../src/session"
import "../../src/store"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:testing"

@(test)
expression_budget_and_schema :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Events")
	events := make([]model.Expression_Event, model.MAX_EXPRESSION_EVENTS)
	for &e, i in events {e = {fmt.aprintf("e%d", i), "bend", "attack", i % (2 * model.BAR), i % 16384}}
	setup := []session.Command {
		session.Pattern_Create{"p", "Part", 2},
		session.Expression_Import{"p", events},
		session.Pattern_Create{"q", "Other", 1},
	}
	if !testing.expect_value(t, session.apply(&s, {commands = setup}), "") {return}
	// Events have their own per-pattern IDs and one per-snapshot budget.
	disk := store.compress(&s)
	good, ok := store.encode(disk)
	if !testing.expect(t, ok && store.manifest(good)) {return}
	disk.schema = 13
	old, _ := store.encode(disk)
	testing.expect(t, !store.manifest(pre_freeze_fixture(old)))
	add := []session.Command{session.Expression_Insert{"q", "e0", "mod", "before", 1, 0}}
	testing.expect(t, session.apply(&s, {commands = add}) != "")
	testing.expect_value(t, s.revision, 1)
	disk.schema = session.SCHEMA
	disk.project.patterns[1].expression = events[:1]
	testing.expect(t, model.validate(&disk.project) != "")
	_, ok = store.encode(disk)
	testing.expect(t, !ok)
	excess, why := json.marshal(disk, {})
	testing.expect(t, why == nil && !store.manifest(excess))
}
