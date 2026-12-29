package core_tests

import "../../src/api"
import "../../src/model"
import "../../src/session"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:strings"
import "core:testing"

@(private = "file")
tf_seed :: proc(t: ^testing.T, notes: []session.Note_Insert) -> session.State {
	s := session.create("Transform")
	cmds := make([]session.Command, 3 + len(notes))
	cmds[0] = session.Track_Create {
		id   = "t0",
		name = "Synth",
	}
	cmds[1] = session.Pattern_Create {
		id   = "p0",
		name = "Roll",
		bars = 1,
	}
	cmds[2] = session.Import {
		id   = "keys",
		name = "Keys",
	}
	for n, i in notes {
		cmds[3 + i] = n
	}
	testing.expect_value(t, session.apply(&s, session.Batch{commands = cmds, origin = "seed"}), "")
	return s
}

@(private = "file")
tf_note :: proc(s: ^session.State, id: string) -> model.Note {
	p := s.project.patterns[0]
	idx := model.index(p.notes, id)
	assert(idx >= 0)
	return p.notes[idx]
}

@(private = "file")
tf_order :: proc(s: ^session.State) -> []string {
	notes := s.project.patterns[0].notes
	out := make([]string, len(notes))
	for n, i in notes {out[i] = n.id}
	return out
}

@(private = "file")
expect_order :: proc(t: ^testing.T, s: ^session.State, want: []string) {
	got := tf_order(s)
	if !testing.expect_value(t, len(got), len(want)) {return}
	for id, i in want {
		testing.expect_value(t, got[i], id)
	}
}

@(test)
transform_schema_decode_and_malformed_json :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	all := api.schemas()
	tf, ok := all["note.transform"]
	testing.expect(t, ok)
	testing.expect_value(t, len(tf), 5)
	testing.expect_value(t, tf["end_tick"], "integer?")
	testing.expect_value(t, tf["pattern"], "string")
	testing.expect_value(t, tf["ids"], "string[]")
	testing.expect_value(t, tf["mode"], "string")
	testing.expect_value(t, tf["amount"], "integer")

	// Valid decode produces exact typed session.Note_Transform.
	raw := `{"version":1,"commands":[{"op":"note.transform","pattern":"p0","ids":["n1","n2"],"mode":"transpose","amount":-5}]}`
	parsed, perr := json.parse(transmute([]byte)raw, .JSON, true)
	testing.expect(t, perr == nil)
	b, berr := api.batch(parsed.(json.Object), "test", false)
	testing.expect_value(t, berr, "")
	if !testing.expect_value(t, len(b.commands), 1) {return}
	cmd, is_tf := b.commands[0].(session.Note_Transform)
	testing.expect(t, is_tf)
	testing.expect_value(t, cmd.pattern, "p0")
	testing.expect_value(t, cmd.mode, "transpose")
	testing.expect_value(t, cmd.amount, -5)
	if testing.expect_value(t, len(cmd.ids), 2) {
		testing.expect_value(t, cmd.ids[0], "n1")
		testing.expect_value(t, cmd.ids[1], "n2")
	}

	// Exact 4096 target IDs decodes cleanly; 4097 is rejected.
	make_ids_batch := proc(n: int) -> string {
		sb := strings.builder_make()
		strings.write_string(
			&sb,
			`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","mode":"legato","amount":0,"ids":[`,
		)
		for i in 0 ..< n {
			if i > 0 {strings.write_byte(&sb, ',')}
			fmt.sbprintf(&sb, `"n%d"`, i)
		}
		strings.write_string(&sb, `]}]}`)
		return strings.to_string(sb)
	}
	ok_4096 := make_ids_batch(session.MAX_TRANSFORM_IDS)
	v4096, e4096 := json.parse(transmute([]byte)ok_4096, .JSON, true)
	testing.expect(t, e4096 == nil)
	b4096, err4096 := api.batch(v4096.(json.Object), "test", false)
	testing.expect_value(t, err4096, "")
	if len(b4096.commands) == 1 {
		testing.expect_value(
			t,
			len(b4096.commands[0].(session.Note_Transform).ids),
			session.MAX_TRANSFORM_IDS,
		)
	}

	bad_4097 := make_ids_batch(session.MAX_TRANSFORM_IDS + 1)
	v4097, e4097 := json.parse(transmute([]byte)bad_4097, .JSON, true)
	testing.expect(t, e4097 == nil)
	_, err4097 := api.batch(v4097.(json.Object), "test", false)
	testing.expect(t, err4097 != "")

	// Malformed JSON shapes must all be rejected.
	malformed := []string {
		// Missing required ids.
		`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","mode":"legato","amount":0}]}`,
		// Empty ids array.
		`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","ids":[],"mode":"legato","amount":0}]}`,
		// Non-array ids.
		`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","ids":"n1","mode":"legato","amount":0}]}`,
		`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","ids":null,"mode":"legato","amount":0}]}`,
		`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","ids":{},"mode":"legato","amount":0}]}`,
		// Invalid element types or empty string inside ids.
		`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","ids":["n1",2],"mode":"legato","amount":0}]}`,
		`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","ids":["n1",null],"mode":"legato","amount":0}]}`,
		`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","ids":[""],"mode":"legato","amount":0}]}`,
		// Missing / invalid amount, mode, pattern, or extra field.
		`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","ids":["n1"],"mode":"legato"}]}`,
		`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","ids":["n1"],"mode":"legato","amount":1.5}]}`,
		`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","ids":["n1"],"mode":"legato","amount":"0"}]}`,
		`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","ids":["n1"],"amount":0}]}`,
		`{"version":1,"commands":[{"op":"note.transform","ids":["n1"],"mode":"legato","amount":0}]}`,
		`{"version":1,"commands":[{"op":"note.transform","pattern":"p0","ids":["n1"],"mode":"legato","amount":0,"extra":true}]}`,
	}
	for bad, i in malformed {
		val, err := json.parse(transmute([]byte)bad, .JSON, true)
		testing.expectf(t, err == nil, "malformed[%d] parse failed", i)
		_, why := api.batch(val.(json.Object), "test", false)
		testing.expectf(t, why != "", "malformed[%d] unexpectedly decoded: %s", i, bad)
	}
}

@(test)
transform_legato_and_reverse :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	s := tf_seed(
		t,
		[]session.Note_Insert {
			{
				pattern = "p0",
				id = "c1",
				sample = "keys",
				tick = 0,
				key = 60,
				velocity = 100,
				duration = 0,
			},
			{
				pattern = "p0",
				id = "skip",
				sample = "keys",
				tick = 480,
				key = 55,
				velocity = 80,
				duration = 120,
			},
			{
				pattern = "p0",
				id = "c2",
				sample = "keys",
				tick = 0,
				key = 64,
				velocity = 100,
				duration = 2000,
			},
			{
				pattern = "p0",
				id = "m1",
				sample = "keys",
				tick = 960,
				key = 67,
				velocity = 95,
				duration = 240,
			},
			{
				pattern = "p0",
				id = "m2",
				sample = "keys",
				tick = 960,
				key = 71,
				velocity = 95,
				duration = 0,
			},
			{
				pattern = "p0",
				id = "end",
				sample = "keys",
				tick = 1920,
				key = 72,
				velocity = 110,
				duration = 100,
			},
		},
	)
	orig_order := []string{"c1", "skip", "c2", "m1", "m2", "end"}

	// Legato with non-zero amount rejected.
	testing.expect(
		t,
		session.apply(
			&s,
			session.Batch {
				origin = "test",
				commands = []session.Command {
					session.Note_Transform {
						pattern = "p0",
						ids = []string{"c1"},
						mode = "legato",
						amount = 1,
					},
				},
			},
		) !=
		"",
	)

	// Legato extends chords together to next later selected onset, ignoring unselected "skip",
	// and extends the final selected onset to pattern end (3840).
	sel := []string{"end", "c2", "m1", "c1", "m2"}
	testing.expect_value(
		t,
		session.apply(
			&s,
			session.Batch {
				origin = "test",
				commands = []session.Command {
					session.Note_Transform{pattern = "p0", ids = sel, mode = "legato", amount = 0},
				},
			},
		),
		"",
	)
	expect_order(t, &s, orig_order)
	testing.expect_value(t, tf_note(&s, "c1").duration, 960)
	testing.expect_value(t, tf_note(&s, "c2").duration, 960)
	testing.expect_value(t, tf_note(&s, "m1").duration, 960)
	testing.expect_value(t, tf_note(&s, "m2").duration, 960)
	testing.expect_value(t, tf_note(&s, "end").duration, model.BAR - 1920)
	// Unselected note is completely untouched.
	testing.expect_value(t, tf_note(&s, "skip").tick, 480)
	testing.expect_value(t, tf_note(&s, "skip").duration, 120)

	// Reverse on a selection where moving the earliest long note to last would overflow pattern -> reject atomically!
	s_rev := tf_seed(
		t,
		[]session.Note_Insert {
			{
				pattern = "p0",
				id = "a",
				sample = "keys",
				tick = 0,
				key = 60,
				velocity = 100,
				duration = 2000,
			},
			{
				pattern = "p0",
				id = "b",
				sample = "keys",
				tick = 240,
				key = 64,
				velocity = 100,
				duration = 120,
			},
			{
				pattern = "p0",
				id = "c",
				sample = "keys",
				tick = 3000,
				key = 67,
				velocity = 100,
				duration = 200,
			},
		},
	)
	testing.expect(
		t,
		session.apply(
			&s_rev,
			session.Batch {
				origin = "test",
				commands = []session.Command {
					session.Note_Transform {
						pattern = "p0",
						ids = []string{"a", "b", "c"},
						mode = "reverse",
						amount = 0,
					},
				},
			},
		) !=
		"",
	)
	// Atomic: ticks untouched after rejection.
	testing.expect_value(t, tf_note(&s_rev, "a").tick, 0)
	testing.expect_value(t, tf_note(&s_rev, "b").tick, 240)
	testing.expect_value(t, tf_note(&s_rev, "c").tick, 3000)

	// Valid reverse: reflects within [first, last], preserves chords, durations, order, and is an involution.
	s_ok := tf_seed(
		t,
		[]session.Note_Insert {
			{
				pattern = "p0",
				id = "a",
				sample = "keys",
				tick = 100,
				key = 60,
				velocity = 100,
				duration = 400,
			},
			{
				pattern = "p0",
				id = "b1",
				sample = "keys",
				tick = 340,
				key = 64,
				velocity = 90,
				duration = 0,
			},
			{
				pattern = "p0",
				id = "b2",
				sample = "keys",
				tick = 340,
				key = 67,
				velocity = 90,
				duration = 200,
			},
			{
				pattern = "p0",
				id = "c",
				sample = "keys",
				tick = 1060,
				key = 72,
				velocity = 110,
				duration = 300,
			},
		},
	)
	rev_cmd := session.Note_Transform {
		pattern = "p0",
		ids     = []string{"a", "b1", "b2", "c"},
		mode    = "reverse",
		amount  = 0,
	}
	testing.expect_value(
		t,
		session.apply(
			&s_ok,
			session.Batch{origin = "test", commands = []session.Command{rev_cmd}},
		),
		"",
	)
	expect_order(t, &s_ok, []string{"a", "b1", "b2", "c"})
	testing.expect_value(t, tf_note(&s_ok, "a").tick, 1060)
	testing.expect_value(t, tf_note(&s_ok, "a").duration, 400)
	testing.expect_value(t, tf_note(&s_ok, "b1").tick, 820)
	testing.expect_value(t, tf_note(&s_ok, "b1").duration, 0)
	testing.expect_value(t, tf_note(&s_ok, "b2").tick, 820)
	testing.expect_value(t, tf_note(&s_ok, "b2").duration, 200)
	testing.expect_value(t, tf_note(&s_ok, "c").tick, 100)
	testing.expect_value(t, tf_note(&s_ok, "c").duration, 300)

	// Reversing again restores original ticks exactly.
	testing.expect_value(
		t,
		session.apply(
			&s_ok,
			session.Batch{origin = "test", commands = []session.Command{rev_cmd}},
		),
		"",
	)
	testing.expect_value(t, tf_note(&s_ok, "a").tick, 100)
	testing.expect_value(t, tf_note(&s_ok, "b1").tick, 340)
	testing.expect_value(t, tf_note(&s_ok, "c").tick, 1060)
}

@(test)
transform_strum_transpose_velocity_and_humanize :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// 1) Strum positive (low->high) and negative (high->low), preserving ends where possible.
	s := tf_seed(
	t,
	[]session.Note_Insert {
		{
			pattern = "p0",
			id = "hi",
			sample = "keys",
			tick = 0,
			key = 67,
			velocity = 100,
			duration = 960,
		},
		{
			pattern = "p0",
			id = "lo",
			sample = "keys",
			tick = 0,
			key = 60,
			velocity = 100,
			duration = 960,
		},
		{
			pattern = "p0",
			id = "mid",
			sample = "keys",
			tick = 0,
			key = 64,
			velocity = 100,
			duration = 960,
		},
		{
			pattern = "p0",
			id = "solo",
			sample = "keys",
			tick = 1200,
			key = 62,
			velocity = 90,
			duration = 200,
		},
		// Short chord + one-shot at tick 2400 where shift >= duration on top note.
		{
			pattern = "p0",
			id = "s1",
			sample = "keys",
			tick = 2400,
			key = 50,
			velocity = 90,
			duration = 0,
		},
		{
			pattern = "p0",
			id = "s2",
			sample = "keys",
			tick = 2400,
			key = 55,
			velocity = 90,
			duration = 20,
		},
		{
			pattern = "p0",
			id = "s3",
			sample = "keys",
			tick = 2400,
			key = 60,
			velocity = 90,
			duration = 20,
		},
	},
	)
	order := []string{"hi", "lo", "mid", "solo", "s1", "s2", "s3"}
	all_ids := []string{"s3", "mid", "hi", "s1", "lo", "solo", "s2"}

	// Invalid strum amounts rejected.
	for bad_amt in ([]int{0, 241, -241, min(int)}) {
		testing.expect(
			t,
			session.apply(
				&s,
				session.Batch {
					origin = "test",
					commands = []session.Command {
						session.Note_Transform {
							pattern = "p0",
							ids = all_ids,
							mode = "strum",
							amount = bad_amt,
						},
					},
				},
			) !=
			"",
		)
	}

	// Positive strum (+30): low->high, end preserved at 960; one-shot stays 0; short note stays valid positive.
	testing.expect_value(
		t,
		session.apply(
			&s,
			session.Batch {
				origin = "test",
				commands = []session.Command {
					session.Note_Transform {
						pattern = "p0",
						ids = all_ids,
						mode = "strum",
						amount = 30,
					},
				},
			},
		),
		"",
	)
	expect_order(t, &s, order)
	testing.expect_value(t, tf_note(&s, "lo").tick, 0)
	testing.expect_value(t, tf_note(&s, "lo").duration, 960)
	testing.expect_value(t, tf_note(&s, "mid").tick, 30)
	testing.expect_value(t, tf_note(&s, "mid").duration, 930)
	testing.expect_value(t, tf_note(&s, "hi").tick, 60)
	testing.expect_value(t, tf_note(&s, "hi").duration, 900)
	testing.expect_value(t, tf_note(&s, "solo").tick, 1200)
	testing.expect_value(t, tf_note(&s, "solo").duration, 200)
	testing.expect_value(t, tf_note(&s, "s1").tick, 2400)
	testing.expect_value(t, tf_note(&s, "s1").duration, 0)
	testing.expect_value(t, tf_note(&s, "s2").tick, 2430)
	testing.expect_value(t, tf_note(&s, "s2").duration, 20)
	testing.expect_value(t, tf_note(&s, "s3").tick, 2460)
	testing.expect_value(t, tf_note(&s, "s3").duration, 20)

	// Undo strum, then test negative strum (-40): high->low!
	testing.expect_value(t, session.travel(&s, false, s.revision, "undo"), "")
	testing.expect_value(
		t,
		session.apply(
			&s,
			session.Batch {
				origin = "test",
				commands = []session.Command {
					session.Note_Transform {
						pattern = "p0",
						ids = []string{"lo", "mid", "hi"},
						mode = "strum",
						amount = -40,
					},
				},
			},
		),
		"",
	)
	testing.expect_value(t, tf_note(&s, "hi").tick, 0)
	testing.expect_value(t, tf_note(&s, "hi").duration, 960)
	testing.expect_value(t, tf_note(&s, "mid").tick, 40)
	testing.expect_value(t, tf_note(&s, "mid").duration, 920)
	testing.expect_value(t, tf_note(&s, "lo").tick, 80)
	testing.expect_value(t, tf_note(&s, "lo").duration, 880)

	// Strum pushing onset past pattern end is rejected atomically.
	s_edge := tf_seed(
		t,
		[]session.Note_Insert {
			{
				pattern = "p0",
				id = "e1",
				sample = "keys",
				tick = model.BAR - 100,
				key = 60,
				velocity = 100,
				duration = 50,
			},
			{
				pattern = "p0",
				id = "e2",
				sample = "keys",
				tick = model.BAR - 100,
				key = 64,
				velocity = 100,
				duration = 50,
			},
		},
	)
	testing.expect(
		t,
		session.apply(
			&s_edge,
			session.Batch {
				origin = "test",
				commands = []session.Command {
					session.Note_Transform {
						pattern = "p0",
						ids = []string{"e1", "e2"},
						mode = "strum",
						amount = 100,
					},
				},
			},
		) !=
		"",
	)
	testing.expect_value(t, tf_note(&s_edge, "e1").tick, model.BAR - 100)
	testing.expect_value(t, tf_note(&s_edge, "e2").tick, model.BAR - 100)

	// 2) Transpose: valid range, exact boundaries, and atomic MIDI range rejection.
	s_tr := tf_seed(
		t,
		[]session.Note_Insert {
			{
				pattern = "p0",
				id = "a",
				sample = "keys",
				tick = 0,
				key = 0,
				velocity = 10,
				duration = 100,
			},
			{
				pattern = "p0",
				id = "b",
				sample = "keys",
				tick = 200,
				key = 120,
				velocity = 120,
				duration = 100,
			},
		},
	)
	for bad_tr in ([]int{0, 128, -128}) {
		testing.expect(
			t,
			session.apply(
				&s_tr,
				session.Batch {
					origin = "test",
					commands = []session.Command {
						session.Note_Transform {
							pattern = "p0",
							ids = []string{"a"},
							mode = "transpose",
							amount = bad_tr,
						},
					},
				},
			) !=
			"",
		)
	}
	// +8 pushes "b" to 128 -> rejects atomically, leaving "a" at 0!
	testing.expect(
		t,
		session.apply(
			&s_tr,
			session.Batch {
				origin = "test",
				commands = []session.Command {
					session.Note_Transform {
						pattern = "p0",
						ids = []string{"a", "b"},
						mode = "transpose",
						amount = 8,
					},
				},
			},
		) !=
		"",
	)
	testing.expect_value(t, tf_note(&s_tr, "a").key, 0)
	testing.expect_value(t, tf_note(&s_tr, "b").key, 120)
	// +7 succeeds: 0 -> 7, 120 -> 127.
	testing.expect_value(
		t,
		session.apply(
			&s_tr,
			session.Batch {
				origin = "test",
				commands = []session.Command {
					session.Note_Transform {
						pattern = "p0",
						ids = []string{"a", "b"},
						mode = "transpose",
						amount = 7,
					},
				},
			},
		),
		"",
	)
	testing.expect_value(t, tf_note(&s_tr, "a").key, 7)
	testing.expect_value(t, tf_note(&s_tr, "b").key, 127)
	// Exact -127 on key 127 -> 0.
	testing.expect_value(
		t,
		session.apply(
			&s_tr,
			session.Batch {
				origin = "test",
				commands = []session.Command {
					session.Note_Transform {
						pattern = "p0",
						ids = []string{"b"},
						mode = "transpose",
						amount = -127,
					},
				},
			},
		),
		"",
	)
	testing.expect_value(t, tf_note(&s_tr, "b").key, 0)

	// 3) Velocity: signed +-1..126 clamp to [1, 127].
	for bad_v in ([]int{0, 127, -127}) {
		testing.expect(
			t,
			session.apply(
				&s_tr,
				session.Batch {
					origin = "test",
					commands = []session.Command {
						session.Note_Transform {
							pattern = "p0",
							ids = []string{"a"},
							mode = "velocity",
							amount = bad_v,
						},
					},
				},
			) !=
			"",
		)
	}
	testing.expect_value(
		t,
		session.apply(
			&s_tr,
			session.Batch {
				origin = "test",
				commands = []session.Command {
					session.Note_Transform {
						pattern = "p0",
						ids = []string{"a", "b"},
						mode = "velocity",
						amount = 20,
					},
				},
			},
		),
		"",
	)
	testing.expect_value(t, tf_note(&s_tr, "a").velocity, 30)
	testing.expect_value(t, tf_note(&s_tr, "b").velocity, 127)
	testing.expect_value(
		t,
		session.apply(
			&s_tr,
			session.Batch {
				origin = "test",
				commands = []session.Command {
					session.Note_Transform {
						pattern = "p0",
						ids = []string{"a", "b"},
						mode = "velocity",
						amount = -126,
					},
				},
			},
		),
		"",
	)
	testing.expect_value(t, tf_note(&s_tr, "a").velocity, 1)
	testing.expect_value(t, tf_note(&s_tr, "b").velocity, 1)

	// 4) Humanize: deterministic via stable note IDs, independent of ids order, preserves bounds.
	h_notes := make([]session.Note_Insert, 16)
	ids_fwd := make([]string, 16)
	ids_rev := make([]string, 16)
	for i in 0 ..< 16 {
		id := fmt.aprintf("h%d", i)
		ids_fwd[i] = id
		ids_rev[15 - i] = id
		tick :=
			0 if i == 0 else (model.BAR - 1 if i == 1 else (model.BAR - 120 if i == 2 else i * 200))
		dur := 0 if i == 1 else 120
		vel := 1 if i == 0 else (127 if i == 1 else 80)
		h_notes[i] = {
			pattern  = "p0",
			id       = id,
			sample   = "keys",
			tick     = tick,
			key      = 60 + i,
			velocity = vel,
			duration = dur,
		}
	}
	s_h1 := tf_seed(t, h_notes)
	s_h2 := tf_seed(t, h_notes)
	for bad_h in ([]int{-1, 0, 49}) {
		testing.expect(
			t,
			session.apply(
				&s_h1,
				session.Batch {
					origin = "test",
					commands = []session.Command {
						session.Note_Transform {
							pattern = "p0",
							ids = ids_fwd,
							mode = "humanize",
							amount = bad_h,
						},
					},
				},
			) !=
			"",
		)
	}
	testing.expect_value(
		t,
		session.apply(
			&s_h1,
			session.Batch {
				origin = "test",
				commands = []session.Command {
					session.Note_Transform {
						pattern = "p0",
						ids = ids_fwd,
						mode = "humanize",
						amount = 24,
					},
				},
			},
		),
		"",
	)
	testing.expect_value(
		t,
		session.apply(
			&s_h2,
			session.Batch {
				origin = "test",
				commands = []session.Command {
					session.Note_Transform {
						pattern = "p0",
						ids = ids_rev,
						mode = "humanize",
						amount = 24,
					},
				},
			},
		),
		"",
	)
	testing.expect_value(t, session.validate(&s_h1), "")
	expect_order(t, &s_h1, ids_fwd)

	tick_varied, vel_varied := false, false
	for i in 0 ..< 16 {
		n1 := s_h1.project.patterns[0].notes[i]
		n2 := s_h2.project.patterns[0].notes[i]
		// Deterministic and independent of ids order.
		testing.expect_value(t, n1, n2)
		orig := h_notes[i]
		testing.expect(t, abs(n1.tick - orig.tick) <= 24)
		testing.expect(t, abs(n1.velocity - orig.velocity) <= 6)
		testing.expect(t, n1.tick >= 0 && n1.tick < model.BAR)
		testing.expect(t, n1.tick + n1.duration <= model.BAR)
		testing.expect(t, n1.velocity >= 1 && n1.velocity <= 127)
		if n1.tick != orig.tick {tick_varied = true}
		if n1.velocity != orig.velocity {vel_varied = true}
	}
	testing.expect(t, tick_varied)
	testing.expect(t, vel_varied)
}

@(test)
transform_validation_atomicity_undo_and_budget :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	s := tf_seed(
		t,
		[]session.Note_Insert {
			{
				pattern = "p0",
				id = "n0",
				sample = "keys",
				tick = 0,
				key = 60,
				velocity = 100,
				duration = 240,
			},
			{
				pattern = "p0",
				id = "n1",
				sample = "keys",
				tick = 480,
				key = 64,
				velocity = 100,
				duration = 240,
			},
		},
	)

	// Validation errors: unknown pattern, unknown note, duplicate ID, empty IDs, unknown mode, tombstone ID.
	bad_cmds := []session.Command {
		session.Note_Transform {
			pattern = "nope",
			ids = []string{"n0"},
			mode = "legato",
			amount = 0,
		},
		session.Note_Transform {
			pattern = "p0",
			ids = []string{"missing"},
			mode = "legato",
			amount = 0,
		},
		session.Note_Transform {
			pattern = "p0",
			ids = []string{"n0", "n0"},
			mode = "transpose",
			amount = 2,
		},
		session.Note_Transform{pattern = "p0", ids = nil, mode = "legato", amount = 0},
		session.Note_Transform{pattern = "p0", ids = []string{""}, mode = "legato", amount = 0},
		session.Note_Transform{pattern = "p0", ids = []string{"n0"}, mode = "unknown", amount = 0},
	}
	for cmd, i in bad_cmds {
		err := session.apply(&s, session.Batch{origin = "test", commands = []session.Command{cmd}})
		testing.expectf(t, err != "", "bad_cmds[%d] unexpectedly succeeded", i)
	}

	// Tombstoned note (removed earlier in the same batch) must be rejected as unknown.
	tombstone := session.Batch {
		origin   = "test",
		commands = []session.Command {
			session.Note_Remove{pattern = "p0", id = "n1"},
			session.Note_Transform {
				pattern = "p0",
				ids = []string{"n0", "n1"},
				mode = "transpose",
				amount = 3,
			},
		},
	}
	testing.expect(t, session.apply(&s, tombstone) != "")
	// Atomic rollback: n1 still exists and n0 is untouched!
	testing.expect_value(t, len(s.project.patterns[0].notes), 2)
	testing.expect_value(t, tf_note(&s, "n0").key, 60)

	// Commit valid transform + verify undo/redo preserves exact state and order.
	rev := s.revision
	testing.expect_value(
		t,
		session.apply(
			&s,
			session.Batch {
				origin = "test",
				expected_revision = rev,
				commands = []session.Command {
					session.Note_Transform {
						pattern = "p0",
						ids = []string{"n0", "n1"},
						mode = "transpose",
						amount = 5,
					},
				},
			},
		),
		"",
	)
	testing.expect_value(t, tf_note(&s, "n0").key, 65)
	testing.expect_value(t, tf_note(&s, "n1").key, 69)
	testing.expect_value(t, session.travel(&s, false, s.revision, "undo"), "")
	testing.expect_value(t, tf_note(&s, "n0").key, 60)
	testing.expect_value(t, tf_note(&s, "n1").key, 64)
	testing.expect_value(t, session.travel(&s, true, s.revision, "redo"), "")
	testing.expect_value(t, tf_note(&s, "n0").key, 65)
	testing.expect_value(t, tf_note(&s, "n1").key, 69)

	// Combined d.scanned_notes budget (8 * MAX_NOTES = 262,144):
	// Build a pattern with 4096 notes, then combine 64 transforms of 4096 IDs (= 262,144, exact cap -> ok)
	// vs 64 transforms + 1 more transform or quantize (> 262,144 -> rejected atomically!).
	big := session.create("Budget")
	seed_cmds := make([]session.Command, 3)
	seed_cmds[0] = session.Track_Create {
		id   = "t0",
		name = "T",
	}
	seed_cmds[1] = session.Pattern_Create {
		id   = "p0",
		name = "P",
		bars = 4,
	}
	seed_cmds[2] = session.Import {
		id   = "keys",
		name = "Keys",
	}
	testing.expect_value(
		t,
		session.apply(&big, session.Batch{origin = "seed", commands = seed_cmds}),
		"",
	)
	ids := make([]string, session.MAX_TRANSFORM_IDS)
	ins := make([]session.Command, session.MAX_TRANSFORM_IDS)
	for i in 0 ..< session.MAX_TRANSFORM_IDS {
		id := fmt.aprintf("b%d", i)
		ids[i] = id
		ins[i] = session.Note_Insert {
			pattern  = "p0",
			id       = id,
			sample   = "keys",
			tick     = i * 2,
			key      = 60,
			velocity = 100,
			duration = 0,
		}
	}
	testing.expect_value(
		t,
		session.apply(&big, session.Batch{origin = "fill", commands = ins}),
		"",
	)

	// 64 * 4096 == 262,144 == 8 * MAX_NOTES -> succeeds!
	exact := make([]session.Command, 64)
	for i in 0 ..< 64 {
		exact[i] = session.Note_Transform {
			pattern = "p0",
			ids     = ids,
			mode    = "velocity",
			amount  = 1 if i % 2 == 0 else -1,
		}
	}
	testing.expect_value(
		t,
		session.apply(&big, session.Batch{origin = "ok", commands = exact, dry_run = true}),
		"",
	)

	// Combining 64 transforms (262,144) + 1 Note_Quantize (4096) exceeds 8 * MAX_NOTES -> rejected!
	over := make([]session.Command, 65)
	copy(over[:64], exact)
	over[64] = session.Note_Quantize {
		pattern   = "p0",
		sample    = "keys",
		from_tick = 0,
		to_tick   = model.BAR,
		grid      = 240,
		strength  = 100,
	}
	testing.expect(t, session.apply(&big, session.Batch{origin = "over", commands = over}) != "")
	// Also 64 transforms + 1 tiny transform (1 ID -> 262,145 > 262,144) -> rejected!
	over[64] = session.Note_Transform {
		pattern = "p0",
		ids     = ids[:1],
		mode    = "velocity",
		amount  = 1,
	}
	testing.expect(t, session.apply(&big, session.Batch{origin = "over2", commands = over}) != "")
}
