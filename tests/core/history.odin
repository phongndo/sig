package core_tests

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
h_notes :: proc(prefix: string, n: int) -> []model.Note {
	out := make([]model.Note, n)
	for i in 0 ..< n {
		id := fmt.aprintf("%s%d", prefix, i)
		out[i] = {
			id,
			"kick",
			i % model.BAR,
			48 + i % 24,
			60 + i % 60,
			120 if i % 3 == 0 else 0,
			"",
		}
	}
	return out
}

@(private = "file")
h_pat :: proc(id: string, notes: []model.Note) -> model.Pattern {
	return {id, id, model.BAR, notes, nil}
}

@(private = "file")
h_proj :: proc(pats: ..model.Pattern) -> model.Project {
	tr := make([]model.Track, 1); tr[0] = {"t", "T", 0, 0, false, false, 0, 0}
	sm := make([]model.Sample, 1); sm[0] = {
		id         = "kick",
		name       = "Kick",
		loop_start = 32,
		loop_end   = 512,
	}
	ps := make([]model.Pattern, len(pats)); copy(ps, pats)
	return {
		name = "Test",
		tempo_milli = 120000,
		tracks = tr,
		patterns = ps,
		samples = sm,
		meter = {4, 4},
	}
}

@(private = "file")
h_snap :: proc(p: model.Project, rs: ..store.Reuse) -> store.Disk_Snapshot {
	reuse := make([]store.Reuse, len(rs)); copy(reuse, rs)
	return {p, "", "", reuse}
}

@(private = "file")
h_snaps :: proc(items: ..store.Disk_Snapshot) -> []store.Disk_Snapshot {
	out := make([]store.Disk_Snapshot, len(items)); copy(out, items)
	return out
}

@(private = "file")
h_disk :: proc(
	head: model.Project,
	u: []store.Disk_Snapshot = nil,
	r: []store.Disk_Snapshot = nil,
) -> store.Disk_State {
	return {session.SCHEMA, 0, head, u, r, "", ""}
}

@(private = "file")
h_json :: proc(v: $T) -> string {b, _ := json.marshal(v); return string(b)}

@(private = "file")
h_reuse :: proc(rs: []store.Reuse, pat: string) -> (store.Reuse, bool) {
	for r in rs {if r.pattern == pat {return r, true}}
	return {}, false
}

@(private = "file")
h_pnotes :: proc(p: model.Project, id: string) -> []model.Note {
	return p.patterns[model.index(p.patterns, id)].notes
}

@(private = "file")
h_apply :: proc(t: ^testing.T, s: ^session.State, cmds: ..session.Command) {
	c := make([]session.Command, len(cmds)); copy(c, cmds)
	testing.expect_value(t, session.apply(s, {origin = "e", commands = c}), "")
}

@(private = "file")
reject_no_alloc :: proc(t: ^testing.T, d: ^store.Disk_State, label: string) {
	tr: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tr, context.allocator)
	defer mem.tracking_allocator_destroy(&tr)
	out: ^session.State; err: string
	{context.allocator = mem.tracking_allocator(&tr); out, err = store.expand(d)}
	testing.expectf(t, out == nil && err != "", "%s: expected error", label)
	testing.expectf(
		t,
		tr.total_allocation_count == 0,
		"%s: allocs=%d",
		label,
		tr.total_allocation_count,
	)
}

@(test)
history_codec_roundtrip_and_thresholds :: proc(t: ^testing.T) {
	a: vm.Arena; defer vm.arena_destroy(&a); context.allocator = vm.arena_allocator(&a)

	// Blank state roundtrip.
	blank := session.create("Blank")
	bd := store.compress(&blank)
	bo, berr := store.expand(&bd)
	testing.expect_value(t, berr, "")
	if bo != nil {testing.expect_value(t, h_json(blank), h_json(bo^))}

	// Thresholds: 31 (no reuse), 32 (reuse), split 16+16 (reuse) vs 15+16 (no reuse),
	// pure suffix 0+32 (reuse), plus deleted pattern reused between older undo snapshots.
	p0 := h_proj(
		h_pat("p31", h_notes("a", 31)),
		h_pat("p32", h_notes("b", 32)),
		h_pat("split32", h_notes("c", 33)),
		h_pat("split31", h_notes("d", 32)),
		h_pat("suf32", h_notes("e", 33)),
		h_pat("gone", h_notes("g", 40)),
	)
	s := session.State{session.SCHEMA, 1, p0, nil, nil, "init", ""}
	testing.expect_value(t, session.validate(&s), "")
	h_apply(
		t,
		&s,
		session.Note_Duration{"split32", "c16", 240},
		session.Note_Duration{"split31", "d15", 240},
		session.Note_Update{"suf32", "e0", "kick", 0, 77, 100, 0},
		session.Note_Duration{"gone", "g5", 180},
	)
	h_apply(t, &s, session.Pattern_Remove{"gone"}, session.Note_Duration{"p32", "b1", 300})
	h_apply(t, &s, session.Note_Update{"split32", "c0", "kick", 0, 70, 99, 0})
	testing.expect_value(t, session.travel(&s, false, nil, "u1"), "")
	testing.expect(t, len(s.undo) == 2 && len(s.redo) == 1)

	// Reorder head patterns to prove stable-ID matching across index changes.
	s.project.patterns[0], s.project.patterns[4] = s.project.patterns[4], s.project.patterns[0]
	testing.expect_value(t, session.validate(&s), "")

	before := h_json(s)
	disk := store.compress(&s)
	testing.expect_value(t, before, h_json(s)) // compress never mutates input

	_, u1_gone := h_reuse(disk.undo[1].reuse, "gone")
	_, u1_p31 := h_reuse(disk.undo[1].reuse, "p31")
	u1_s32, ok_u1s := h_reuse(disk.undo[1].reuse, "split32")
	testing.expect(t, !u1_gone && !u1_p31 && ok_u1s && u1_s32.prefix + u1_s32.suffix == 33)

	// undo[0] vs undo[1]: 31 vs 32 boundaries and chained reuse of deleted "gone".
	u0_checks := []struct {
		pat:      string,
		ok:       bool,
		pre, suf: int,
	} {
		{"p31", false, 0, 0},
		{"p32", true, 32, 0},
		{"split32", true, 16, 16},
		{"split31", false, 0, 0},
		{"suf32", true, 0, 32},
		{"gone", true, 5, 34},
	}
	for c in u0_checks {
		r, ok := h_reuse(disk.undo[0].reuse, c.pat)
		match := ok == c.ok && (!c.ok || (r.prefix == c.pre && r.suffix == c.suf))
		testing.expectf(t, match, "%s: %v %v", c.pat, ok, r)
	}
	r0_s32, ok_r0 := h_reuse(disk.redo[0].reuse, "split32")
	testing.expect(t, ok_r0 && r0_s32.prefix == 0 && r0_s32.suffix == 32)

	exp, err := store.expand(&disk)
	testing.expect_value(t, err, "")
	if exp == nil {return}
	testing.expect_value(t, session.validate(exp), "")
	testing.expect_value(t, before, h_json(exp^))
	testing.expect_value(t, h_json(disk), h_json(store.compress(exp)))

	// Reconstructed pattern slices must not alias head, input, or sibling snapshots.
	hn, u1n := h_pnotes(exp.project, "split32"), h_pnotes(exp.undo[1].project, "split32")
	u0n, r0n := h_pnotes(exp.undo[0].project, "split32"), h_pnotes(exp.redo[0].project, "split32")
	testing.expect(t, raw_data(u1n) != raw_data(hn) && raw_data(u1n) != raw_data(u0n))
	testing.expect(t, raw_data(u0n) != raw_data(hn) && raw_data(r0n) != raw_data(hn))
	orig_u0, orig_h := u0n[0].velocity, hn[0].velocity
	u1n[0].velocity, r0n[0].velocity = 1, 2
	testing.expect(t, u0n[0].velocity == orig_u0 && hn[0].velocity == orig_h)
	testing.expect_value(t, before, h_json(s))
}

@(test)
history_codec_invalid_and_amplification :: proc(t: ^testing.T) {
	a: vm.Arena; defer vm.arena_destroy(&a); context.allocator = vm.arena_allocator(&a)

	notes := h_notes("n", 64)
	head := h_proj(h_pat("p", notes), h_pat("q", notes))
	ep, epq := h_proj(h_pat("p", nil)), h_proj(h_pat("p", nil), h_pat("q", nil))
	dup := h_proj(h_pat("p", notes), h_pat("p", notes))
	huge_r := make([]store.Reuse, 4096); for &r in huge_r {r = {"p", 1, 0}}

	full := make([]model.Note, model.MAX_NOTES)
	one, chunk := make([]model.Note, 1), make([]model.Note, 1000)
	half := model.MAX_NOTES / 2
	h_full := h_proj(h_pat("p", full))
	c_snap := h_snap(ep, {"p", model.MAX_NOTES, 0})
	over_h := make([]store.Disk_Snapshot, session.MAX_HISTORY + 1); for &sn in over_h {sn = c_snap}
	huge_h := make([]store.Disk_Snapshot, 4096); for &sn in huge_h {sn = c_snap}
	m_head := h_proj(h_pat("p1", full[:half]), h_pat("p2", full[:half]))
	m_snap := h_snap(h_proj(h_pat("p1", nil), h_pat("p2", one)), {"p1", half, 0}, {"p2", half, 0})
	ch_u := h_snaps(
		h_snap(h_proj(h_pat("p", chunk)), {"p", model.MAX_NOTES - 768, 0}),
		h_snap(h_proj(h_pat("p", chunk)), {"p", model.MAX_NOTES - 1768, 0}),
		h_snap(h_proj(h_pat("p", chunk)), {"p", model.MAX_NOTES - 2768, 0}),
	)
	raw_over := h_proj(h_pat("p", make([]model.Note, model.MAX_NOTES + 1)))
	pat_over := model.Project {
		name        = "T",
		tempo_milli = 120000,
		patterns    = make([]model.Pattern, model.MAX_ITEMS + 1),
		meter       = {4, 4},
	}
	miss_mid := h_snaps(h_snap(ep, {"p", 10, 0}), h_snap(h_proj()))
	s_over := h_snaps(h_snap(h_proj(h_pat("p", one)), {"p", model.MAX_NOTES, 0}))

	reject_no_alloc(t, nil, "nil state")
	cases := []struct {
		label: string,
		disk:  store.Disk_State,
	} {
		{"empty reuse pattern", h_disk(head, h_snaps(h_snap(ep, {"", 10, 0})))},
		{"missing in snap", h_disk(head, h_snaps(h_snap(h_proj(h_pat("x", nil)), {"p", 10, 0})))},
		{"missing intermediate ref", h_disk(head, miss_mid)},
		{"duplicate reuse", h_disk(head, h_snaps(h_snap(epq, {"p", 10, 0}, {"p", 0, 10})))},
		{"dup pattern head", h_disk(dup)},
		{"dup pattern snap", h_disk(head, h_snaps(h_snap(dup)))},
		{"huge reuse slice", h_disk(head, h_snaps({ep, "", "", huge_r}))},
		{"single >MAX_NOTES", h_disk(h_full, s_over)},
		{"multi >MAX_NOTES", h_disk(m_head, h_snaps(m_snap))},
		{"chained >MAX_NOTES", h_disk(h_proj(h_pat("p", full[:model.MAX_NOTES - 2768])), ch_u)},
		{"undo >MAX_HISTORY", h_disk(h_full, over_h)},
		{"redo >MAX_HISTORY", h_disk(h_full, nil, over_h)},
		{"undo+redo >MAX_HISTORY", h_disk(h_full, over_h[:9], over_h[:8])},
		{"huge undo O(1)", h_disk(h_full, huge_h)},
		{"raw head >MAX_NOTES", h_disk(raw_over)},
		{"raw snap >MAX_NOTES", h_disk(h_proj(), h_snaps(h_snap(raw_over)))},
		{"patterns >MAX_ITEMS", h_disk(pat_over)},
	}
	for &tc in cases {reject_no_alloc(t, &tc.disk, tc.label)}

	bad := [][2]int {
		{-1, 10},
		{10, -1},
		{0, 0},
		{65, 0},
		{0, 65},
		{40, 40},
		{max(int), 1},
		{1, max(int)},
		{max(int), max(int)},
		{min(int), 1},
	}
	for r in bad {
		sn := h_snaps(h_snap(ep, {"p", r[0], r[1]}))
		du, dr := h_disk(head, sn), h_disk(head, nil, sn)
		reject_no_alloc(t, &du, fmt.aprintf("undo %v", r))
		reject_no_alloc(t, &dr, fmt.aprintf("redo %v", r))
	}
}

@(test)
history_store_roundtrip_10k_16 :: proc(t: ^testing.T) {
	a: vm.Arena; defer vm.arena_destroy(&a); context.allocator = vm.arena_allocator(&a)

	tmp, mk_err := os.mkdir_temp("", "sig-hist-*", context.allocator)
	testing.expect(t, mk_err == nil)
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/dense.sigproj", tmp)
	mpath := fmt.aprintf("%s/project.json", root)
	testing.expect_value(t, store.create(root, "Dense"), "")

	pat := model.Pattern{"lane", "Lane", 16 * model.BAR, h_notes("n", 10000), nil}
	s := session.State{session.SCHEMA, 1, h_proj(pat), nil, nil, "seed", ""}
	Edit :: struct {
		idx, prev_vel, new_vel, prev_dur, new_dur: int,
	}
	edits: [session.MAX_HISTORY]Edit
	for step in 0 ..< session.MAX_HISTORY {
		idx := [4]int{0, 4999 + step, 9999, 2500 + step}[step % 4]
		cur := s.project.patterns[0].notes[idx]
		vel, dur := 70 + step, 180 + step * 15
		edits[step] = {idx, cur.velocity, vel, cur.duration, dur}
		h_apply(t, &s, session.Note_Update{"lane", cur.id, "kick", cur.tick, cur.key, vel, dur})
	}
	testing.expect_value(t, len(s.undo), session.MAX_HISTORY)

	// Persist at depth 16, verify compact history, and reload.
	testing.expect_value(t, store.save(root, &s), "")
	testing.expect_value(t, len(s.undo), session.MAX_HISTORY)
	raw, io_err := os.read_entire_file(mpath, context.allocator)
	testing.expect(t, io_err == nil && store.manifest(raw) && len(raw) < 2 << 20)

	reloaded, err := store.load(root)
	testing.expect_value(t, err, "")
	if reloaded == nil {return}
	testing.expect(
		t,
		reloaded.schema == session.SCHEMA && len(reloaded.undo) == 16 && len(reloaded.redo) == 0,
	)

	// Undo 8 steps to midpoint, checking each restores the exact prior note values.
	for step := session.MAX_HISTORY - 1; step >= 8; step -= 1 {
		testing.expect_value(t, session.travel(reloaded, false, nil, "u"), "")
		n := reloaded.project.patterns[0].notes[edits[step].idx]
		testing.expect(t, n.velocity == edits[step].prev_vel && n.duration == edits[step].prev_dur)
	}
	// Save & reload at midpoint (8 undo + 8 redo).
	testing.expect_value(t, store.save(root, reloaded), "")
	mid, mid_err := store.load(root)
	testing.expect_value(t, mid_err, "")
	if mid == nil {return}
	testing.expect(t, len(mid.undo) == 8 && len(mid.redo) == 8)

	// Undo remaining 8 steps to initial state, then redo all 16 back to tip.
	for step := 7; step >= 0; step -= 1 {
		testing.expect_value(t, session.travel(mid, false, nil, "u"), "")
		n := mid.project.patterns[0].notes[edits[step].idx]
		testing.expect(t, n.velocity == edits[step].prev_vel && n.duration == edits[step].prev_dur)
	}
	for step in 0 ..< session.MAX_HISTORY {
		testing.expect_value(t, session.travel(mid, true, nil, "r"), "")
		n := mid.project.patterns[0].notes[edits[step].idx]
		testing.expect(t, n.velocity == edits[step].new_vel && n.duration == edits[step].new_dur)
	}
	testing.expect(
		t,
		len(mid.undo) == 16 && len(mid.redo) == 0 && len(mid.project.patterns[0].notes) == 10000,
	)

	// Tampered persisted reuse entries must be rejected by store.load.
	saved := string(raw)
	testing.expect(t, strings.contains(saved, `"reuse":[{`))
	tampers := [][2]string {
		{`"prefix":0`, `"prefix":99999`},
		{`"prefix":0`, `"prefix":-1`},
		{`"pattern":"lane"`, `"pattern":"missing"`},
		{`"reuse":[{`, `"reuse":[{"pattern":"lane","prefix":1,"suffix":0},{`},
	}
	for tc in tampers {
		tampered, ok := strings.replace(saved, tc[0], tc[1], 1)
		testing.expectf(t, ok, "expected %q in saved manifest", tc[0])
		testing.expect(t, os.write_entire_file(mpath, tampered) == nil)
		_, load_err := store.load(root)
		testing.expectf(t, load_err != "", "tampered (%s -> %s) loaded", tc[0], tc[1])
	}
}

@(test)
history_trim_both_stacks_keeps_receipt :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	tmp, err := os.mkdir_temp("", "sig-history-trim-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/trim.sigproj", tmp)
	if !testing.expect_value(t, store.create(root, "Trim"), "") {return}
	head := h_proj(h_pat("lane", h_notes("n", 48)))
	// Force a wire-budget retry without building a multi-megabyte fixture.
	// Neither deliberately unrepresentable oldest snapshot may survive.
	too_large := head
	too_large.tempo_milli = session.MAX_REVISION + 1
	before, after := head, head
	before.tempo_milli, after.tempo_milli = 119000, 121000
	before.meter, after.meter = {7, 8}, {3, 4}
	for keep in ([2]bool{false, true}) {
		s := session.State {
			schema   = session.SCHEMA,
			revision = 6,
			project  = head,
			origin   = "seed",
			undo     = []session.Snapshot{{too_large, "old", ""}, {before, "left", ""}},
			redo     = []session.Snapshot{{too_large, "old", ""}, {after, "right", ""}},
		}
		v: store.Validated
		if !testing.expect_value(t, store.save(root, &s, keep = &v if keep else nil), "") {return}
		testing.expect(t, len(s.undo) == 1 && len(s.redo) == 1)
		if keep {
			testing.expect_value(t, h_json(v.disk), h_json(store.compress(&s)))
			testing.expect_value(t, string(v.manifest), h_json(v.disk))
		}
		loaded, why := store.load(root, previous = &v if keep else nil)
		if !testing.expect(t, why == "" && loaded != nil) {return}
		testing.expect_value(t, h_json(loaded^), h_json(s))
		testing.expect_value(t, session.travel(loaded, false, nil, "undo"), "")
		testing.expect_value(t, loaded.project.tempo_milli, 119000)
		testing.expect_value(t, loaded.project.meter, before.meter)
		for _ in 0 ..< 2 {testing.expect_value(t, session.travel(loaded, true, nil, "redo"), "")}
		testing.expect_value(t, loaded.project.tempo_milli, 121000)
		testing.expect_value(t, loaded.project.meter, after.meter)
	}
}
