package main

import "../../src/api"
import "../../src/audio"
import "../../src/model"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

@(private = "file")
parse_commands :: proc(
	t: ^testing.T,
	commands: string,
	allocator := context.temp_allocator,
) -> (
	json.Array,
	bool,
) {
	wrapped := fmt.tprintf("[%s]", commands)
	val, parse_err := json.parse(transmute([]byte)wrapped, .JSON, true, allocator)
	if !testing.expect(t, parse_err == nil, commands) {return nil, false}
	arr, ok := val.(json.Array)
	if !testing.expect(t, ok, commands) {return nil, false}
	return arr, true
}

@(test)
variations_commands_unit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Empty project: New works even with zero clips and arbitrary clip_index.
	empty := model.Project {
		name        = "Blank",
		tempo_milli = 120000,
	}
	cmds, sel, err := variation_commands(&empty, 0, 0, .New)
	testing.expect_value(t, err, "")
	testing.expect_value(t, sel, 0)
	testing.expect_value(
		t,
		cmds,
		`{"op":"track.create","id":"track-1","name":"Track 1"},{"op":"pattern.create","id":"pattern-1","name":"Pattern 1","bars":1},{"op":"clip.insert","id":"clip-1","track":"track-1","pattern":"pattern-1","tick":0}`,
	)

	// Multi-track, unsorted clips, non-bar timing, and fresh_id collisions.
	tracks := []model.Track {
		{id = "drums", name = "Drums"},
		{id = "bass", name = "Bass"},
		{id = "track-5", name = "Track 3"},
	}
	patterns := []model.Pattern {
		{id = "groove", name = "Groove", length = 2 * model.BAR},
		{id = "fill", name = "Fill", length = model.BAR},
		{id = "half", name = "Half", length = model.BAR / 2},
		{id = "pattern-5", name = "Pattern 4", length = model.BAR},
	}
	clips := []model.Clip {
		{id = "c_late", track = "drums", pattern = "fill", tick = 3 * model.BAR},
		{id = "c_early", track = "drums", pattern = "groove", tick = 0},
		{id = "c_bass", track = "bass", pattern = "fill", tick = 10 * model.BAR},
		{id = "clip-5", track = "bass", pattern = "half", tick = model.PPQ},
	}
	p := model.Project {
		name        = "Arrange",
		tempo_milli = 124000,
		tracks      = tracks,
		patterns    = patterns,
		clips       = clips,
	}

	// Repeat on c_early (track drums) places after c_late (ends at 4*BAR), ignoring bass at 10*BAR.
	cmds, sel, err = variation_commands(&p, 1, 4, .Repeat)
	testing.expect_value(t, err, "")
	testing.expect_value(t, sel, 4)
	testing.expect_value(
		t,
		cmds,
		`{"op":"clip.insert","id":"clip-5-1","track":"drums","pattern":"groove","tick":15360,"muted":false}`,
	)

	// Clone on c_early creates an independent cloned pattern at 4*BAR with collision-free IDs.
	cmds, sel, err = variation_commands(&p, 1, 4, .Clone)
	testing.expect_value(t, err, "")
	testing.expect_value(t, sel, 4)
	testing.expect_value(
		t,
		cmds,
		`{"op":"pattern.clone","id":"pattern-5-1","name":"Groove 2","source":"groove"},{"op":"clip.insert","id":"clip-5-1","track":"drums","pattern":"pattern-5-1","tick":15360,"muted":false}`,
	)

	// New on populated project creates new track + 1-bar pattern + clip at tick 0 with collision-free IDs & names.
	cmds, sel, err = variation_commands(&p, 99, 4, .New)
	testing.expect_value(t, err, "")
	testing.expect_value(t, sel, 4)
	testing.expect_value(
		t,
		cmds,
		`{"op":"track.create","id":"track-5-1","name":"Track 4"},{"op":"pattern.create","id":"pattern-5-1","name":"Pattern 5","bars":1},{"op":"clip.insert","id":"clip-5-1","track":"track-5-1","pattern":"pattern-5-1","tick":0}`,
	)

	// Unique on clip-5 (bass, tick = 960) preserves exact non-bar timing and selects last index.
	cmds, sel, err = variation_commands(&p, 3, 4, .Unique)
	testing.expect_value(t, err, "")
	testing.expect_value(t, sel, 3)
	testing.expect_value(
		t,
		cmds,
		`{"op":"pattern.clone","id":"pattern-5-1","name":"Half 2","source":"half"},{"op":"clip.assign","id":"clip-5","pattern":"pattern-5-1"}`,
	)

	// Unlink keeps both the clip ID and its array position.
	cmds, sel, err = variation_commands(&p, 0, 4, .Unique)
	testing.expect_value(t, err, "")
	testing.expect_value(t, sel, 0)

	// Remove removes instance only and clamps selected_index for first, middle, last, and sole clips.
	cmds, sel, err = variation_commands(&p, 0, 4, .Remove)
	testing.expect_value(t, err, "")
	testing.expect_value(t, sel, 0)
	testing.expect_value(t, cmds, `{"op":"clip.remove","id":"c_late"}`)

	cmds, sel, err = variation_commands(&p, 2, 4, .Remove)
	testing.expect_value(t, err, "")
	testing.expect_value(t, sel, 2)
	testing.expect_value(t, cmds, `{"op":"clip.remove","id":"c_bass"}`)

	cmds, sel, err = variation_commands(&p, 3, 4, .Remove)
	testing.expect_value(t, err, "")
	testing.expect_value(t, sel, 2)
	testing.expect_value(t, cmds, `{"op":"clip.remove","id":"clip-5"}`)

	// Non-bar-aligned end rounds up to the next free bar.
	offgrid := model.Project {
		name        = "Offgrid",
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "t1", name = "T1"}},
		patterns    = []model.Pattern{{id = "p1", name = "P1", length = model.BAR}},
		clips       = []model.Clip{{id = "c1", track = "t1", pattern = "p1", tick = model.PPQ}},
	}
	// Starts at 960, ends at 4800 -> next free bar is 2 * BAR = 7680.
	cmds, sel, err = variation_commands(&offgrid, 0, 0, .Repeat)
	testing.expect_value(t, err, "")
	testing.expect_value(t, sel, 1)
	testing.expect_value(
		t,
		cmds,
		`{"op":"clip.insert","id":"clip-1","track":"t1","pattern":"p1","tick":7680,"muted":false}`,
	)

	// Half-bar pattern at tick 0 -> ends at 1920 -> next free bar is 1 * BAR = 3840.
	half_bar := model.Project {
		name        = "Half",
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "t1", name = "T1"}},
		patterns    = []model.Pattern{{id = "p1", name = "P1", length = model.BAR / 2}},
		clips       = []model.Clip{{id = "c1", track = "t1", pattern = "p1", tick = 0}},
	}
	cmds, sel, err = variation_commands(&half_bar, 0, 0, .Repeat)
	testing.expect_value(t, err, "")
	testing.expect_value(t, sel, 1)
	testing.expect_value(
		t,
		cmds,
		`{"op":"clip.insert","id":"clip-1","track":"t1","pattern":"p1","tick":3840,"muted":false}`,
	)

	// Removing sole clip selects 0.
	cmds, sel, err = variation_commands(&half_bar, 0, 0, .Remove)
	testing.expect_value(t, err, "")
	testing.expect_value(t, sel, 0)
	testing.expect_value(t, cmds, `{"op":"clip.remove","id":"c1"}`)

	// Verify p was never mutated.
	testing.expect_value(t, len(p.tracks), 3)
	testing.expect_value(t, len(p.patterns), 4)
	testing.expect_value(t, len(p.clips), 4)
	testing.expect_value(t, p.clips[0].id, "c_late")
}

@(test)
variations_names :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	clone_name_of :: proc(t: ^testing.T, existing: []model.Pattern, source_index: int) -> string {
		p := model.Project {
			name        = "Names",
			tempo_milli = 120000,
			tracks      = []model.Track{{id = "t1", name = "Track 1"}},
			patterns    = existing,
			clips       = []model.Clip {
				{id = "c1", track = "t1", pattern = existing[source_index].id},
			},
		}
		cmds, _, err := variation_commands(&p, 0, 1, .Clone)
		if !testing.expect_value(t, err, "") {return ""}
		arr, ok := parse_commands(t, cmds)
		if !ok || !testing.expect_value(t, len(arr), 2) {return ""}
		obj, is_obj := arr[0].(json.Object)
		if !testing.expect(t, is_obj) {return ""}
		name, is_str := obj["name"].(string)
		testing.expect(t, is_str && model.valid_name(name), name)
		return name
	}

	// Sequential numbering and collision skipping.
	testing.expect_value(
		t,
		clone_name_of(t, []model.Pattern{{id = "p1", name = "Intro", length = model.BAR}}, 0),
		"Intro 2",
	)
	testing.expect_value(
		t,
		clone_name_of(
			t,
			[]model.Pattern {
				{id = "p1", name = "Intro", length = model.BAR},
				{id = "p2", name = "Intro 2", length = model.BAR},
			},
			0,
		),
		"Intro 3",
	)
	testing.expect_value(
		t,
		clone_name_of(
			t,
			[]model.Pattern {
				{id = "p1", name = "Pattern 1", length = model.BAR},
				{id = "p2", name = "Pattern 2", length = model.BAR},
			},
			1,
		),
		"Pattern 3",
	)
	// Numeric-only and zero-padded names stay intact as bases.
	testing.expect_value(
		t,
		clone_name_of(t, []model.Pattern{{id = "p1", name = "808", length = model.BAR}}, 0),
		"808 2",
	)
	testing.expect_value(
		t,
		clone_name_of(t, []model.Pattern{{id = "p1", name = "Kit 01", length = model.BAR}}, 0),
		"Kit 01 2",
	)
	// Quotes and backslashes round-trip cleanly through JSON encoding.
	testing.expect_value(
		t,
		clone_name_of(
			t,
			[]model.Pattern{{id = "p1", name = `Beat "A" \ Main`, length = model.BAR}},
			0,
		),
		`Beat "A" \ Main 2`,
	)
	// Blank / control-character / invalid UTF-8 source names sanitize to valid names.
	testing.expect_value(
		t,
		clone_name_of(t, []model.Pattern{{id = "p1", name = "   ", length = model.BAR}}, 0),
		"Pattern 2",
	)
	testing.expect_value(
		t,
		clone_name_of(
			t,
			[]model.Pattern{{id = "p1", name = "Bad\n\tName\x7f", length = model.BAR}},
			0,
		),
		"BadName 2",
	)
	bad_bytes := [5]byte{'O', 'k', 0xff, 0xfe, '!'}
	bad_utf8 := string(bad_bytes[:])
	testing.expect_value(
		t,
		clone_name_of(t, []model.Pattern{{id = "p1", name = bad_utf8, length = model.BAR}}, 0),
		"Ok! 2",
	)

	// 128-byte ASCII boundary truncation + collision avoidance.
	long_ascii := strings.repeat("A", 128, context.temp_allocator)
	taken_2 := fmt.tprintf("%s 2", strings.repeat("A", 126, context.temp_allocator))
	got_ascii := clone_name_of(
		t,
		[]model.Pattern {
			{id = "p1", name = long_ascii, length = model.BAR},
			{id = "p2", name = taken_2, length = model.BAR},
		},
		0,
	)
	testing.expect(t, len(got_ascii) <= 128 && model.valid_name(got_ascii), got_ascii)
	testing.expect_value(
		t,
		got_ascii,
		fmt.tprintf("%s 3", strings.repeat("A", 126, context.temp_allocator)),
	)

	// 128-byte multi-byte UTF-8 boundary (32 x 4-byte emoji = 128 bytes) never splits a rune.
	long_emoji := strings.repeat("🥁", 32, context.temp_allocator)
	testing.expect_value(t, len(long_emoji), 128)
	got_emoji := clone_name_of(
		t,
		[]model.Pattern{{id = "p1", name = long_emoji, length = model.BAR}},
		0,
	)
	testing.expect(t, len(got_emoji) <= 128 && utf8.valid_string(got_emoji), got_emoji)
	testing.expect(t, model.valid_name(got_emoji), got_emoji)
	testing.expect_value(
		t,
		got_emoji,
		fmt.tprintf("%s 2", strings.repeat("🥁", 31, context.temp_allocator)),
	)

	// 3-byte UTF-8 boundary (42 x 3-byte '♪' + 'a' = 127 bytes -> truncates 'a' cleanly to 126 + " 2" = 128).
	long_note := fmt.tprintf("%sa", strings.repeat("♪", 42, context.temp_allocator))
	testing.expect_value(t, len(long_note), 127)
	got_note := clone_name_of(
		t,
		[]model.Pattern{{id = "p1", name = long_note, length = model.BAR}},
		0,
	)
	testing.expect_value(t, len(got_note), 128)
	testing.expect(t, utf8.valid_string(got_note) && model.valid_name(got_note), got_note)
	testing.expect_value(
		t,
		got_note,
		fmt.tprintf("%s 2", strings.repeat("♪", 42, context.temp_allocator)),
	)

	// New avoids existing track and pattern names.
	collide_new := model.Project {
		name        = "NewNames",
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "t1", name = "Track 2"}},
		patterns    = []model.Pattern{{id = "p1", name = "Pattern 2", length = model.BAR}},
	}
	cmds, sel, err := variation_commands(&collide_new, 0, 0, .New)
	testing.expect_value(t, err, "")
	testing.expect_value(t, sel, 0)
	arr, ok := parse_commands(t, cmds)
	if ok && testing.expect_value(t, len(arr), 3) {
		testing.expect_value(t, arr[0].(json.Object)["name"].(string), "Track 3")
		testing.expect_value(t, arr[1].(json.Object)["name"].(string), "Pattern 3")
	}
}

@(test)
variations_edge_cases :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Nil project rejected for every mode.
	for mode in Variation {
		cmds, sel, err := variation_commands(nil, 0, 0, mode)
		testing.expect(t, cmds == "" && sel == 0 && err != "")
	}

	base := model.Project {
		name        = "Edge",
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "t1", name = "T1"}},
		patterns    = []model.Pattern{{id = "p1", name = "P1", length = model.BAR}},
		clips       = []model.Clip{{id = "c1", track = "t1", pattern = "p1", tick = 0}},
	}

	// Negative revision rejected for every mode.
	for mode in Variation {
		cmds, _, err := variation_commands(&base, 0, -1, mode)
		testing.expect(t, cmds == "" && err != "")
	}

	// Unknown mode cast rejected.
	{
		cmds, _, err := variation_commands(&base, 0, 0, Variation(99))
		testing.expect(t, cmds == "" && err != "")
	}

	// Empty clips: Repeat, Clone, Unique, Remove fail; New succeeds.
	empty := model.Project {
		name        = "Empty",
		tempo_milli = 120000,
	}
	for mode in ([]Variation{.Repeat, .Clone, .Unique, .Remove}) {
		cmds, _, err := variation_commands(&empty, 0, 0, mode)
		testing.expect(t, cmds == "" && err != "")
	}
	{
		cmds, sel, err := variation_commands(&empty, -1, 0, .New)
		testing.expect(t, cmds != "" && sel == 0 && err == "")
	}

	// Out-of-range clip_index fails for clip-dependent modes.
	for mode in ([]Variation{.Repeat, .Clone, .Unique, .Remove}) {
		for bad_idx in ([]int{-1, 1, 99}) {
			cmds, _, err := variation_commands(&base, bad_idx, 0, mode)
			testing.expect(t, cmds == "" && err != "")
		}
	}

	// Broken track/pattern references and invalid clip IDs.
	missing_track := model.Project {
		name        = "BadTrack",
		tempo_milli = 120000,
		patterns    = []model.Pattern{{id = "p1", name = "P1", length = model.BAR}},
		clips       = []model.Clip{{id = "c1", track = "gone", pattern = "p1", tick = 0}},
	}
	for mode in ([]Variation{.Repeat, .Clone, .Unique}) {
		_, _, err := variation_commands(&missing_track, 0, 0, mode)
		testing.expect(t, err != "")
	}
	// Remove can still clean up a clip with a valid clip ID.
	{
		cmds, sel, err := variation_commands(&missing_track, 0, 0, .Remove)
		testing.expect(t, cmds != "" && sel == 0 && err == "")
	}

	missing_pattern := model.Project {
		name        = "BadPattern",
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "t1", name = "T1"}},
		clips       = []model.Clip{{id = "c1", track = "t1", pattern = "gone", tick = 0}},
	}
	for mode in ([]Variation{.Repeat, .Clone, .Unique}) {
		_, _, err := variation_commands(&missing_pattern, 0, 0, mode)
		testing.expect(t, err != "")
	}

	bad_clip_id := model.Project {
		name        = "BadClip",
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "t1", name = "T1"}},
		patterns    = []model.Pattern{{id = "p1", name = "P1", length = model.BAR}},
		clips       = []model.Clip{{id = "BAD ID!", track = "t1", pattern = "p1", tick = 0}},
	}
	for mode in ([]Variation{.Unique, .Remove}) {
		_, _, err := variation_commands(&bad_clip_id, 0, 0, mode)
		testing.expect(t, err != "")
	}

	// Sibling clip on same track with missing pattern blocks Repeat/Clone.
	broken_sibling := model.Project {
		name        = "BrokenSibling",
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "t1", name = "T1"}},
		patterns    = []model.Pattern{{id = "p1", name = "P1", length = model.BAR}},
		clips       = []model.Clip {
			{id = "c1", track = "t1", pattern = "p1", tick = 0},
			{id = "c2", track = "t1", pattern = "missing", tick = model.BAR},
		},
	}
	for mode in ([]Variation{.Repeat, .Clone}) {
		_, _, err := variation_commands(&broken_sibling, 0, 0, mode)
		testing.expect(t, err != "")
	}

	// Timeline limit boundary: placing past MAX_TICK fails, placing at the last valid bar succeeds.
	last_valid_bar := ((model.MAX_TICK - model.BAR) / model.BAR) * model.BAR
	near_end := model.Project {
		name        = "NearEnd",
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "t1", name = "T1"}},
		patterns    = []model.Pattern{{id = "p1", name = "P1", length = model.BAR}},
		clips       = []model.Clip {
			{id = "c1", track = "t1", pattern = "p1", tick = last_valid_bar - model.BAR},
		},
	}
	{
		cmds, sel, err := variation_commands(&near_end, 0, 0, .Repeat)
		testing.expect(t, cmds != "" && sel == 1 && err == "")
	}
	at_end := model.Project {
		name        = "AtEnd",
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "t1", name = "T1"}},
		patterns    = []model.Pattern{{id = "p1", name = "P1", length = model.BAR}},
		clips       = []model.Clip {
			{id = "c1", track = "t1", pattern = "p1", tick = last_valid_bar},
		},
	}
	for mode in ([]Variation{.Repeat, .Clone}) {
		cmds, _, err := variation_commands(&at_end, 0, 0, mode)
		testing.expect(t, cmds == "" && err != "")
	}

	// Entity capacity limits: MAX_ITEMS tracks/patterns, MAX_CLIPS clips, MAX_NOTES notes.
	full_tracks := make([]model.Track, model.MAX_ITEMS, context.temp_allocator)
	for i in 0 ..< model.MAX_ITEMS {
		full_tracks[i] = {
			id   = fmt.tprintf("t-%d", i),
			name = fmt.tprintf("Track %d", i + 1),
		}
	}
	full_patterns := make([]model.Pattern, model.MAX_ITEMS, context.temp_allocator)
	for i in 0 ..< model.MAX_ITEMS {
		full_patterns[i] = {
			id     = fmt.tprintf("p-%d", i),
			name   = fmt.tprintf("Pattern %d", i + 1),
			length = model.BAR,
		}
	}
	full_clips := make([]model.Clip, model.MAX_CLIPS, context.temp_allocator)
	for i in 0 ..< model.MAX_CLIPS {
		full_clips[i] = {
			id      = fmt.tprintf("c-%d", i),
			track   = "t-0",
			pattern = "p-0",
			tick    = i * model.BAR,
		}
	}

	max_tracks_proj := model.Project {
		name        = "MaxTracks",
		tempo_milli = 120000,
		tracks      = full_tracks,
		patterns    = full_patterns[:1],
		clips       = full_clips[:1],
	}
	{
		_, _, err := variation_commands(&max_tracks_proj, 0, 0, .New)
		testing.expect(t, err != "")
		_, _, err = variation_commands(&max_tracks_proj, 0, 0, .Repeat)
		testing.expect_value(t, err, "")
	}

	max_patterns_proj := model.Project {
		name        = "MaxPatterns",
		tempo_milli = 120000,
		tracks      = full_tracks[:1],
		patterns    = full_patterns,
		clips       = full_clips[:1],
	}
	for mode in ([]Variation{.New, .Clone, .Unique}) {
		_, _, err := variation_commands(&max_patterns_proj, 0, 0, mode)
		testing.expect(t, err != "")
	}
	{
		_, _, err := variation_commands(&max_patterns_proj, 0, 0, .Repeat)
		testing.expect_value(t, err, "")
	}

	max_clips_proj := model.Project {
		name        = "MaxClips",
		tempo_milli = 120000,
		tracks      = full_tracks[:1],
		patterns    = full_patterns[:1],
		clips       = full_clips,
	}
	for mode in ([]Variation{.New, .Repeat, .Clone}) {
		_, _, err := variation_commands(&max_clips_proj, 0, 0, mode)
		testing.expect(t, err != "")
	}
	// Unique replaces in place (net 0 clips) and Remove reduces clips, so both succeed at MAX_CLIPS.
	{
		cmds, sel, err := variation_commands(&max_clips_proj, 0, 0, .Unique)
		testing.expect(t, cmds != "" && sel == 0 && err == "")
		cmds, sel, err = variation_commands(&max_clips_proj, model.MAX_CLIPS - 1, 0, .Remove)
		testing.expect(t, cmds != "" && sel == model.MAX_CLIPS - 2 && err == "")
	}

	// Note limit: cloning a pattern that would push total notes past MAX_NOTES fails.
	half_notes := make([]model.Note, model.MAX_NOTES / 2 + 1, context.temp_allocator)
	for i in 0 ..< len(half_notes) {
		half_notes[i] = {
			id       = fmt.tprintf("n-%d", i),
			sample   = "kick",
			tick     = 0,
			key      = 60,
			velocity = 100,
		}
	}
	heavy_notes := model.Project {
		name        = "HeavyNotes",
		tempo_milli = 120000,
		samples     = []model.Sample{{id = "kick", name = "Kick"}},
		tracks      = []model.Track{{id = "t1", name = "T1"}},
		patterns    = []model.Pattern {
			{id = "p1", name = "Heavy", length = model.BAR, notes = half_notes},
		},
		clips       = []model.Clip{{id = "c1", track = "t1", pattern = "p1", tick = 0}},
	}
	for mode in ([]Variation{.Clone, .Unique}) {
		_, _, err := variation_commands(&heavy_notes, 0, 0, mode)
		testing.expect(t, err != "")
	}
	// Repeat links instead of cloning notes, so it succeeds.
	{
		_, sel, err := variation_commands(&heavy_notes, 0, 0, .Repeat)
		testing.expect(t, sel == 1 && err == "")
	}
}

@(test)
variations_apply_roundtrip :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	defer free_all(context.temp_allocator)
	context.allocator = vm.arena_allocator(&arena)

	dir, mk_err := os.mkdir_temp("", "sig-variations-*", context.allocator)
	if !testing.expect(t, mk_err == nil) {return}
	defer os.remove_all(dir)

	wav := fmt.aprintf("%s/kick.wav", dir)
	if !testing.expect(t, os.write_entire_file(wav, audio.fixture()) == nil) {return}
	root := fmt.aprintf("%s/session.sigproj", dir)

	apply_raw :: proc(t: ^testing.T, root: string, rev: int, commands: string) -> bool {
		args := fmt.tprint(
			`{"version":1,"expected_revision":`,
			rev,
			`,"commands":[`,
			commands,
			`]}`,
			sep = "",
		)
		data, ok := api.call(root, "apply", transmute([]byte)args, "desktop")
		return testing.expect(t, ok, string(data))
	}

	load :: proc(t: ^testing.T, root: string) -> (^model.Project, int, bool) {
		p, rev, err := api.snapshot(root)
		return p, rev, testing.expect(t, err == "", err)
	}

	// Create bundle and import one sample.
	data, ok := api.call(root, "new", transmute([]byte)string(`{"name":"Variations"}`), "desktop")
	if !testing.expect(t, ok, string(data)) {return}
	imp := encode(struct {
		path, id:          string,
		expected_revision: int,
	}{wav, "kick", 0})
	data, ok = api.call(root, "import", transmute([]byte)imp, "desktop")
	if !testing.expect(t, ok, string(data)) {return}

	// 1. New on empty project -> 1 track, 1 blank 1-bar pattern, 1 clip at tick 0.
	p, rev, snap_ok := load(t, root)
	if !snap_ok {return}
	cmds, sel, err := variation_commands(p, 0, rev, .New)
	if !testing.expect_value(t, err, "") || !testing.expect_value(t, sel, 0) {return}
	if !apply_raw(t, root, rev, cmds) {return}

	p, rev, snap_ok = load(t, root)
	if !snap_ok {return}
	if !testing.expect(t, len(p.tracks) == 1 && len(p.patterns) == 1 && len(p.clips) == 1) {return}
	testing.expect_value(t, p.patterns[0].length, model.BAR)
	testing.expect_value(t, len(p.patterns[0].notes), 0)
	testing.expect_value(t, p.clips[0].tick, 0)
	first_track := p.tracks[0].id
	first_pattern := p.patterns[0].id

	// Insert a note so we can verify linked vs independent cloning.
	note_cmd := encode(struct {
		op, id, pattern, sample: string,
		tick, key, velocity:     int,
	}{"note.insert", "n1", first_pattern, "kick", 0, 60, 110})
	if !apply_raw(t, root, rev, note_cmd) {return}

	// 2. Repeat -> linked clip of first_pattern at tick BAR on same track.
	p, rev, snap_ok = load(t, root)
	if !snap_ok {return}
	cmds, sel, err = variation_commands(p, 0, rev, .Repeat)
	if !testing.expect_value(t, err, "") || !testing.expect_value(t, sel, 1) {return}
	if !apply_raw(t, root, rev, cmds) {return}

	p, rev, snap_ok = load(t, root)
	if !snap_ok {return}
	if !testing.expect(t, len(p.patterns) == 1 && len(p.clips) == 2) {return}
	testing.expect_value(t, p.clips[sel].track, first_track)
	testing.expect_value(t, p.clips[sel].pattern, first_pattern)
	testing.expect_value(t, p.clips[sel].tick, model.BAR)

	// 3. Unique on clip 0 -> keeps the clip at index 0 with its identity and tick.
	original_id := p.clips[0].id
	cmds, sel, err = variation_commands(p, 0, rev, .Unique)
	if !testing.expect_value(t, err, "") || !testing.expect_value(t, sel, 0) {return}
	if !apply_raw(t, root, rev, cmds) {return}

	p, rev, snap_ok = load(t, root)
	if !snap_ok {return}
	if !testing.expect(t, len(p.patterns) == 2 && len(p.clips) == 2) {return}
	// Remaining repeated clip stays linked to first_pattern at tick BAR.
	testing.expect_value(t, p.clips[1].pattern, first_pattern)
	testing.expect_value(t, p.clips[1].tick, model.BAR)
	testing.expect_value(t, p.clips[0].id, original_id)
	// Unique clip preserves track and tick 0, uses its own cloned pattern with copied note.
	unique_clip := p.clips[sel]
	testing.expect_value(t, unique_clip.track, first_track)
	testing.expect_value(t, unique_clip.tick, 0)
	testing.expect(t, unique_clip.pattern != first_pattern)
	unique_pat := p.patterns[model.index(p.patterns, unique_clip.pattern)]
	testing.expect_value(t, len(unique_pat.notes), 1)
	testing.expect_value(t, unique_pat.notes[0].velocity, 110)

	// Mutate unique_pat and verify first_pattern is unaffected.
	edit_note := encode(struct {
		op, id, pattern, sample: string,
		tick, key, velocity:     int,
	}{"note.update", "n1", unique_clip.pattern, "kick", 0, 60, 64})
	if !apply_raw(t, root, rev, edit_note) {return}
	p, rev, snap_ok = load(t, root)
	if !snap_ok {return}
	testing.expect_value(
		t,
		p.patterns[model.index(p.patterns, first_pattern)].notes[0].velocity,
		110,
	)
	testing.expect_value(
		t,
		p.patterns[model.index(p.patterns, unique_clip.pattern)].notes[0].velocity,
		64,
	)

	// 4. Clone on unique clip (index 0, tick 0) -> independent clone at next free bar (2 * BAR).
	cmds, sel, err = variation_commands(p, sel, rev, .Clone)
	if !testing.expect_value(t, err, "") || !testing.expect_value(t, sel, 2) {return}
	if !apply_raw(t, root, rev, cmds) {return}

	p, rev, snap_ok = load(t, root)
	if !snap_ok {return}
	if !testing.expect(t, len(p.patterns) == 3 && len(p.clips) == 3) {return}
	cloned_clip := p.clips[sel]
	testing.expect_value(t, cloned_clip.track, first_track)
	testing.expect_value(t, cloned_clip.tick, 2 * model.BAR)
	testing.expect(t, cloned_clip.pattern != unique_clip.pattern)
	cloned_pat := p.patterns[model.index(p.patterns, cloned_clip.pattern)]
	testing.expect_value(t, len(cloned_pat.notes), 1)
	testing.expect_value(t, cloned_pat.notes[0].velocity, 64)

	// 5. New on populated project -> new mixer track + blank 1-bar pattern + clip at tick 0.
	cmds, sel, err = variation_commands(p, sel, rev, .New)
	if !testing.expect_value(t, err, "") || !testing.expect_value(t, sel, 3) {return}
	if !apply_raw(t, root, rev, cmds) {return}

	p, rev, snap_ok = load(t, root)
	if !snap_ok {return}
	if !testing.expect(t, len(p.tracks) == 2 && len(p.patterns) == 4 && len(p.clips) == 4) {return}
	new_clip := p.clips[sel]
	testing.expect(t, new_clip.track != first_track)
	testing.expect_value(t, new_clip.tick, 0)
	new_pat := p.patterns[model.index(p.patterns, new_clip.pattern)]
	testing.expect_value(t, new_pat.length, model.BAR)
	testing.expect_value(t, len(new_pat.notes), 0)

	// 6. Remove removes clip instance only; tracks and patterns stay intact.
	cmds, sel, err = variation_commands(p, 2, rev, .Remove)
	if !testing.expect_value(t, err, "") || !testing.expect_value(t, sel, 2) {return}
	if !apply_raw(t, root, rev, cmds) {return}

	p, rev, snap_ok = load(t, root)
	if !snap_ok {return}
	testing.expect_value(t, len(p.clips), 3)
	testing.expect_value(t, len(p.tracks), 2)
	testing.expect_value(t, len(p.patterns), 4)
	testing.expect_value(t, p.clips[sel].id, new_clip.id)

	// Single undo restores the removed clip atomically.
	undo_args := encode(struct {
		expected_revision: int,
	}{rev})
	data, ok = api.call(root, "undo", transmute([]byte)undo_args, "desktop")
	if !testing.expect(t, ok, string(data)) {return}
	p, _, snap_ok = load(t, root)
	if !snap_ok {return}
	testing.expect_value(t, len(p.clips), 4)
}
