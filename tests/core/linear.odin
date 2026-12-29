package core_tests

import "../../src/api"
import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "../../src/store"
import le "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"

@(private = "file")
linear_take :: proc(
	t: ^testing.T,
	tmp: string,
	period := 4417,
	rate := 44100,
) -> (
	string,
	[]byte,
) {
	frames :: 4417
	raw := make([]byte, 44 + frames * 4)
	h := audio.header(rate, 2, frames)
	copy(raw, h[:])
	for i in 0 ..< frames {
		le.unchecked_put_u16le(raw[44 + 4 * i:], u16(1000 + i % period))
		le.unchecked_put_u16le(raw[46 + 4 * i:], u16(-600 - 2 * (i % period)))
	}
	src := fmt.aprintf("%s/Take.wav", tmp)
	root := fmt.aprintf("%s/Take.sigproj", tmp)
	testing.expect_value(t, files.publish(src, raw), "")
	testing.expect_value(t, api.reference(src, root, 127125), "")
	return root, raw
}

@(private = "file")
linear_apply :: proc(t: ^testing.T, root, edits: string, valid := true, method := "apply") {
	req := fmt.aprintf("%s%s%s", `{"version":1,"commands":[`, edits, "]}")
	out, ok := api.call(root, method, transmute([]byte)req, "cli")
	testing.expectf(t, ok == valid, "%s: %s", req, string(out))
}

@(private = "file")
linear_mix :: proc(t: ^testing.T, p: ^model.Project, root: string, rate, block: int) -> [][2]f32 {
	plan, err := audio.compile(p, root, rate)
	if !testing.expect_value(t, err, "") {return nil}
	out := make([][2]f32, plan.frames)
	check := make([][2]f32, min(plan.frames, 4096))
	at := (plan.frames - len(check)) / 2
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		cursor: audio.Cursor
		for start := 0; start < len(out); start += block {
			audio.process(plan, &cursor, out[start:min(start + block, len(out))], false)
		}
		audio.seek(plan, &cursor, at)
		levels: audio.Levels
		audio.process_metered(plan, &cursor, check, false, &levels)
	}
	testing.expect(t, slice.equal(out[at:at + len(check)], check))
	return out
}

@(test)
linear_split_and_trim :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	tmp, err := os.mkdir_temp("", "sig-cut-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	root, raw := linear_take(t, tmp)
	before, _ := store.load(root)
	split :: `{"op":"clip.split","id":"reference","right_id":"main","frame":1},
	{"op":"clip.split","id":"main","right_id":"tail","frame":2113},
	{"op":"clip.split","id":"tail","right_id":"last","frame":4416}`
	linear_apply(t, root, split, true, "validate")
	linear_apply(t, root, split)
	after, why := store.load(root)
	if !testing.expect_value(t, why, "") {return}
	testing.expect(
		t,
		after.revision == 2 && len(after.undo) == 1 && len(after.project.audio_clips) == 4,
	)
	testing.expect(
		t,
		len(after.project.patterns) == 1 && len(after.project.patterns[0].notes) == 1,
	)
	for rate in ([4]int{8000, 44100, 48000, 192000}) {
		full := linear_mix(t, &before.project, root, rate, 8192)
		cut := linear_mix(t, &after.project, root, rate, 37)
		testing.expectf(t, slice.equal(full, cut), "split changed PCM at %d Hz", rate)
	}
	_, undone := api.call(root, "undo", transmute([]byte)string("{}"), "cli")
	restored, _ := store.load(root)
	testing.expect(
		t,
		undone && len(restored.project.audio_clips) == 0 && len(restored.project.clips) == 1,
	)
	_, redone := api.call(root, "redo", transmute([]byte)string("{}"), "cli")
	again, _ := store.load(root)
	testing.expect(t, redone && slice.equal(again.project.audio_clips, after.project.audio_clips))
	linear_apply(
		t,
		root,
		`{"op":"clip.remove","id":"reference"},{"op":"clip.remove","id":"last"},
	{"op":"clip.remove","id":"tail"},{"op":"clip.trim","id":"main","start_frame":103,"end_frame":4210},
	{"op":"clip.move","id":"main","track":"reference","tick":0}`,
	)
	trimmed, _ := store.load(root)
	full := linear_mix(t, &before.project, root, 44100, 1024)
	window := linear_mix(t, &trimmed.project, root, 44100, 17)
	testing.expect(t, slice.equal(full[103:4210], window))
	linear_apply(t, root, `{"op":"clip.fade","id":"main","fade_in":512,"fade_out":511}`)
	faded, _ := store.load(root)
	out := linear_mix(t, &faded.project, root, 44100, 64)
	if !testing.expect_value(t, len(out), 4107) {return}
	testing.expect(t, out[0] == [2]f32{} && out[len(out) - 1] == [2]f32{})
	testing.expect(t, out[256] == full[103 + 256] * 0.5 && out[512] == full[103 + 512])
	linear_apply(
		t,
		root,
		`{"op":"clip.split","id":"main","right_id":"b","frame":158},
	{"op":"clip.split","id":"b","right_id":"c","frame":4123}`,
	)
	partial, _ := store.load(root)
	for rate in ([2]int{44100, 48000}) {
		testing.expect(
			t,
			slice.equal(
				linear_mix(t, &partial.project, root, rate, 1),
				linear_mix(t, &faded.project, root, rate, 128),
			),
		)
	}
	linear_apply(t, root, `{"op":"arrangement.repeat","start_tick":0,"end_tick":480,"copies":1}`)
	repeated, _ := store.load(root)
	twice := linear_mix(t, &repeated.project, root, 48000, 51)
	second := model.frame(480, repeated.project.tempo_milli, 48000)
	testing.expect(t, slice.equal(twice[second:], linear_mix(t, &faded.project, root, 48000, 46)))
	asset, _ := files.read(fmt.aprintf("%s/assets/reference.wav", root), len(raw))
	source, _ := files.read(fmt.aprintf("%s/Take.wav", tmp), len(raw))
	testing.expect(t, slice.equal(asset, raw) && slice.equal(source, raw))
}

@(test)
linear_frame_alignment :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	tmp, err := os.mkdir_temp("", "sig-align-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	root, _ := linear_take(t, tmp)
	// The source uses 44.1 kHz at 127.125 BPM. The first frame lies
	// between grid ticks. Verify phase across splits, seeks and block sizes.
	align :: `{"op":"clip.align","id":"reference","frame":13}`
	linear_apply(t, root, align, true, "validate")
	before, _ := store.load(root)
	testing.expect_value(t, before.revision, 1)
	linear_apply(t, root, align)
	placed, why := store.load(root)
	if !testing.expect_value(t, why, "") {return}
	p := &placed.project
	source := linear_mix(t, &before.project, root, 44100, 47)
	take := linear_mix(t, p, root, 44100, 128)
	if !testing.expect_value(t, len(take), len(source) + 13) {return}
	for x in take[:13] {testing.expect_value(t, x, [2]f32{})}
	testing.expect(t, slice.equal(take[13:], source))
	linear_apply(t, root, `{"op":"clip.split","id":"reference","right_id":"end","frame":1397}`)
	split, issue := store.load(root)
	if !testing.expect_value(t, issue, "") {return}
	for rate in ([4]int{8000, 44100, 48000, 192000}) {
		full := linear_mix(t, p, root, rate, 8192)
		cut := linear_mix(t, &split.project, root, rate, 31)
		testing.expectf(t, slice.equal(full, cut), "aligned split changed PCM at %d Hz", rate)
	}

	// A trimmed region can use a preceding anchor in the same file.
	linear_apply(
		t,
		root,
		`{"op":"clip.remove","id":"reference"},
		{"op":"clip.fade","id":"end","fade_in":0,"fade_out":35},
		{"op":"clip.align","id":"end","frame":3}`,
	)
	last, final_err := store.load(root)
	if !testing.expect_value(t, final_err, "") {return}
	remaining := linear_mix(t, &last.project, root, 44100, 19)
	if !testing.expect_value(t, len(remaining), 3 + len(source) - 1397) {return}
	testing.expect(t, slice.equal(remaining[3:len(remaining) - 35], source[1397:len(source) - 35]))
	testing.expect_value(t, remaining[len(remaining) - 1], [2]f32{})
}

@(test)
linear_retrack :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	tmp, err := os.mkdir_temp("", "sig-retrack-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	root, _ := linear_take(t, tmp)
	linear_apply(
		t,
		root,
		`{"op":"track.create","id":"dest","name":"Second"},
		{"op":"clip.align","id":"reference","frame":13},
		{"op":"clip.fade","id":"reference","fade_in":380,"fade_out":50}`,
	)
	full, _ := store.load(root)
	linear_apply(t, root, `{"op":"clip.split","id":"reference","right_id":"tail","frame":117}`)
	before, _ := store.load(root)
	linear_apply(t, root, `{"op":"clip.retrack","id":"tail","track":"dest"}`)
	after, why := store.load(root)
	if !testing.expect_value(t, why, "") {return}
	tail := before.project.clips[1]
	tail.track = "dest"
	testing.expect_value(t, after.project.clips[1], tail)
	testing.expect(t, slice.equal(before.project.audio_clips, after.project.audio_clips))
	for rate in ([3]int{44100, 48000, 96000}) {
		original := linear_mix(t, &full.project, root, rate, 512)
		placed := linear_mix(t, &after.project, root, rate, 17)
		testing.expectf(
			t,
			slice.equal(original, placed),
			"track change shifted audio at %d Hz",
			rate,
		)
	}
	_, ok := api.call(root, "undo", transmute([]byte)string("{}"), "cli")
	restored, _ := store.load(root)
	testing.expect(t, ok && slice.equal(before.project.clips, restored.project.clips))
	testing.expect(t, slice.equal(before.project.audio_clips, restored.project.audio_clips))
	// A move to the very same displayed tick still requests a hard snap.
	linear_apply(t, root, `{"op":"clip.move","id":"reference","track":"dest","tick":0}`)
	moved, _ := store.load(root)
	a, _ := model.audio_clip(&moved.project, "reference")
	testing.expect(t, a.origin_frame == a.start_frame && a.origin_tick == 0)
}

@(test)
linear_guards :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	tmp, err := os.mkdir_temp("", "sig-edit-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	root, _ := linear_take(t, tmp)
	linear_apply(
		t,
		root,
		`{"op":"clip.duplicate","source":"reference","id":"untouched","linked":true,"tick":200},
	{"op":"clip.trim","id":"reference","start_frame":97,"end_frame":98},
	{"op":"clip.duplicate","source":"reference","id":"independent","tick":21}`,
	)
	s, why := store.load(root)
	if !testing.expect_value(t, why, "") {return}
	if !testing.expect(t, len(s.project.audio_clips) == 2) {return}
	testing.expect(t, s.project.audio_clips[0].id == "independent" && len(s.project.patterns) == 2)
	testing.expect_value(t, model.clip_length(&s.project, s.project.clips[0], 204), 1)
	_, edited := model.audio_clip(&s.project, "untouched")
	testing.expect(t, !edited)
	_, score_err := api.score_bytes(&s.project, s.revision, "reference", "", true)
	testing.expect(t, score_err != "")
	_, ok := api.call(
		root,
		"midi_export",
		transmute([]byte)string(`{"output":"take.mid"}`),
		"desktop",
	)
	testing.expect(t, !ok)
	path := fmt.aprintf("%s/project.json", root)
	before, _ := files.read(path, 1 << 20)
	for bad in ([]string{`{"op":"clip.split","id":"reference","right_id":"bad","frame":98}`, `{"op":"clip.split","id":"untouched","right_id":"reference","frame":100}`, `{"op":"clip.trim","id":"reference","start_frame":10,"end_frame":10}`, `{"op":"clip.trim","id":"reference","start_frame":-1,"end_frame":30}`, `{"op":"clip.trim","id":"reference","start_frame":0,"end_frame":4418}`, `{"op":"clip.fade","id":"reference","fade_in":1,"fade_out":1}`, `{"op":"clip.fade","id":"reference","fade_in":-1,"fade_out":0}`, `{"op":"clip.resize","id":"reference","length":64}`, `{"op":"pattern.resize","id":"reference","length":64}`, `{"op":"pattern.remove","id":"reference"}`, `{"op":"note.remove","pattern":"reference","id":"reference"}`, `{"op":"pattern.create","id":"empty","name":"Empty","bars":1},{"op":"clip.assign","id":"reference","pattern":"empty"}`, `{"op":"note.update","pattern":"reference","id":"reference","sample":"reference","tick":0,"key":62,"velocity":127}`, `{"op":"note.duration","pattern":"reference","id":"reference","duration":5}`, `{"op":"clip.move","id":"reference","tick":1000000000,"track":"reference"}`, `{"op":"note.insert","pattern":"reference","id":"n","sample":"reference","tick":1,"key":64,"velocity":22}`}) {linear_apply(t, root, bad, false)}
	after, _ := files.read(path, 1 << 20)
	testing.expect(t, slice.equal(before, after))
	s.project.audio_clips[0].start_frame = -1
	data, _ := store.encode(store.compress(s))
	testing.expect(t, os.write_entire_file(path, data) == nil)
	_, malformed := store.load(root)
	testing.expect(t, malformed != "")
}

@(test)
linear_placement_history_and_templates :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	tmp, err := os.mkdir_temp("", "sig-place-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	root, raw := linear_take(t, tmp)
	original, _ := store.load(root)
	source := linear_mix(t, &original.project, root, 44100, 256)

	// The sub-tick trim has no visible tick displacement. Explicitly
	// moving it to zero must still remove the one-frame lead-in.
	linear_apply(
		t,
		root,
		`{"op":"clip.trim","id":"reference","start_frame":1,"end_frame":4011},
	{"op":"clip.move","id":"reference","track":"reference","tick":0}`,
	)
	at_zero, _ := store.load(root)
	testing.expect(t, slice.equal(linear_mix(t, &at_zero.project, root, 44100, 8), source[1:4011]))
	linear_apply(
		t,
		root,
		`{"op":"clip.trim","id":"reference","start_frame":407,"end_frame":4011},
	{"op":"clip.move","id":"reference","track":"reference","tick":127}`,
	)
	moved, _ := store.load(root)
	start := model.frame(127, 127125, 44100)
	pcm := linear_mix(t, &moved.project, root, 44100, 16)
	testing.expect(t, slice.equal(pcm[start:], source[407:4011]))
	_, undone := api.call(root, "undo", transmute([]byte)string("{}"), "cli")
	reverted, _ := store.load(root)
	testing.expect(
		t,
		undone && slice.equal(reverted.project.audio_clips, at_zero.project.audio_clips),
	)
	_, redone := api.call(root, "redo", transmute([]byte)string("{}"), "cli")
	replayed, _ := store.load(root)
	testing.expect(
		t,
		redone && slice.equal(replayed.project.audio_clips, moved.project.audio_clips),
	)
	linear_apply(
		t,
		root,
		`{"op":"clip.split","id":"reference","right_id":"tail","frame":1053},
	{"op":"clip.trim","id":"reference","start_frame":109,"end_frame":1053},
	{"op":"project.tempo","tempo_milli":89123}`,
	)
	changed, _ := store.load(root)
	shifted := linear_mix(t, &changed.project, root, 44100, 23)
	start = model.frame(127, 89123, 44100) + 109 - 407
	testing.expect(t, slice.equal(shifted[start:], source[109:4011]))
	right, _ := model.audio_clip(&changed.project, "tail")
	testing.expect_value(
		t,
		changed.project.clips[1].tick,
		model.tick_at_source(right, 89123, 1053),
	)
	// A cached receipt must own every field independently of the old request.
	last: api.Validated
	_, cache_err := api.head(root, &last)
	testing.expect_value(t, cache_err, "")
	fresh, reload_err := store.load(root, previous = &last)
	if !testing.expect_value(t, reload_err, "") {return}
	old := &last.disk.project.audio_clips[0]
	newer := &fresh.project.audio_clips[0]
	testing.expect(
		t,
		old != newer &&
		raw_data(old.id) != raw_data(newer.id) &&
		raw_data(old.sample) != raw_data(newer.sample),
	)
	// Entirely independent template copies, with or without material.
	for full in ([2]bool{false, true}) {
		name := "Full" if full else "Setup"
		dest := fmt.aprintf("%s/%s.sigproj", tmp, name)
		testing.expect_value(t, api.template_save(tmp, root, name, full), "")
		testing.expect_value(t, api.template_new(tmp, name, dest), "")
		s, why := store.load(dest)
		if !testing.expect_value(t, why, "") {return}
		testing.expect(t, s.revision == 0 && len(s.undo) == 0)
		if full {
			testing.expect(t, slice.equal(s.project.audio_clips, changed.project.audio_clips))
			testing.expect(t, slice.equal(linear_mix(t, &s.project, dest, 44100, 33), shifted))
		} else {
			testing.expect(
				t,
				len(s.project.audio_clips) == 0 && len(s.project.patterns[0].notes) == 0,
			)
		}
	}
	// Media changed in place at the same asset ID, but still a valid WAV.
	path := fmt.aprintf("%s/assets/reference.wav", root)
	h := audio.header(48000, 2, 4417)
	copy(raw, h[:])
	testing.expect(t, os.write_entire_file(path, raw) == nil)
	linear_apply(
		t,
		root,
		`{"op":"track.create","id":"dest","name":"Second"},
		{"op":"clip.retrack","id":"tail","track":"dest"}`,
		false,
	)
	_, broken := audio.compile(&changed.project, root, 44100)
	testing.expect(t, broken != "" && api.template_save(tmp, root, "Broken") != "")
	linear_apply(
		t,
		root,
		`{"op":"clip.duplicate","source":"tail","id":"copy","linked":true}`,
		false,
	)
	linear_apply(
		t,
		root,
		`{"op":"clip.fade","id":"tail","fade_in":100,"fade_out":0}`,
		false,
		"validate",
	)
}

// A take recorded against one desktop snapshot must not be attached
// to a replacement project that happens to have the same revision.
@(test)
linear_append :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	tmp, err := os.mkdir_temp("", "sig-append-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	root, raw := linear_take(t, tmp)
	second := fmt.aprintf("%s/Different.sigproj", tmp)
	src := fmt.aprintf("%s/Take.wav", tmp)
	asset := fmt.aprintf("%s/assets/vocal.wav", root)
	if !testing.expect_value(t, api.reference(src, second, 127125), "") {return}
	stale, current: api.Validated
	_, _ = api.head(second, &stale)
	_, _ = api.head(root, &current)
	args, issue := json.marshal(struct {
		path, id:                      string,
		start_tick, expected_revision: int,
	}{src, "vocal", 1920, 1})
	if !testing.expect(t, issue == nil) {return}
	result: api.Commit
	_, ok := api.call(root, "audio_import", args, "desktop", {}, &result, &stale)
	testing.expect(t, !ok && result.state.project == nil && !os.exists(asset))
	reply, saved := api.call(root, "audio_import", args, "desktop", {}, &result, &current)
	if !testing.expect(t, saved, string(reply)) {return}
	testing.expect(t, result.state.revision == 2 && result.state.undo_depth == 1)
	testing.expect(t, result.state.origin == "desktop" && result.inode != 0)
	p := result.state.project
	if !testing.expect(
		t,
		len(p.clips) == 2 && p.clips[1].id == "vocal" && p.clips[1].tick == 1920,
	) {return}
	take, present := model.audio_clip(p, "vocal")
	testing.expect(
		t,
		present && take.start_frame == 0 && take.end_frame == 4417 && take.rate == 44100,
	)
	bytes, why := files.read(asset, len(raw))
	testing.expect(t, why == "" && string(bytes) == string(raw))
}

// A periodic recording makes a continuous reference for interpolation at
// every join, even if a one-frame window has zero output at the target rate.
@(test)
linear_adjacent_duplicate :: proc(t: ^testing.T) {
	for source_rate in ([3]int{44100, 48000, 96000}) {
		for period in ([2]int{1, 101}) {
			arena: vm.Arena
			defer vm.arena_destroy(&arena)
			context.allocator = vm.arena_allocator(&arena)
			tmp, err := os.mkdir_temp("", "sig-exact-copy-*", context.allocator)
			if !testing.expect(t, err == nil) {return}
			defer os.remove_all(tmp)
			root, raw := linear_take(t, tmp, period, source_rate)
			trim :: `{"op":"clip.trim","id":"reference","start_frame":7,"end_frame":`
			linear_apply(
				t,
				root,
				fmt.aprint(
					trim,
					7 + 3 * period,
					`},{"op":"clip.align","id":"reference","frame":37}`,
					sep = "",
				),
			)
			full, _ := store.load(root)
			linear_apply(t, root, fmt.aprint(trim, 7 + period, "}", sep = ""))
			linear_apply(
				t,
				root,
				`{"op":"clip.duplicate","id":"copy","source":"reference"},
				{"op":"clip.duplicate","id":"link","source":"copy","linked":true}`,
			)
			repeated, why := store.load(root)
			if !testing.expect_value(t, why, "") {return}
			p := &repeated.project
			original, _ := model.audio_clip(p, "reference")
			last, _ := model.audio_clip(p, "link")
			testing.expect_value(t, last.origin_tick, original.origin_tick)
			testing.expect_value(t, last.origin_frame, original.origin_frame - 2 * period)
			for rate in ([5]int{8000, 44100, 48000, 96000, 192000}) {
				want := linear_mix(t, &full.project, root, rate, 512)
				got := linear_mix(t, p, root, rate, 1)
				testing.expectf(
					t,
					slice.equal(got, want),
					"period %d: %d to %d",
					period,
					source_rate,
					rate,
				)
			}
			if period == 1 {continue}
			// A negative origin is legal only in schema 15, even when
			// it occurs exclusively on the redo stack.
			_, ok := api.call(root, "undo", transmute([]byte)string("{}"), "cli")
			undone, _ := store.load(root)
			testing.expect(t, ok && len(undone.project.clips) == 1)
			path := fmt.aprintf("%s/project.json", root)
			data, _ := files.read(path, 1 << 20)
			testing.expect(t, !store.manifest(pre_freeze_fixture(data)))
			_, ok = api.call(root, "redo", transmute([]byte)string("{}"), "cli")
			again, _ := store.load(root)
			testing.expect(t, ok && slice.equal(p.audio_clips, again.project.audio_clips))
			// A subsequent tempo edit moves the common clock. Neither
			// trimming and extending nor a late cut may reset the phase.
			linear_apply(
				t,
				root,
				`{"op":"project.tempo","tempo_milli":91731},
				{"op":"clip.trim","id":"copy","start_frame":8,"end_frame":107},
				{"op":"clip.trim","id":"copy","start_frame":7,"end_frame":108},
				{"op":"clip.split","id":"link","right_id":"last","frame":107}`,
			)
			cut, _ := store.load(root)
			full.project.tempo_milli = 91731
			full.project.clips[0].tick = model.tick_at_source(original, 91731, 7)
			for rate in ([3]int{44100, 48000, 96000}) {
				want := linear_mix(t, &full.project, root, rate, 128)
				got := linear_mix(t, &cut.project, root, rate, 17)
				testing.expect(t, slice.equal(got, want))
			}
			// Re-align the repeat independently and remove its sources.
			linear_apply(
				t,
				root,
				`{"op":"clip.remove","id":"reference"},{"op":"clip.remove","id":"copy"},
				{"op":"clip.remove","id":"last"},{"op":"clip.align","id":"link","frame":0}`,
			)
			moved, _ := store.load(root)
			solo := linear_mix(t, &moved.project, root, source_rate, 19)
			testing.expect_value(t, len(solo), 100)
			asset, _ := files.read(fmt.aprintf("%s/assets/reference.wav", root), len(raw))
			testing.expect(t, slice.equal(asset, raw))
		}
	}
}

@(test)
linear_duplicate_limit :: proc(t: ^testing.T) {
	for rate in ([2]int{8000, 192000}) {
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		tmp, err := os.mkdir_temp("", "sig-repeat-limit-*", context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer os.remove_all(tmp)
		root, _ := linear_take(t, tmp, 4417, rate)
		linear_apply(
			t,
			root,
			`{"op":"clip.trim","id":"reference","start_frame":0,"end_frame":4417}`,
		)
		s, _ := store.load(root)
		p := &s.project
		a := &p.audio_clips[0]
		a.origin_frame = -model.MAX_AUDIO_PREROLL
		p.clips[0].tick = model.tick_at_source(a^, p.tempo_milli, 0)
		if !testing.expect_value(t, model.validate(p), "") {return}
		if !testing.expect_value(t, store.save(root, s), "") {return}
		linear_apply(t, root, `{"op":"clip.duplicate","source":"reference","id":"too_far"}`, false)
		reloaded, why := store.load(root)
		if !testing.expect_value(t, why, "") {return}
		testing.expect_value(t, reloaded.revision, s.revision)
		// Seek directly into the last rendered frame at both extreme
		// rate ratios. Never allocate an output buffer for the pre-roll.
		output_rate := 8000 if rate == 192000 else 192000
		plan, issue := audio.compile(&reloaded.project, root, output_rate)
		if !testing.expect_value(t, issue, "") {return}
		cursor: audio.Cursor
		frames: [2][2]f32
		audio.seek(plan, &cursor, plan.frames - 1)
		audio.process(plan, &cursor, frames[:], false)
		testing.expect(t, frames[0] != [2]f32{} && frames[1] == [2]f32{})
		a.origin_frame -= 1
		p.clips[0].tick = model.tick_at_source(a^, p.tempo_milli, 0)
		testing.expect(t, model.validate(p) != "")
		a.origin_frame = min(int)
		testing.expect(t, model.validate(p) != "")
	}
}
