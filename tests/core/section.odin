package core_tests

import "../../src/model"
import "../../src/session"
import "core:fmt"
import vm "core:mem/virtual"
import "core:slice"
import "core:testing"

@(private = "file")
draft_from_state :: proc(s: ^session.State) -> session.Draft {
	p := s.project
	return session.Draft {
		tempo = model.clock(&p),
		tracks = slice.clone_to_dynamic(p.tracks),
		patterns = slice.clone_to_dynamic(p.patterns),
		clips = slice.clone_to_dynamic(p.clips),
		samples = slice.clone_to_dynamic(p.samples),
	}
}

@(private = "file")
apply_repeat :: proc(
	s: ^session.State,
	op: session.Arrangement_Repeat,
	expected: Maybe(int) = nil,
	origin := "test",
	dry_run := false,
) -> string {
	cmds := [1]session.Command{op}
	return session.apply(
		s,
		session.Batch {
			commands = cmds[:],
			origin = origin,
			dry_run = dry_run,
			expected_revision = expected,
		},
	)
}

@(private = "file")
seed_section_state :: proc(t: ^testing.T) -> session.State {
	s := session.create("Section")
	cmds := []session.Command {
		session.Track_Create{id = "drums", name = "Drums"},
		session.Track_Create{id = "bass", name = "Bass"},
		session.Track_Create{id = "vox", name = "Vox"},
		session.Pattern_Create{id = "beat", name = "Beat", bars = 1},
		session.Pattern_Create{id = "fill", name = "Fill", bars = 1},
		session.Pattern_Create{id = "pad", name = "Pad", bars = 2},
		session.Import{id = "kick", name = "Kick"},
		session.Note_Insert {
			pattern = "beat",
			id = "n1",
			sample = "kick",
			tick = 0,
			key = 60,
			velocity = 110,
			duration = nil,
		},
	}
	testing.expect_value(t, session.apply(&s, session.Batch{commands = cmds, origin = "seed"}), "")
	return s
}

@(test)
repeat_section_silence_linked_order_muted_and_ids :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	s := seed_section_state(t)
	bar := model.BAR

	// Selection [bar, 4*bar) (span = 3*bar):
	// - Leading silence on drums: [bar, 2*bar) empty; clip d1 at [2*bar, 3*bar) muted=true; trailing silence [3*bar, 4*bar).
	// - Bass has clip b1 at [bar, 2*bar) and clip b2 at [3*bar, 4*bar) (internal silence at [2*bar, 3*bar)).
	// - Vox is completely silent in [bar, 4*bar), and already has clip v_target inside target [4*bar, 10*bar).
	// - Pre-existing clip with ID "section-1" and "section-3" (outside selection) + max(int) ID test deterministic skipping.
	// - Order in clips intentionally interleaves tracks: b2, d1, b1.
	setup := []session.Command {
		session.Clip_Insert{id = "section-1", track = "drums", pattern = "beat", tick = 0},
		session.Clip_Insert{id = "section-3", track = "vox", pattern = "beat", tick = 0},
		session.Clip_Insert {
			id = "section-9223372036854775807",
			track = "vox",
			pattern = "beat",
			tick = 10 * bar,
		},
		session.Clip_Insert{id = "v_target", track = "vox", pattern = "pad", tick = 4 * bar},
		session.Clip_Insert{id = "b2", track = "bass", pattern = "fill", tick = 3 * bar},
		session.Clip_Insert {
			id = "d1",
			track = "drums",
			pattern = "beat",
			tick = 2 * bar,
			muted = true,
		},
		session.Clip_Insert{id = "b1", track = "bass", pattern = "beat", tick = bar},
		// Clip on involved lane starting exactly at target_end (10*bar): touching, not overlapping.
		session.Clip_Insert{id = "d_after", track = "drums", pattern = "beat", tick = 10 * bar},
	}
	testing.expect_value(
		t,
		session.apply(&s, session.Batch{commands = setup, origin = "setup"}),
		"",
	)
	orig_patterns := len(s.project.patterns)
	orig_clips := len(s.project.clips)

	op := session.Arrangement_Repeat {
		start_tick = bar,
		end_tick   = 4 * bar,
		copies     = 2,
	}
	testing.expect_value(t, apply_repeat(&s, op, s.revision, "repeat"), "")
	testing.expect_value(t, session.validate(&s), "")

	// Linked semantics: no new patterns created; all copies reference the source patterns.
	testing.expect_value(t, len(s.project.patterns), orig_patterns)
	testing.expect_value(t, len(s.project.clips), orig_clips + 6)

	// Existing clips preserved in exact original order.
	testing.expect_value(t, s.project.clips[0].id, "section-1")
	testing.expect_value(t, s.project.clips[4].id, "b2")
	testing.expect_value(t, s.project.clips[5].id, "d1")
	testing.expect_value(t, s.project.clips[6].id, "b1")
	testing.expect_value(t, s.project.clips[7].id, "d_after")

	// Generated copies preserve source clip ordering (b2, d1, b1), silence offsets, muted flag,
	// linked patterns, and deterministic unique valid IDs skipping section-1 and section-3.
	Expected :: struct {
		id, track, pattern: string,
		tick:               int,
		muted:              bool,
	}
	want := [6]Expected {
		// Copy 1 (+3*bar)
		{id = "section-2", track = "bass", pattern = "fill", tick = 6 * bar, muted = false},
		{id = "section-4", track = "drums", pattern = "beat", tick = 5 * bar, muted = true},
		{id = "section-5", track = "bass", pattern = "beat", tick = 4 * bar, muted = false},
		// Copy 2 (+6*bar)
		{id = "section-6", track = "bass", pattern = "fill", tick = 9 * bar, muted = false},
		{id = "section-7", track = "drums", pattern = "beat", tick = 8 * bar, muted = true},
		{id = "section-8", track = "bass", pattern = "beat", tick = 7 * bar, muted = false},
	}
	for w, i in want {
		got := s.project.clips[orig_clips + i]
		testing.expect(t, model.valid_id(got.id))
		testing.expect_value(t, got.id, w.id)
		testing.expect_value(t, got.track, w.track)
		testing.expect_value(t, got.pattern, w.pattern)
		testing.expect_value(t, got.tick, w.tick)
		testing.expect_value(t, got.muted, w.muted)
	}

	// Linked semantics verification: editing notes on "beat" affects source and all linked copies.
	edit_beat := []session.Command {
		session.Note_Insert {
			pattern = "beat",
			id = "n2",
			sample = "kick",
			tick = model.PPQ,
			key = 64,
			velocity = 90,
			duration = 240,
		},
	}
	testing.expect_value(
		t,
		session.apply(&s, session.Batch{commands = edit_beat, origin = "edit"}),
		"",
	)
	beat_pat := s.project.patterns[model.index(s.project.patterns, "beat")]
	testing.expect_value(t, len(beat_pat.notes), 2)
	for id in ([]string{"d1", "b1", "section-4", "section-5", "section-7", "section-8"}) {
		c := s.project.clips[model.index(s.project.clips, id)]
		testing.expect_value(t, c.pattern, "beat")
	}
}

@(test)
repeat_section_validation_and_limits :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// Nil draft rejected.
	testing.expect(
		t,
		session.repeat_section(
			nil,
			session.Arrangement_Repeat{start_tick = 0, end_tick = model.BAR, copies = 1},
		) !=
		"",
	)

	s := seed_section_state(t)
	bar := model.BAR
	setup := []session.Command {
		session.Clip_Insert{id = "c0", track = "drums", pattern = "beat", tick = bar},
		session.Clip_Insert{id = "c_pad", track = "bass", pattern = "pad", tick = 0},
	}
	testing.expect_value(
		t,
		session.apply(&s, session.Batch{commands = setup, origin = "setup"}),
		"",
	)

	// Invalid ranges and copy counts.
	bad_ops := []session.Arrangement_Repeat {
		{start_tick = -1, end_tick = bar, copies = 1},
		{start_tick = bar, end_tick = bar, copies = 1},
		{start_tick = 2 * bar, end_tick = bar, copies = 1},
		{start_tick = 0, end_tick = model.MAX_TICK + 1, copies = 1},
		{start_tick = 0, end_tick = 2 * bar, copies = 0},
		{start_tick = 0, end_tick = 2 * bar, copies = -3},
		{start_tick = 0, end_tick = 2 * bar, copies = session.MAX_REPEAT_COPIES + 1},
		// Source contains no clips.
		{start_tick = 2 * bar, end_tick = 3 * bar, copies = 1},
		// Crosses left edge: c_pad is [0, 2*bar), selection [bar, 2*bar).
		{start_tick = bar, end_tick = 2 * bar, copies = 1},
		// Crosses right edge: c_pad is [0, 2*bar), selection [0, bar).
		{start_tick = 0, end_tick = bar, copies = 1},
		// Crosses both edges: c_pad is [0, 2*bar), selection [10, bar).
		{start_tick = 10, end_tick = bar, copies = 1},
		// Crosses by 1 tick.
		{start_tick = 1, end_tick = 2 * bar, copies = 1},
		{start_tick = 0, end_tick = 2 * bar - 1, copies = 1},
	}
	for op, i in bad_ops {
		d := draft_from_state(&s)
		err := session.repeat_section(&d, op)
		testing.expectf(t, err != "", "bad_ops[%d] unexpectedly accepted: %v", i, op)
		testing.expect_value(t, len(d.clips), len(s.project.clips))
	}

	// Target overlap on involved lane (both direct clip overlap and silent gap inside target block).
	overlap_cases := []struct {
		label: string,
		tick:  int,
	} {
		{"silent gap inside target copy 1 on involved lane", 2 * bar},
		{"direct overlap copy 1", 3 * bar},
		{"partial overlap copy 1", 3 * bar + 100},
		{"direct overlap copy 2", 5 * bar},
		{"crosses end of copy 2", 6 * bar - 1},
	}
	for tc in overlap_cases {
		d := draft_from_state(&s)
		// Selection is [0, 2*bar) with copies=2 -> target is [2*bar, 6*bar).
		// drums has c0 at [bar, 2*bar) (so [0, bar) is silent on drums, [2*bar, 3*bar) is silent in copy 1).
		append(
			&d.clips,
			model.Clip{id = "blocker", track = "drums", pattern = "beat", tick = tc.tick},
		)
		before := len(d.clips)
		err := session.repeat_section(
			&d,
			session.Arrangement_Repeat{start_tick = 0, end_tick = 2 * bar, copies = 2},
		)
		testing.expectf(t, err != "", "%s: expected overlap rejection", tc.label)
		testing.expect_value(t, len(d.clips), before)
	}

	// Timeline overflow: end_tick + copies * span > MAX_TICK rejected; exact MAX_TICK accepted.
	{
		d := draft_from_state(&s)
		clear(&d.clips)
		append(&d.clips, model.Clip{id = "c0", track = "drums", pattern = "beat", tick = 0})
		half := model.MAX_TICK / 2
		testing.expect(
			t,
			session.repeat_section(
				&d,
				session.Arrangement_Repeat{start_tick = 0, end_tick = half + 1, copies = 1},
			) !=
			"",
		)
		testing.expect_value(t, len(d.clips), 1)
		testing.expect_value(
			t,
			session.repeat_section(
				&d,
				session.Arrangement_Repeat{start_tick = 0, end_tick = half, copies = 1},
			),
			"",
		)
		testing.expect_value(t, len(d.clips), 2)
		testing.expect_value(t, d.clips[1].tick, half)
	}

	// Missing or invalid source references and out-of-range existing clip ticks rejected.
	{
		d := draft_from_state(&s)
		append(&d.clips, model.Clip{id = "bad_t", track = "ghost", pattern = "beat", tick = 0})
		testing.expect(
			t,
			session.repeat_section(
				&d,
				session.Arrangement_Repeat{start_tick = 0, end_tick = 2 * bar, copies = 1},
			) !=
			"",
		)
	}
	{
		d := draft_from_state(&s)
		append(&d.clips, model.Clip{id = "bad_p", track = "drums", pattern = "ghost", tick = 0})
		testing.expect(
			t,
			session.repeat_section(
				&d,
				session.Arrangement_Repeat{start_tick = 0, end_tick = 2 * bar, copies = 1},
			) !=
			"",
		)
	}
	{
		d := draft_from_state(&s)
		d.patterns[0].length = 0
		testing.expect(
			t,
			session.repeat_section(
				&d,
				session.Arrangement_Repeat{start_tick = 0, end_tick = 2 * bar, copies = 1},
			) !=
			"",
		)
	}
	{
		d := draft_from_state(&s)
		append(&d.clips, model.Clip{id = "neg", track = "drums", pattern = "beat", tick = -1})
		testing.expect(
			t,
			session.repeat_section(
				&d,
				session.Arrangement_Repeat{start_tick = 0, end_tick = 2 * bar, copies = 1},
			) !=
			"",
		)
	}
	{
		d := draft_from_state(&s)
		append(
			&d.clips,
			model.Clip {
				id = "far",
				track = "drums",
				pattern = "beat",
				tick = model.MAX_TICK - bar + 1,
			},
		)
		testing.expect(
			t,
			session.repeat_section(
				&d,
				session.Arrangement_Repeat{start_tick = 0, end_tick = 2 * bar, copies = 1},
			) !=
			"",
		)
	}

	// Exact 2048-clip cap: 32 source clips * 63 copies = 2016 + 32 = 2048 passes; 64 copies = 2080 fails.
	{
		d := draft_from_state(&s)
		clear(&d.clips)
		for i in 0 ..< 32 {
			append(
				&d.clips,
				model.Clip {
					id = fmt.aprintf("src-%d", i),
					track = "drums",
					pattern = "beat",
					tick = i * bar,
				},
			)
		}
		// 64 copies -> 32 + 32*64 = 2080 > 2048 -> rejected atomically.
		testing.expect(
			t,
			session.repeat_section(
				&d,
				session.Arrangement_Repeat{start_tick = 0, end_tick = 32 * bar, copies = 64},
			) !=
			"",
		)
		testing.expect_value(t, len(d.clips), 32)
		// 63 copies -> 32 + 32*63 = 2048 == MAX_CLIPS -> succeeds!
		testing.expect_value(
			t,
			session.repeat_section(
				&d,
				session.Arrangement_Repeat{start_tick = 0, end_tick = 32 * bar, copies = 63},
			),
			"",
		)
		testing.expect_value(t, len(d.clips), model.MAX_CLIPS)
		// One more copy -> 2049 > 2048 -> rejected!
		testing.expect(
			t,
			session.repeat_section(
				&d,
				session.Arrangement_Repeat{start_tick = 0, end_tick = bar, copies = 1},
			) !=
			"",
		)
		testing.expect_value(t, len(d.clips), model.MAX_CLIPS)
	}

	// Max 64 copies with 1 clip succeeds (65 clips total).
	{
		d := draft_from_state(&s)
		clear(&d.clips)
		append(&d.clips, model.Clip{id = "only", track = "drums", pattern = "beat", tick = 0})
		testing.expect_value(
			t,
			session.repeat_section(
				&d,
				session.Arrangement_Repeat {
					start_tick = 0,
					end_tick = bar,
					copies = session.MAX_REPEAT_COPIES,
				},
			),
			"",
		)
		testing.expect_value(t, len(d.clips), 65)
		testing.expect_value(t, d.clips[64].tick, 64 * bar)
		testing.expect_value(t, d.clips[64].id, "section-64")
	}
}

@(test)
repeat_section_transaction_undo_redo_and_revision_conflicts :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	s := seed_section_state(t)
	bar := model.BAR
	setup := []session.Command {
		session.Clip_Insert{id = "c1", track = "drums", pattern = "beat", tick = 0, muted = false},
		session.Clip_Insert{id = "c2", track = "bass", pattern = "fill", tick = bar, muted = true},
	}
	testing.expect_value(
		t,
		session.apply(&s, session.Batch{commands = setup, origin = "setup"}),
		"",
	)
	rev_before := s.revision
	undo_before := len(s.undo)

	op := session.Arrangement_Repeat {
		start_tick = 0,
		end_tick   = 2 * bar,
		copies     = 2,
	}

	// Dry run succeeds without mutating state, revision, or undo history.
	testing.expect_value(t, apply_repeat(&s, op, rev_before, "dry", true), "")
	testing.expect_value(t, s.revision, rev_before)
	testing.expect_value(t, len(s.project.clips), 2)
	testing.expect_value(t, len(s.undo), undo_before)

	// Stale expected_revision fails before mutating anything.
	testing.expect(t, apply_repeat(&s, op, rev_before - 1, "stale") != "")
	testing.expect(t, apply_repeat(&s, op, rev_before + 1, "future") != "")
	testing.expect_value(t, s.revision, rev_before)
	testing.expect_value(t, len(s.project.clips), 2)

	// Commit repeat transaction.
	testing.expect_value(t, apply_repeat(&s, op, rev_before, "repeat"), "")
	testing.expect_value(t, session.validate(&s), "")
	testing.expect_value(t, s.revision, rev_before + 1)
	testing.expect_value(t, len(s.undo), undo_before + 1)
	testing.expect_value(t, len(s.redo), 0)
	testing.expect_value(t, len(s.project.clips), 6)

	// Re-applying with the old revision fails with revision conflict.
	testing.expect(t, apply_repeat(&s, op, rev_before, "repeat-again") != "")
	// Re-applying with current revision also fails because target now overlaps!
	testing.expect(t, apply_repeat(&s, op, s.revision, "overlap") != "")
	testing.expect_value(t, s.revision, rev_before + 1)
	testing.expect_value(t, len(s.project.clips), 6)

	// Undo with stale revision fails; undo with current revision restores exact prior clips.
	testing.expect(t, session.travel(&s, false, rev_before, "undo") != "")
	testing.expect_value(t, len(s.project.clips), 6)
	testing.expect_value(t, session.travel(&s, false, s.revision, "undo"), "")
	testing.expect_value(t, session.validate(&s), "")
	testing.expect_value(t, s.revision, rev_before + 2)
	testing.expect_value(t, len(s.project.clips), 2)
	testing.expect_value(t, len(s.redo), 1)
	testing.expect_value(t, s.project.clips[0].id, "c1")
	testing.expect_value(t, s.project.clips[1].id, "c2")

	// Redo with stale revision fails; redo with current revision restores repeated clips identically.
	testing.expect(t, session.travel(&s, true, rev_before + 1, "redo") != "")
	testing.expect_value(t, len(s.project.clips), 2)
	testing.expect_value(t, session.travel(&s, true, s.revision, "redo"), "")
	testing.expect_value(t, session.validate(&s), "")
	testing.expect_value(t, s.revision, rev_before + 3)
	testing.expect_value(t, len(s.project.clips), 6)
	testing.expect_value(t, s.project.clips[2].id, "section-1")
	testing.expect_value(t, s.project.clips[2].tick, 2 * bar)
	testing.expect_value(t, s.project.clips[2].muted, false)
	testing.expect_value(t, s.project.clips[3].id, "section-2")
	testing.expect_value(t, s.project.clips[3].tick, 3 * bar)
	testing.expect_value(t, s.project.clips[3].muted, true)
	testing.expect_value(t, s.project.clips[5].id, "section-4")
	testing.expect_value(t, s.project.clips[5].tick, 5 * bar)
	testing.expect_value(t, s.project.clips[5].muted, true)

	// Consecutive repeat of the expanded [0, 6*bar) block generates section-5..section-10 cleanly.
	expand := session.Arrangement_Repeat {
		start_tick = 0,
		end_tick   = 6 * bar,
		copies     = 1,
	}
	testing.expect_value(t, apply_repeat(&s, expand, s.revision, "repeat2"), "")
	testing.expect_value(t, session.validate(&s), "")
	testing.expect_value(t, len(s.project.clips), 12)
	testing.expect_value(t, s.project.clips[6].id, "section-5")
	testing.expect_value(t, s.project.clips[11].id, "section-10")
	testing.expect_value(t, s.project.clips[11].tick, 11 * bar)

	// Multi-command batch failure rolls back Arrangement_Repeat atomically.
	rev_ok := s.revision
	fail_batch := session.Batch {
		origin            = "rollback",
		expected_revision = rev_ok,
		commands          = []session.Command {
			session.Arrangement_Repeat{start_tick = 0, end_tick = 12 * bar, copies = 1},
			session.Track_Remove{id = "missing"},
		},
	}
	testing.expect(t, session.apply(&s, fail_batch) != "")
	testing.expect_value(t, s.revision, rev_ok)
	testing.expect_value(t, len(s.project.clips), 12)
}
