package core_tests

import "../../src/api"
import "../../src/files"
import "../../src/model"
import "../../src/session"
import "../../src/store"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
r_add_str :: proc(out: ^[dynamic]rawptr, s: string) {
	if len(s) > 0 {append(out, raw_data(s))}
}

@(private = "file")
r_add_slice :: proc(out: ^[dynamic]rawptr, s: []$T) {
	if len(s) > 0 {append(out, raw_data(s))}
}

@(private = "file")
r_collect_project_ptrs :: proc(out: ^[dynamic]rawptr, p: ^model.Project) {
	r_add_str(out, p.name)
	r_add_slice(out, p.tracks)
	for t in p.tracks {
		r_add_str(out, t.id)
		r_add_str(out, t.name)
	}
	r_add_slice(out, p.samples)
	for sm in p.samples {
		r_add_str(out, sm.id)
		r_add_str(out, sm.name)
		r_add_str(out, sm.kind)
		r_add_str(out, sm.preset)
	}
	r_add_slice(out, p.clips)
	for c in p.clips {
		r_add_str(out, c.id)
		r_add_str(out, c.track)
		r_add_str(out, c.pattern)
	}
	r_add_slice(out, p.freezes)
	for &f in p.freezes {
		r_add_str(out, f.track)
		r_add_str(out, f.sample)
		r_add_str(out, f.source_sha256)
		r_add_str(out, f.wav_sha256)
	}
	r_add_slice(out, p.plugin_presets)
	for &preset in p.plugin_presets {
		r_add_str(out, preset.id)
		r_add_str(out, preset.name)
		r_add_str(out, preset.track)
		r_add_str(out, preset.format)
		r_add_str(out, preset.class_id)
		r_add_str(out, preset.sha256)
	}
	r_add_slice(out, p.automation)
	for &lane in p.automation {
		r_add_str(out, lane.track)
		r_add_str(out, lane.parameter)
		r_add_slice(out, lane.points)
		for &point in lane.points {r_add_str(out, point.shape)}
	}
	r_add_slice(out, p.patterns)
	for pat in p.patterns {
		r_add_str(out, pat.id)
		r_add_str(out, pat.name)
		r_add_slice(out, pat.expression)
		for e in pat.expression {
			r_add_str(out, e.id)
			r_add_str(out, e.kind)
			r_add_str(out, e.phase)
		}
		r_add_slice(out, pat.notes)
		for n in pat.notes {
			r_add_str(out, n.id)
			r_add_str(out, n.sample)
		}
	}
}

@(private = "file")
r_collect_state_ptrs :: proc(s: ^session.State, alloc := context.allocator) -> []rawptr {
	out := make([dynamic]rawptr, 0, 256, alloc)
	r_add_str(&out, s.origin)
	r_add_str(&out, s.request_id)
	r_collect_project_ptrs(&out, &s.project)
	r_add_slice(&out, s.undo)
	r_add_slice(&out, s.redo)
	for stack in ([2][]session.Snapshot{s.undo, s.redo}) {
		for &snap in stack {
			r_add_str(&out, snap.origin)
			r_add_str(&out, snap.request_id)
			r_collect_project_ptrs(&out, &snap.project)
		}
	}
	return out[:]
}

@(private = "file")
r_collect_validated_ptrs :: proc(v: ^store.Validated, alloc := context.allocator) -> []rawptr {
	out := make([dynamic]rawptr, 0, 256, alloc)
	if len(v.manifest) > 0 {append(&out, raw_data(v.manifest))}
	r_add_str(&out, v.disk.origin)
	r_add_str(&out, v.disk.request_id)
	r_collect_project_ptrs(&out, &v.disk.project)
	r_add_slice(&out, v.disk.undo)
	r_add_slice(&out, v.disk.redo)
	for stack in ([2][]store.Disk_Snapshot{v.disk.undo, v.disk.redo}) {
		for &snap in stack {
			r_add_str(&out, snap.origin)
			r_add_str(&out, snap.request_id)
			r_collect_project_ptrs(&out, &snap.project)
			r_add_slice(&out, snap.reuse)
			for r in snap.reuse {r_add_str(&out, r.pattern)}
		}
	}
	return out[:]
}

@(private = "file")
r_expect_disjoint_ptrs :: proc(t: ^testing.T, old_ptrs, new_ptrs: []rawptr, label: string) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	seen := make(map[rawptr]bool, len(old_ptrs), vm.arena_allocator(&scratch))
	for p in old_ptrs {seen[p] = true}
	for p in new_ptrs {
		if seen[p] {
			testing.expectf(t, false, "%s: aliased string/buffer pointer %p", label, p)
			return
		}
	}
}

@(private = "file")
r_state_json :: proc(s: ^session.State, alloc := context.allocator) -> string {
	b, err := json.marshal(s^, {}, alloc)
	if err != nil {return ""}
	return string(b)
}

@(private = "file")
r_error_info :: proc(resp: []byte) -> (code: string, revision: int) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	parsed: struct {
		ok:       bool,
		error:    struct {
			code, message: string,
		},
		revision: int,
	}
	if json.unmarshal(resp, &parsed, .JSON, allocator = vm.arena_allocator(&scratch)) != nil {
		return "", -1
	}
	return strings.clone(parsed.error.code), parsed.revision
}

@(private = "file")
r_assert_warm_matches_cold :: proc(
	t: ^testing.T,
	root: string,
	v: ^store.Validated,
	label: string,
) {
	wa, ca: vm.Arena
	defer vm.arena_destroy(&wa)
	defer vm.arena_destroy(&ca)

	warm: ^session.State
	werr: string
	warm_json: string
	{
		context.allocator = vm.arena_allocator(&wa)
		disk_bytes, rerr := files.read_child(root, "project.json", 16 << 20)
		testing.expectf(t, rerr == "", "%s: read manifest: %s", label, rerr)
		testing.expectf(
			t,
			string(disk_bytes) == string(v.manifest),
			"%s: retained manifest bytes differ from disk",
			label,
		)
		warm, werr = store.load(root, previous = v)
		testing.expectf(t, werr == "" && warm != nil, "%s: warm load failed: %s", label, werr)
		if warm == nil {return}
		testing.expectf(t, session.validate(warm) == "", "%s: warm state invalid", label)
		warm_json = r_state_json(warm)
	}

	cold: ^session.State
	cerr: string
	cold_json: string
	{
		context.allocator = vm.arena_allocator(&ca)
		cold, cerr = store.load(root)
		testing.expectf(t, cerr == "" && cold != nil, "%s: cold load failed: %s", label, cerr)
		if cold == nil {return}
		cold_json = r_state_json(cold)
	}

	testing.expectf(t, warm_json == cold_json, "%s: warm load diverged from cold load", label)
}

@(private = "file")
r_seed_rich_project :: proc(t: ^testing.T, root: string, note_count: int) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	testing.expect_value(t, store.create(root, "Alpha1"), "")
	s, err := store.load(root)
	testing.expect_value(t, err, "")
	if s == nil {return}

	cmds := make([dynamic]session.Command, 0, note_count + 16)
	append(
		&cmds,
		session.Track_Create{"drums", "Drums1"},
		session.Track_Create{"bass", "Bass_1"},
		session.Preset_Import {
			{"p", "Lead", "bass", "clap", "org.Synth", strings.repeat("a", 64), 96},
			false,
		},
		session.Mixer_Mute{"bass", true},
		session.Mixer_Solo{"drums", true},
		session.Automation_Set{"drums", "gain_db", {{0, -5, "linear"}, {960, -3, "step"}}, nil},
		session.Import{"kick", "Kick1"},
		session.Import{"snare", "Snare"},
		session.Sound_Create{"lead", "Lead", model.SOUND_KEYS},
		session.Sound_Create{"guide", "Guide", model.SOUND_MIDI},
		session.Sound_Preset{"guide", "p"},
		session.Sample_Loop{"kick", 32, 256},
		session.Pattern_Create{"lane", "MainLane", 4},
		session.Expression_Insert{"lane", "wheel", "bend", "attack", 120, 9200},
		session.Pattern_Create{"tiny", "TinyPat", 1},
		session.Clip_Insert{"c1", "drums", "lane", 0, nil},
		session.Clip_Insert{"c2", "bass", "tiny", model.BAR, true},
	)
	for i in 0 ..< note_count {
		append(
			&cmds,
			session.Note_Insert {
				pattern = "lane",
				id = fmt.aprintf("n%d", i),
				sample = "kick" if i % 2 == 0 else "snare",
				tick = (i * 12) % (4 * model.BAR),
				key = 60 + i % 12,
				velocity = 80,
				duration = 120 if i % 3 == 0 else 0,
			},
		)
	}
	for i in 0 ..< 4 {
		append(
			&cmds,
			session.Note_Insert {
				pattern = "tiny",
				id = fmt.aprintf("t%d", i),
				sample = "snare",
				tick = i * 240,
				key = 64,
				velocity = 90,
				duration = 60,
			},
		)
	}
	testing.expect_value(
		t,
		session.apply(
			s,
			session.Batch{commands = cmds[:], origin = "seed01", request_id = "req_01"},
		),
		"",
	)
	s.project.freezes = []model.Frozen_Lane {
		{"bass", "guide", strings.repeat("b", 64), strings.repeat("c", 64), 1, true},
	}
	testing.expect_value(t, store.save(root, s), "")
}

@(test)
retention_store_load_exact_reuse_and_no_aliased_strings :: proc(t: ^testing.T) {
	base: vm.Arena
	defer vm.arena_destroy(&base)
	base_alloc := vm.arena_allocator(&base)
	context.allocator = base_alloc

	tmp, mk_err := os.mkdir_temp("", "sig-retain-load-*", base_alloc)
	testing.expect(t, mk_err == nil)
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/proj.sigproj", tmp)
	r_seed_rich_project(t, root, 48)

	// Build both undo and redo history with reuse spans.
	{
		seed_arena: vm.Arena
		defer vm.arena_destroy(&seed_arena)
		context.allocator = vm.arena_allocator(&seed_arena)
		s, err := store.load(root)
		testing.expect_value(t, err, "")
		if s == nil {return}
		testing.expect_value(
			t,
			session.apply(
				s,
				{
					origin = "edit01",
					request_id = "req_02",
					commands = []session.Command {
						session.Note_Update{"lane", "n0", "kick", 0, 60, 91, 120},
					},
				},
			),
			"",
		)
		testing.expect_value(
			t,
			session.apply(
				s,
				{
					origin = "edit02",
					request_id = "req_03",
					commands = []session.Command {
						session.Note_Update {
							"lane",
							"n47",
							"snare",
							(47 * 12) % (4 * model.BAR),
							71,
							92,
							0,
						},
					},
				},
			),
			"",
		)
		testing.expect_value(t, session.travel(s, false, nil, "undo01"), "")
		testing.expect(t, len(s.undo) == 2 && len(s.redo) == 1)
		testing.expect_value(t, store.save(root, s), "")
	}

	// Arena 1: cold load with keep.
	a1: vm.Arena
	a1_alive := true
	defer if a1_alive {vm.arena_destroy(&a1)}
	v1: store.Validated
	s1_ptrs, v1_ptrs: []rawptr
	golden_json: string
	{
		context.allocator = vm.arena_allocator(&a1)
		s1, err := store.load(root, keep = &v1)
		testing.expect_value(t, err, "")
		if s1 == nil {return}
		testing.expect(t, len(v1.manifest) > 0 && len(v1.disk.undo) == 2 && len(v1.disk.redo) == 1)
		testing.expect(t, len(v1.disk.undo[1].reuse) > 0 && len(v1.disk.redo[0].reuse) > 0)
		s1_ptrs = r_collect_state_ptrs(s1, base_alloc)
		v1_ptrs = r_collect_validated_ptrs(&v1, base_alloc)
		golden_json = r_state_json(s1, base_alloc)
	}

	// Arena 2: warm load reusing v1, producing independent s2 + v2.
	a2: vm.Arena
	a2_alive := true
	defer if a2_alive {vm.arena_destroy(&a2)}
	v2: store.Validated
	s2: ^session.State
	s2_ptrs, v2_ptrs: []rawptr
	{
		context.allocator = vm.arena_allocator(&a2)
		err: string
		s2, err = store.load(root, previous = &v1, keep = &v2)
		testing.expect_value(t, err, "")
		if s2 == nil {return}
		testing.expect_value(t, string(v2.manifest), string(v1.manifest))
		s2_ptrs = r_collect_state_ptrs(s2, base_alloc)
		v2_ptrs = r_collect_validated_ptrs(&v2, base_alloc)
		r_expect_disjoint_ptrs(t, s1_ptrs, s2_ptrs, "store.load state a1->a2")
		r_expect_disjoint_ptrs(t, v1_ptrs, s2_ptrs, "store.load validated->state a1->a2")
		r_expect_disjoint_ptrs(t, v1_ptrs, v2_ptrs, "store.load validated a1->a2")
		r_expect_disjoint_ptrs(t, s1_ptrs, v2_ptrs, "store.load state->validated a1->a2")
	}

	// Destroy Arena 1 completely before reading s2/v2 or warm-loading Arena 3.
	vm.arena_destroy(&a1)
	a1_alive = false
	{
		check_arena: vm.Arena
		defer vm.arena_destroy(&check_arena)
		context.allocator = vm.arena_allocator(&check_arena)
		testing.expect_value(t, session.validate(s2), "")
		testing.expect_value(t, r_state_json(s2), golden_json)
	}

	// Arena 3: warm load chained from v2, then destroy Arena 2.
	a3: vm.Arena
	defer vm.arena_destroy(&a3)
	v3: store.Validated
	s3: ^session.State
	{
		context.allocator = vm.arena_allocator(&a3)
		err: string
		s3, err = store.load(root, previous = &v2, keep = &v3)
		testing.expect_value(t, err, "")
		if s3 == nil {return}
		s3_ptrs := r_collect_state_ptrs(s3, base_alloc)
		v3_ptrs := r_collect_validated_ptrs(&v3, base_alloc)
		r_expect_disjoint_ptrs(t, s2_ptrs, s3_ptrs, "store.load state a2->a3")
		r_expect_disjoint_ptrs(t, v2_ptrs, v3_ptrs, "store.load validated a2->a3")
	}
	vm.arena_destroy(&a2)
	a2_alive = false

	{
		check_arena: vm.Arena
		defer vm.arena_destroy(&check_arena)
		context.allocator = vm.arena_allocator(&check_arena)
		testing.expect_value(t, session.validate(s3), "")
		testing.expect_value(t, r_state_json(s3), golden_json)
	}
	r_assert_warm_matches_cold(t, root, &v3, "chained store.load")

	// Zero-value Validated falls back cleanly to cold load.
	{
		za: vm.Arena
		defer vm.arena_destroy(&za)
		context.allocator = vm.arena_allocator(&za)
		empty: store.Validated
		sz, err := store.load(root, previous = &empty)
		testing.expect_value(t, err, "")
		if sz != nil {testing.expect_value(t, r_state_json(sz), golden_json)}
	}
}

@(test)
retention_api_head_call_and_save_keep :: proc(t: ^testing.T) {
	base: vm.Arena
	defer vm.arena_destroy(&base)
	base_alloc := vm.arena_allocator(&base)
	context.allocator = base_alloc

	tmp, mk_err := os.mkdir_temp("", "sig-retain-api-*", base_alloc)
	testing.expect(t, mk_err == nil)
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/api.sigproj", tmp)
	r_seed_rich_project(t, root, 48)

	// Arena 1: api.head with keep.
	a1: vm.Arena
	a1_alive := true
	defer if a1_alive {vm.arena_destroy(&a1)}
	v1: api.Validated
	h1: api.Head
	v1_ptrs: []rawptr
	{
		context.allocator = vm.arena_allocator(&a1)
		err: string
		h1, err = api.head(root, keep = &v1)
		testing.expect_value(t, err, "")
		if h1.project == nil {return}
		testing.expect_value(t, h1.revision, 1)
		testing.expect_value(t, h1.undo_depth, 1)
		testing.expect_value(t, h1.redo_depth, 0)
		testing.expect_value(t, h1.origin, "seed01")
		v1_ptrs = r_collect_validated_ptrs(&v1, base_alloc)
	}

	// Arena 2: api.call using previous = &v1 and committed = &c1, with an
	// ephemeral request args buffer destroyed immediately after api.call.
	a2: vm.Arena
	a2_alive := true
	defer if a2_alive {vm.arena_destroy(&a2)}
	c1: api.Commit
	{
		context.allocator = vm.arena_allocator(&a2)
		context.temp_allocator = vm.arena_allocator(&a2)
		req_arena: vm.Arena
		req_bytes: []byte
		{
			req_str := fmt.aprint(
				`{"version":1,"expected_revision":1,"request_id":"req_api_1","commands":[{"op":"note.update","pattern":"lane","id":"n0","sample":"kick","tick":0,"key":60,"velocity":105}]}`,
				allocator = vm.arena_allocator(&req_arena),
			)
			req_bytes = transmute([]byte)req_str
		}
		origin := fmt.aprintf("api_step_1")
		resp, ok := api.call(root, "apply", req_bytes, origin, committed = &c1, previous = &v1)
		// Poison and destroy caller's request args buffer right after api.call.
		for &b in req_bytes {b = 'X'}
		vm.arena_destroy(&req_arena)

		testing.expectf(t, ok, "api.call failed: %s", string(resp))
		if !ok || c1.state.project == nil {return}
		testing.expect_value(t, c1.state.revision, 2)
		testing.expect_value(t, c1.state.undo_depth, 2)
		testing.expect_value(t, c1.state.origin, "api_step_1")
		c1_ptrs := r_collect_validated_ptrs(&c1.validated, base_alloc)
		r_expect_disjoint_ptrs(t, v1_ptrs, c1_ptrs, "api.head->api.call validated")
	}

	// Destroy Arena 1; Arena 2's committed project & validated cache must survive.
	vm.arena_destroy(&a1)
	a1_alive = false
	testing.expect_value(t, c1.state.project.name, "Alpha1")
	testing.expect_value(t, c1.state.project.patterns[0].notes[0].velocity, 105)
	testing.expect_value(t, c1.validated.disk.request_id, "req_api_1")
	r_assert_warm_matches_cold(t, root, &c1.validated, "api.call after destroying head arena")

	// Direct store.save(..., keep = &vs) followed by warm store.load in a new arena.
	a3: vm.Arena
	a3_alive := true
	defer if a3_alive {vm.arena_destroy(&a3)}
	vs: store.Validated
	vs_ptrs: []rawptr
	{
		context.allocator = vm.arena_allocator(&a3)
		s, err := store.load(root, previous = &c1.validated)
		testing.expect_value(t, err, "")
		if s == nil {return}
		testing.expect_value(
			t,
			session.apply(
				s,
				{
					origin = "savekeep",
					request_id = "req_save_1",
					commands = []session.Command {
						session.Note_Update{"lane", "n1", "snare", 12, 61, 108, 0},
					},
				},
			),
			"",
		)
		testing.expect_value(t, store.save(root, s, keep = &vs), "")
		vs_ptrs = r_collect_validated_ptrs(&vs, base_alloc)
	}
	vm.arena_destroy(&a2)
	a2_alive = false

	a4: vm.Arena
	defer vm.arena_destroy(&a4)
	v4: store.Validated
	s4: ^session.State
	{
		context.allocator = vm.arena_allocator(&a4)
		err: string
		s4, err = store.load(root, previous = &vs, keep = &v4)
		testing.expect_value(t, err, "")
		if s4 == nil {return}
		r_expect_disjoint_ptrs(
			t,
			vs_ptrs,
			r_collect_state_ptrs(s4, base_alloc),
			"store.save keep -> store.load",
		)
	}
	vm.arena_destroy(&a3)
	a3_alive = false
	testing.expect_value(t, s4.project.patterns[0].notes[1].velocity, 108)
	r_assert_warm_matches_cold(t, root, &v4, "store.save keep roundtrip")
}

@(test)
retention_external_same_length_same_revision_edits :: proc(t: ^testing.T) {
	base: vm.Arena
	defer vm.arena_destroy(&base)
	base_alloc := vm.arena_allocator(&base)
	context.allocator = base_alloc

	tmp, mk_err := os.mkdir_temp("", "sig-retain-ext-*", base_alloc)
	testing.expect(t, mk_err == nil)
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/ext.sigproj", tmp)
	mpath := fmt.aprintf("%s/project.json", root)
	r_seed_rich_project(t, root, 48)

	// Retain validated snapshot at revision 1.
	cache_arena: vm.Arena
	defer vm.arena_destroy(&cache_arena)
	cached: api.Validated
	{
		context.allocator = vm.arena_allocator(&cache_arena)
		h, err := api.head(root, keep = &cached)
		testing.expect_value(t, err, "")
		if h.project == nil {return}
		testing.expect_value(t, h.revision, 1)
	}
	orig_str := string(cached.manifest)

	// Same-length, same-revision external mutations across distinct fields.
	Same_Len_Case :: struct {
		label, old_sub, new_sub: string,
	}
	cases := []Same_Len_Case {
		{"project name", `"name":"Alpha1"`, `"name":"Beta_2"`},
		{"track name", `"name":"Drums1"`, `"name":"Drums2"`},
		{
			"note velocity",
			`"id":"n0","sample":"kick","tick":0,"key":60,"velocity":80`,
			`"id":"n0","sample":"kick","tick":0,"key":60,"velocity":81`,
		},
		{"origin", `"origin":"seed01"`, `"origin":"ext_02"`},
		{"undo origin", `"origin":"create"`, `"origin":"ext_u0"`},
	}

	for tc in cases {
		testing.expectf(t, len(tc.old_sub) == len(tc.new_sub), "%s: length mismatch", tc.label)
		mut_arena: vm.Arena
		defer vm.arena_destroy(&mut_arena)
		context.allocator = vm.arena_allocator(&mut_arena)

		mutated, replaced := strings.replace(orig_str, tc.old_sub, tc.new_sub, 1)
		testing.expectf(t, replaced, "%s: substring not found", tc.label)
		testing.expectf(t, len(mutated) == len(orig_str), "%s: byte length changed", tc.label)
		testing.expect(t, files.publish(mpath, transmute([]byte)mutated, true) == "")

		loaded, lerr := store.load(root, previous = &cached)
		testing.expectf(t, lerr == "" && loaded != nil, "%s: load failed: %s", tc.label, lerr)
		if loaded == nil {continue}
		testing.expect_value(t, loaded.revision, 1)
		switch tc.label {
		case "project name":
			testing.expect_value(t, loaded.project.name, "Beta_2")
		case "track name":
			testing.expect_value(t, loaded.project.tracks[0].name, "Drums2")
		case "note velocity":
			testing.expect_value(t, loaded.project.patterns[0].notes[0].velocity, 81)
		case "origin":
			testing.expect_value(t, loaded.origin, "ext_02")
		case "undo origin":
			testing.expect(t, len(loaded.undo) == 1 && loaded.undo[0].origin == "ext_u0")
		}
	}

	// A retained editor snapshot pins the project it came from even if a
	// replacement happens to have the same byte count and revision.
	{
		call_arena: vm.Arena
		defer vm.arena_destroy(&call_arena)
		context.allocator = vm.arena_allocator(&call_arena)
		context.temp_allocator = vm.arena_allocator(&call_arena)

		mutated, replaced := strings.replace(orig_str, `"name":"Alpha1"`, `"name":"Beta_2"`, 1)
		testing.expect(t, replaced && len(mutated) == len(orig_str))
		testing.expect(t, files.publish(mpath, transmute([]byte)mutated, true) == "")

		req := transmute([]byte)string(
			`{"version":1,"expected_revision":1,"commands":[{"op":"note.update","pattern":"lane","id":"n0","sample":"kick","tick":0,"key":60,"velocity":99}]}`,
		)
		c: api.Commit
		for method in ([3]string{"apply", "undo", "redo"}) {
			args :=
				req if method == "apply" else transmute([]byte)string(`{"expected_revision":1}`)
			resp, ok := api.call(root, method, args, "desktop", committed = &c, previous = &cached)
			code, rev := r_error_info(resp)
			testing.expectf(
				t,
				!ok && code == "conflict" && rev == 1,
				"unexpected %s response %s",
				method,
				string(resp),
			)
			testing.expect(t, c.state.project == nil && len(c.validated.manifest) == 0)
			data, err := os.read_entire_file(mpath, context.allocator)
			testing.expect(t, err == nil && string(data) == mutated)
		}
		// A fresh gesture against the reloaded project succeeds.
		fresh: api.Validated
		_, why := api.head(root, keep = &fresh)
		if !testing.expect_value(t, why, "") {return}
		resp, ok := api.call(root, "apply", req, "desktop", committed = &c, previous = &fresh)
		testing.expectf(t, ok, "api.call failed: %s", string(resp))
		if !ok || c.state.project == nil {return}
		testing.expect_value(t, c.state.revision, 2)
		testing.expect_value(t, c.state.project.name, "Beta_2")
		testing.expect_value(t, c.state.project.patterns[0].notes[0].velocity, 99)
		r_assert_warm_matches_cold(t, root, &c.validated, "post external same-length edit")
	}
}

@(test)
retention_stale_conflict_and_malformed_external_changes :: proc(t: ^testing.T) {
	base: vm.Arena
	defer vm.arena_destroy(&base)
	base_alloc := vm.arena_allocator(&base)
	context.allocator = base_alloc

	tmp, mk_err := os.mkdir_temp("", "sig-retain-bad-*", base_alloc)
	testing.expect(t, mk_err == nil)
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/bad.sigproj", tmp)
	mpath := fmt.aprintf("%s/project.json", root)
	r_seed_rich_project(t, root, 48)

	// Retain validated snapshot at revision 1.
	a1: vm.Arena
	defer vm.arena_destroy(&a1)
	stale: api.Validated
	{
		context.allocator = vm.arena_allocator(&a1)
		h, err := api.head(root, keep = &stale)
		testing.expect_value(t, err, "")
		if h.project == nil {return}
		testing.expect_value(t, h.revision, 1)
	}

	// External writer advances project to revision 2 (no previous cache).
	{
		ext_arena: vm.Arena
		defer vm.arena_destroy(&ext_arena)
		context.allocator = vm.arena_allocator(&ext_arena)
		context.temp_allocator = vm.arena_allocator(&ext_arena)
		ext_req := transmute([]byte)string(
			`{"version":1,"expected_revision":1,"commands":[{"op":"note.update","pattern":"lane","id":"n0","sample":"kick","tick":0,"key":60,"velocity":111}]}`,
		)
		resp, ok := api.call(root, "apply", ext_req, "cli")
		testing.expectf(t, ok, "external apply failed: %s", string(resp))
	}

	// Stale apply & undo using stale previous + expected_revision 1 must conflict
	// and never mutate disk or populate committed.
	{
		conflict_arena: vm.Arena
		defer vm.arena_destroy(&conflict_arena)
		context.allocator = vm.arena_allocator(&conflict_arena)
		context.temp_allocator = vm.arena_allocator(&conflict_arena)

		stale_apply := transmute([]byte)string(
			`{"version":1,"expected_revision":1,"commands":[{"op":"note.update","pattern":"lane","id":"n0","sample":"kick","tick":0,"key":60,"velocity":55}]}`,
		)
		c_apply: api.Commit
		resp, ok := api.call(
			root,
			"apply",
			stale_apply,
			"desktop",
			committed = &c_apply,
			previous = &stale,
		)
		testing.expect(t, !ok)
		code, rev := r_error_info(resp)
		testing.expect_value(t, code, "conflict")
		testing.expect_value(t, rev, 2)
		testing.expect(t, c_apply.state.project == nil && len(c_apply.validated.manifest) == 0)

		stale_undo := transmute([]byte)string(`{"expected_revision":1}`)
		c_undo: api.Commit
		uresp, uok := api.call(
			root,
			"undo",
			stale_undo,
			"desktop",
			committed = &c_undo,
			previous = &stale,
		)
		testing.expect(t, !uok)
		ucode, urev := r_error_info(uresp)
		testing.expect_value(t, ucode, "conflict")
		testing.expect_value(t, urev, 2)
		testing.expect(t, c_undo.state.project == nil && len(c_undo.validated.manifest) == 0)

		// External revision 2 edit survives untouched.
		cur, lerr := store.load(root)
		testing.expect_value(t, lerr, "")
		if cur != nil {
			testing.expect_value(t, cur.revision, 2)
			testing.expect_value(t, cur.project.patterns[0].notes[0].velocity, 111)
		}
	}

	// Refresh cache at revision 2 (which has a reuse entry for "lane"), then test
	// malformed on-disk replacements with valid previous cache.
	a2: vm.Arena
	defer vm.arena_destroy(&a2)
	v2: api.Validated
	{
		context.allocator = vm.arena_allocator(&a2)
		h, err := api.head(root, keep = &v2)
		testing.expect_value(t, err, "")
		if h.project == nil {return}
		testing.expect_value(t, h.revision, 2)
	}
	good := string(v2.manifest)
	testing.expect(t, strings.contains(good, `"reuse":[{`))

	Bad_Case :: struct {
		label:   string,
		payload: string,
	}
	bad_cases := make([dynamic]Bad_Case, 0, 8, base_alloc)
	append(&bad_cases, Bad_Case{"empty file", ""})
	append(&bad_cases, Bad_Case{"truncated json", "{"})

	if s, ok := strings.replace(
		good,
		`"tempo_milli":120000`,
		`"tempo_milli":"1200"`,
		1,
		base_alloc,
	); ok {
		testing.expect_value(t, len(s), len(good))
		append(&bad_cases, Bad_Case{"same-len quoted int", s})
	}
	if s, ok := strings.replace(
		good,
		fmt.aprintf(`"schema":%d`, session.SCHEMA),
		fmt.aprintf(`"schema":%d`, session.SCHEMA + 1),
		1,
		base_alloc,
	); ok {
		testing.expect_value(t, len(s), len(good))
		append(&bad_cases, Bad_Case{"same-len bad schema", s})
	}
	if s, ok := strings.replace(good, `"velocity":111`, `"velocity":999`, 1, base_alloc); ok {
		testing.expect_value(t, len(s), len(good))
		append(&bad_cases, Bad_Case{"same-len invalid velocity", s})
	}
	if s, ok := strings.replace(good, `"prefix":0`, `"prefix":99999`, 1, base_alloc); ok {
		append(&bad_cases, Bad_Case{"tampered reuse prefix", s})
	}
	testing.expect_value(t, len(bad_cases), 6)

	for bc in bad_cases {
		test_arena: vm.Arena
		defer vm.arena_destroy(&test_arena)
		context.allocator = vm.arena_allocator(&test_arena)
		context.temp_allocator = vm.arena_allocator(&test_arena)

		testing.expectf(
			t,
			os.write_entire_file(mpath, bc.payload) == nil,
			"%s: write failed",
			bc.label,
		)

		s, lerr := store.load(root, previous = &v2)
		testing.expectf(
			t,
			s == nil && lerr != "",
			"%s: store.load ignored malformed manifest",
			bc.label,
		)

		req := transmute([]byte)string(
			`{"version":1,"expected_revision":2,"commands":[{"op":"project.tempo","tempo_milli":125000}]}`,
		)
		c: api.Commit
		resp, ok := api.call(root, "apply", req, "desktop", committed = &c, previous = &v2)
		testing.expectf(t, !ok, "%s: api.call ignored malformed manifest", bc.label)
		code, _ := r_error_info(resp)
		testing.expectf(t, code == "project", "%s: expected project error, got %q", bc.label, code)
		testing.expectf(t, c.state.project == nil, "%s: committed populated on error", bc.label)
	}
}

@(test)
retention_linear_chain_independent_arenas_undo_redo :: proc(t: ^testing.T) {
	base: vm.Arena
	defer vm.arena_destroy(&base)
	base_alloc := vm.arena_allocator(&base)
	context.allocator = base_alloc

	tmp, mk_err := os.mkdir_temp("", "sig-retain-chain-*", base_alloc)
	testing.expect(t, mk_err == nil)
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/chain.sigproj", tmp)
	r_seed_rich_project(t, root, 80)

	// Arena 0: initial head with retained validated snapshot.
	cur_arena := new(vm.Arena, base_alloc)
	defer if cur_arena != nil {vm.arena_destroy(cur_arena)}
	cur_valid: api.Validated
	cur_ptrs: []rawptr
	cur_rev: int
	{
		context.allocator = vm.arena_allocator(cur_arena)
		context.temp_allocator = vm.arena_allocator(cur_arena)
		h, err := api.head(root, keep = &cur_valid)
		testing.expect_value(t, err, "")
		if h.project == nil {return}
		cur_rev = h.revision
		cur_ptrs = r_collect_validated_ptrs(&cur_valid, base_alloc)
	}

	// Step helper: run one api.call in a brand-new arena using cur_valid, verify
	// zero pointer aliasing, destroy the previous arena immediately, and swap.
	step_call :: proc(
		t: ^testing.T,
		base_alloc: mem.Allocator,
		root, method, req_str, origin_tag: string,
		cur_arena: ^^vm.Arena,
		cur_valid: ^api.Validated,
		cur_ptrs: ^[]rawptr,
		label: string,
	) -> (
		commit: api.Commit,
		ok: bool,
	) {
		next_arena := new(vm.Arena, base_alloc)
		next_alloc := vm.arena_allocator(next_arena)
		{
			context.allocator = next_alloc
			context.temp_allocator = next_alloc
			origin := strings.clone(origin_tag)
			resp: []byte
			resp, ok = api.call(
				root,
				method,
				transmute([]byte)req_str,
				origin,
				committed = &commit,
				previous = cur_valid,
			)
			testing.expectf(t, ok, "%s: %s failed: %s", label, method, string(resp))
			if !ok || commit.state.project == nil {
				vm.arena_destroy(next_arena)
				return {}, false
			}
		}
		next_ptrs := r_collect_validated_ptrs(&commit.validated, base_alloc)
		proj_ptrs := make([dynamic]rawptr, 0, 256, base_alloc)
		r_add_str(&proj_ptrs, commit.state.origin)
		r_collect_project_ptrs(&proj_ptrs, commit.state.project)
		r_expect_disjoint_ptrs(t, cur_ptrs^, next_ptrs, label)
		r_expect_disjoint_ptrs(t, cur_ptrs^, proj_ptrs[:], label)

		// Destroy previous arena immediately before any further reads.
		vm.arena_destroy(cur_arena^)
		cur_arena^ = next_arena
		cur_valid^ = commit.validated
		cur_ptrs^ = next_ptrs
		return commit, true
	}

	// 20 sequential edits (> MAX_HISTORY=16), exercising growth, reuse chaining, and eviction.
	STEPS :: 20
	Edit_Log :: struct {
		idx, tick, key, prev_vel, new_vel, prev_dur, new_dur: int,
		sample, id:                                           string,
	}
	log: [STEPS]Edit_Log
	for step in 0 ..< STEPS {
		idx := [4]int{0, 25 + step % 10, 79, 50 + step % 10}[step % 4]
		pat := cur_valid.disk.project.patterns[0]
		n := pat.notes[idx]
		new_vel := 65 + (step * 3) % 55
		new_dur := 150 + step * 10
		log[step] = {
			idx      = idx,
			tick     = n.tick,
			key      = n.key,
			prev_vel = n.velocity,
			new_vel  = new_vel,
			prev_dur = n.duration,
			new_dur  = new_dur,
			sample   = strings.clone(n.sample, base_alloc),
			id       = strings.clone(n.id, base_alloc),
		}
		req := fmt.aprint(
			`{"version":1,"expected_revision":`,
			cur_rev,
			`,"request_id":"ch_`,
			step,
			`","commands":[{"op":"note.update","pattern":"lane","id":"`,
			log[step].id,
			`","sample":"`,
			log[step].sample,
			`","tick":`,
			log[step].tick,
			`,"key":`,
			log[step].key,
			`,"velocity":`,
			new_vel,
			`,"duration":`,
			new_dur,
			`}]}`,
			sep = "",
			allocator = base_alloc,
		)
		c, ok := step_call(
			t,
			base_alloc,
			root,
			"apply",
			req,
			fmt.aprintf("step_%d", step, allocator = base_alloc),
			&cur_arena,
			&cur_valid,
			&cur_ptrs,
			fmt.aprintf("chain apply %d", step, allocator = base_alloc),
		)
		if !ok {return}
		cur_rev = c.state.revision
		testing.expect_value(t, cur_rev, 2 + step)
		testing.expect_value(t, c.state.undo_depth, min(2 + step, session.MAX_HISTORY))
		testing.expect_value(t, c.state.redo_depth, 0)
		// Read from surviving arena after old arena was destroyed.
		got := c.state.project.patterns[0].notes[idx]
		testing.expect(t, got.velocity == new_vel && got.duration == new_dur)
		if step == 0 || step == 7 || step == 15 || step == STEPS - 1 {
			r_assert_warm_matches_cold(
				t,
				root,
				&cur_valid,
				fmt.aprintf("chain checkpoint %d", step, allocator = base_alloc),
			)
		}
	}

	// Undo 8 steps in independent arenas, destroying old arena at each step.
	for u in 0 ..< 8 {
		step := STEPS - 1 - u
		req := fmt.aprint(`{"expected_revision":`, cur_rev, `}`, sep = "", allocator = base_alloc)
		c, ok := step_call(
			t,
			base_alloc,
			root,
			"undo",
			req,
			fmt.aprintf("undo_%d", u, allocator = base_alloc),
			&cur_arena,
			&cur_valid,
			&cur_ptrs,
			fmt.aprintf("chain undo %d", u, allocator = base_alloc),
		)
		if !ok {return}
		cur_rev = c.state.revision
		testing.expect_value(t, c.state.undo_depth, session.MAX_HISTORY - 1 - u)
		testing.expect_value(t, c.state.redo_depth, u + 1)
		got := c.state.project.patterns[0].notes[log[step].idx]
		testing.expect(t, got.velocity == log[step].prev_vel && got.duration == log[step].prev_dur)
	}
	r_assert_warm_matches_cold(t, root, &cur_valid, "chain midpoint undo=8 redo=8")

	// Redo 8 steps back to tip, each in an independent arena.
	for r in 0 ..< 8 {
		step := STEPS - 8 + r
		req := fmt.aprint(`{"expected_revision":`, cur_rev, `}`, sep = "", allocator = base_alloc)
		c, ok := step_call(
			t,
			base_alloc,
			root,
			"redo",
			req,
			fmt.aprintf("redo_%d", r, allocator = base_alloc),
			&cur_arena,
			&cur_valid,
			&cur_ptrs,
			fmt.aprintf("chain redo %d", r, allocator = base_alloc),
		)
		if !ok {return}
		cur_rev = c.state.revision
		testing.expect_value(t, c.state.undo_depth, 8 + r + 1)
		testing.expect_value(t, c.state.redo_depth, 7 - r)
		got := c.state.project.patterns[0].notes[log[step].idx]
		testing.expect(t, got.velocity == log[step].new_vel && got.duration == log[step].new_dur)
	}
	r_assert_warm_matches_cold(t, root, &cur_valid, "chain restored tip")

	// Undo 2 steps and apply a branching edit: redo stack must clear cleanly.
	for u in 0 ..< 2 {
		req := fmt.aprint(`{"expected_revision":`, cur_rev, `}`, sep = "", allocator = base_alloc)
		c, ok := step_call(
			t,
			base_alloc,
			root,
			"undo",
			req,
			fmt.aprintf("branch_undo_%d", u, allocator = base_alloc),
			&cur_arena,
			&cur_valid,
			&cur_ptrs,
			fmt.aprintf("branch undo %d", u, allocator = base_alloc),
		)
		if !ok {return}
		cur_rev = c.state.revision
	}
	branch_req := fmt.aprint(
		`{"version":1,"expected_revision":`,
		cur_rev,
		`,"request_id":"branch_1","commands":[{"op":"project.tempo","tempo_milli":132000}]}`,
		sep = "",
		allocator = base_alloc,
	)
	bc, bok := step_call(
		t,
		base_alloc,
		root,
		"apply",
		branch_req,
		"branch_edit",
		&cur_arena,
		&cur_valid,
		&cur_ptrs,
		"branch apply",
	)
	if !bok {return}
	testing.expect_value(t, bc.state.project.tempo_milli, 132000)
	testing.expect_value(t, bc.state.undo_depth, session.MAX_HISTORY - 1)
	testing.expect_value(t, bc.state.redo_depth, 0)
	r_assert_warm_matches_cold(t, root, &cur_valid, "chain post-branch")
}

@(test)
manifest_replaced_after_load :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	root, err := os.mkdir_temp("", "sig-late-replace-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	base := session.create("Before")
	if !testing.expect_value(t, store.save(root, &base, true), "") {return}
	dir, why := files.acquire(root)
	if !testing.expect_value(t, why, "") {return}
	defer files.close(dir)
	source, receipt: store.Validated
	draft, loaded := store.load(root, dir, keep = &source)
	if !testing.expect_value(t, loaded, "") {return}
	// A writer ignoring the advisory project lock saved a different song
	// with the very same revision and byte length during a long operation.
	other := session.create("Second")
	if !testing.expect_value(t, store.save(root, &other, dir = dir), "") {return}
	draft.project.name = "Abandoned"
	draft.revision += 1
	issue := store.save(root, draft, dir = dir, keep = &receipt, expected = source.manifest)
	testing.expect_value(t, issue, files.LEAF_CHANGED)
	testing.expect(t, len(receipt.manifest) == 0)
	reopened, again := store.load(root, dir)
	if testing.expect_value(t, again, "") {
		testing.expect(t, reopened.project.name == "Second" && reopened.revision == base.revision)
	}
}
