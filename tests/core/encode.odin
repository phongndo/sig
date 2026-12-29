package core_tests

import "../../src/model"
import "../../src/session"
import "../../src/store"
import "../../src/wire"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:strings"
import "core:testing"

@(private = "file")
assert_same_json :: proc(t: ^testing.T, disk: store.Disk_State, label: string) -> []byte {
	want, err := json.marshal(disk, {})
	testing.expectf(t, err == nil, "%s: json.marshal failed: %v", label, err)
	got, ok := store.encode(disk)
	testing.expectf(t, ok, "%s: store.encode failed", label)
	if !ok || err != nil {return nil}
	testing.expectf(
		t,
		string(got) == string(want),
		"%s: byte mismatch (got %d bytes, want %d bytes)",
		label,
		len(got),
		len(want),
	)
	return got
}

@(test)
encode_differential_empty_and_all_fields :: proc(t: ^testing.T) {
	a: vm.Arena; defer vm.arena_destroy(&a); context.allocator = vm.arena_allocator(&a)

	// Zero-value Disk_State and fresh blank session.
	got_zero := assert_same_json(t, store.Disk_State{}, "zero Disk_State")
	testing.expect(t, wire.safe(got_zero))
	blank := session.create("Blank")
	got_blank := assert_same_json(t, store.compress(&blank), "blank session")
	testing.expect(t, wire.safe(got_blank) && store.manifest(got_blank))

	// Rich fixture covering every field, subtle floats, flags, escaped Unicode, invalid UTF-8,
	// empty vs populated arrays, both history stacks, reuse entries, and varied note values.
	neg_zero := -0.0
	tracks := []model.Track {
		{"t0", "Plain", 0.0, neg_zero, false, false, 0, 0},
		{"t1", `Room 🎚 "A"\B/C'D`, -120.0, 1.0, true, false, -12.345, 16},
		{"t2", "Café — 日本語 𝄞", 12.0, -1.0, false, true, 0, 0},
		{"t3", "Ctrl:\b\f\n\r\t\x01\x1f\x7f", -3.5, 0.1234567890123456, true, true, 0, 0},
		{"t4", "Comb:\u0300 ZW:\u200b Astral:\U000e0001", 1e-6, 1e-7, false, false, 0, 0},
		{"t5", "BadUTF8:\xff\xfe", -1e-8, 1e21, false, false, 0, 0},
		{"t6", "LargeFloat", 1e20, -0.0000005, true, false, 0, 0},
	}
	samples := []model.Sample {
		{id = "s0", name = "OneShot"},
		{id = "s1", name = "Loop \"pad\"\t\u0300", loop_start = 32, loop_end = 16 << 20},
		{id = "s2", name = "Silent", kind = model.SOUND_MIDI, preset = "synth"},
	}
	clips := []model.Clip {
		{"c0", "t0", "p0", 0, false},
		{"c1", "t1", "p1", model.MAX_TICK - model.BAR, true},
	}
	long_id := strings.repeat("x", 96)
	notes := []model.Note {
		{"n0", "s0", 0, 0, 1, 0, ""},
		{"n1", "s1", model.BAR - 1, 127, 127, 1, "legato"},
		{"n2", "s0", 960, 60, 100, 1_000_000_000, ""},
		{"n_neg", "s1", -1, -128, min(int), max(int), ""},
		{long_id, "s0", 240, 64, 90, 480, ""},
		{`esc"id\n`, "s\t\x01\u0300\xff", 480, 67, 80, 120, ""},
	}
	head_proj := model.Project {
		tempo_points = {{tick = 960, tempo_milli = 76321, elapsed = 1 << 63}},
		name         = "Mix \"Final\" 🎚\n\u0300",
		tempo_milli  = 128500,
		tracks       = tracks,
		patterns     = []model.Pattern {
			{"p0", "Main\t\"A\"\\B", model.BAR, notes, {{"e1", "bend", "attack", 0, 8192}}},
			{"p1", "Empty", 2 * model.BAR, nil, nil},
		},
		clips        = clips,
		samples      = samples,
		automation   = []model.Automation_Lane {
			{
				"t0",
				"gain_db",
				true,
				{{0, -119.12345678901234, "linear"}, {model.MAX_TICK, 12, "step"}},
			},
			{"t0", "pan", false, {{960, neg_zero, "step"}}},
		},
	}
	undo_snap := store.Disk_Snapshot {
		project = model.Project {
			name = "Prev",
			tempo_milli = 120000,
			tracks = tracks[:2],
			patterns = []model.Pattern {
				{"p0", "Main", model.BAR, notes[1:2], nil},
				{"p1", "Empty", 2 * model.BAR, []model.Note{}, nil},
			},
			clips = nil,
			samples = samples[:1],
		},
		origin = "desktop\n\"click\"",
		request_id = "req-\u200b-1",
		reuse = []store.Reuse{{"p0", 1, 4}},
	}
	redo_snap := store.Disk_Snapshot {
		project = model.Project{name = "Next", tempo_milli = 140000},
		origin = "mcp",
		request_id = "",
		reuse = nil,
	}
	rich := store.Disk_State {
		schema     = session.SCHEMA,
		revision   = 42,
		project    = head_proj,
		undo       = []store.Disk_Snapshot{undo_snap},
		redo       = []store.Disk_Snapshot{redo_snap},
		origin     = "cli\\test",
		request_id = "id-\x1f-9",
	}
	assert_same_json(t, rich, "rich fixture")
}

@(test)
encode_differential_10k_compressed :: proc(t: ^testing.T) {
	a: vm.Arena; defer vm.arena_destroy(&a); context.allocator = vm.arena_allocator(&a)

	notes := make([]model.Note, 10000)
	for i in 0 ..< len(notes) {
		notes[i] = {
			fmt.aprintf("n%d", i),
			"kick",
			i % model.BAR,
			48 + i % 24,
			60 + i % 60,
			120 if i % 3 == 0 else 0,
			"",
		}
	}
	s := session.State {
		schema = session.SCHEMA,
		revision = 1,
		origin = "seed",
		project = model.Project {
			name = "Dense 10k",
			tempo_milli = 128000,
			tracks = []model.Track{{"t1", "Drums", -3.25, 0.125, false, true, 0, 0}},
			patterns = []model.Pattern{{"lane", "Lane", 16 * model.BAR, notes, nil}},
			clips = []model.Clip{{"c1", "t1", "lane", 0, true}},
			samples = []model.Sample {
				{id = "kick", name = "Kick", loop_start = 32, loop_end = 512},
			},
		},
	}
	for step in 0 ..< session.MAX_HISTORY {
		idx := [4]int{0, 4999 + step, 9999, 2500 + step}[step % 4]
		cur := s.project.patterns[0].notes[idx]
		cmd := []session.Command {
			session.Note_Update {
				"lane",
				cur.id,
				"kick",
				cur.tick,
				cur.key,
				70 + step,
				180 + step * 10,
			},
		}
		testing.expect_value(t, session.apply(&s, {origin = "bench", commands = cmd}), "")
	}
	testing.expect_value(t, session.travel(&s, false, nil, "u1"), "")
	testing.expect_value(t, session.travel(&s, false, nil, "u2"), "")

	disk := store.compress(&s)
	got := assert_same_json(t, disk, "10k compressed")
	testing.expect(t, wire.safe(got) && store.manifest(got))

	decoded: store.Disk_State
	testing.expect(
		t,
		json.unmarshal(
			got,
			&decoded,
			.JSON,
			flags = {.Disallow_Unknown_Fields, .Disallow_Integer_Wrap},
		) ==
		nil,
	)
	exp, exp_err := store.expand(&decoded)
	testing.expect_value(t, exp_err, "")
	if exp != nil {testing.expect_value(t, session.validate(exp), "")}
}

@(test)
encode_caps_and_errors :: proc(t: ^testing.T) {
	a: vm.Arena; defer vm.arena_destroy(&a); context.allocator = vm.arena_allocator(&a)

	// Non-finite floats must fail just like json.marshal.
	for bad in ([]f64{math.nan_f64(), math.inf_f64(1), math.inf_f64(-1)}) {
		d := store.Disk_State {
			schema = session.SCHEMA,
			project = model.Project {
				name = "Bad",
				tempo_milli = 120000,
				tracks = []model.Track{{"t", "T", bad, 0, false, false, 0, 0}},
			},
		}
		_, jerr := json.marshal(d, {})
		got, ok := store.encode(d)
		testing.expect(t, jerr != nil && !ok && got == nil)
	}

	// Preflight container and byte caps reject with zero allocations.
	reject_no_alloc := proc(t: ^testing.T, d: store.Disk_State, label: string) {
		tr: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tr, context.allocator)
		defer mem.tracking_allocator_destroy(&tr)
		got: []byte; ok: bool
		{context.allocator = mem.tracking_allocator(&tr); got, ok = store.encode(d)}
		testing.expectf(t, !ok && got == nil, "%s: expected failure", label)
		testing.expectf(
			t,
			tr.total_allocation_count == 0,
			"%s: allocs=%d",
			label,
			tr.total_allocation_count,
		)
	}

	over_notes := make([]model.Note, store.MAX_ENCODE_CONTAINERS + 1)
	reject_no_alloc(
		t,
		{
			schema = session.SCHEMA,
			project = {patterns = []model.Pattern{{"p", "P", model.BAR, over_notes, nil}}},
		},
		"notes > container cap",
	)

	over_controls := make([]model.Expression_Event, model.MAX_EXPRESSION_EVENTS + 1)
	reject_no_alloc(
		t,
		{schema = session.SCHEMA, project = {patterns = {{expression = over_controls}}}},
		"expression > event cap",
	)
	over_undo := make([]store.Disk_Snapshot, store.MAX_ENCODE_CONTAINERS + 1)
	reject_no_alloc(t, {schema = session.SCHEMA, undo = over_undo}, "undo > container cap")

	// Exercise the encoder alone with empty snapshots as cheap padding.
	// State and head use 16 containers. Add three for a point lane and one each for a preset, freeze and blend.
	// Each snapshot adds 15. Fill the remainder with reuse rows.
	n :: (store.MAX_ENCODE_CONTAINERS - 22) / 15
	pad :: store.MAX_ENCODE_CONTAINERS - 22 - n * 15
	boundary := store.Disk_State {
		schema = session.SCHEMA,
		undo   = over_undo[:n / 2],
		redo   = over_undo[n / 2:n],
	}
	boundary.project.automation = []model.Automation_Lane{{"t", "pan", false, {{0, 0, "step"}}}}
	boundary.project.plugin_presets = []model.Plugin_Preset{{}}
	boundary.project.freezes = []model.Frozen_Lane{{}}
	boundary.project.blends = []model.Blend{{}}
	boundary.redo[0].reuse = make([]store.Reuse, pad)
	bytes, ok := store.encode(boundary)
	if !testing.expect(t, ok && wire.safe(bytes)) {return}
	// No string in this synthetic input contains a brace or bracket.
	count := 0
	for c in bytes {if c == '{' || c == '[' {count += 1}}
	testing.expect_value(t, count, store.MAX_ENCODE_CONTAINERS)
	boundary.project.tracks = []model.Track{{}}
	reject_no_alloc(t, boundary, "one container over budget across both stacks")

	huge_str := strings.repeat("a", store.MAX_ENCODE_BYTES + 1)
	reject_no_alloc(t, {schema = session.SCHEMA, origin = huge_str}, "origin > byte cap")
	reject_no_alloc(
		t,
		{schema = session.SCHEMA, project = {name = huge_str}},
		"project.name > byte cap",
	)

	// Runtime bounded-writer cap stops oversized strings inside delegated json.marshal_to_writer.
	d_track := store.Disk_State {
		schema = session.SCHEMA,
		project = {tracks = []model.Track{{"t", huge_str, 0, 0, false, false, 0, 0}}},
	}
	got_track, ok_track := store.encode(d_track)
	testing.expect(t, !ok_track && got_track == nil)
}
