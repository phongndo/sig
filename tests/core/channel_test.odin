package core_tests

import "../../src/session"
import "../../src/store"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
channel_edits_and_history :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Parts")
	create := []session.Command{session.Track_Create{"kit", "Kit"}}
	if !testing.expect_value(t, session.apply(&s, {commands = create}), "") {return}
	for change in ([]session.Track_MIDI_Channel{{"kit", -1}, {"kit", 17}, {"kit", max(int)}, {"missing", 1}}) {
		bad := []session.Command{session.Track_MIDI_Channel{"kit", 10}, change}
		testing.expect(t, session.apply(&s, {commands = bad}) != "")
		testing.expect_value(t, s.project.tracks[0].midi_channel, 0)
		testing.expect_value(t, s.revision, 1)
	}
	assign := []session.Command{session.Track_MIDI_Channel{"kit", 16}}
	if !testing.expect_value(t, session.apply(&s, {commands = assign}), "") {return}
	if !testing.expect_value(t, session.travel(&s, false, 2, "test"), "") {return}

	// New reader accepts an omitted channel on one track of a v14 manifest
	// and validates assigned channels in redo even when the head uses none.
	root, err := os.mkdir_temp("", "sig-channel-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	path := fmt.aprintf("%s/project.json", root)
	if !testing.expect_value(t, store.save(root, &s), "") {return}
	fresh, read_err := os.read_entire_file(path, context.allocator)
	if !testing.expect(t, read_err == nil) {return}
	partial, changed := strings.replace(
		string(pre_freeze_fixture(fresh)),
		`,"midi_channel":0`,
		"",
		1,
	)
	if !testing.expect(t, changed && os.write_entire_file(path, partial) == nil) {return}
	loaded, why := store.load(root)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, loaded.project.tracks[0].midi_channel, 0)
	if !testing.expect_value(t, session.travel(loaded, true, 3, "test"), "") {return}
	testing.expect_value(t, loaded.project.tracks[0].midi_channel, 16)
	for value in ([]string{"17", "-1", "null", "true", `"2"`, "1.5", `2,"midi_channel":16`}) {
		bad, replaced := strings.replace(
			partial,
			`"midi_channel":16`,
			fmt.aprintf(`"midi_channel":%s`, value),
			1,
		)
		if !testing.expect(t, replaced && os.write_entire_file(path, bad) == nil) {return}
		_, problem := store.load(root)
		testing.expectf(t, problem != "", "accepted MIDI channel %s in redo", value)
	}
}
