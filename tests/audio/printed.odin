package audio_tests

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// The input consists of a WAV and a frozen instrument, each at unity.
// The synthetic printed effect halves the sum. Both the source MIDI
// print and the channel print intentionally share one canonical WAV.
@(private = "file")
effect_project :: proc(t: ^testing.T) -> (model.Project, string, []byte) {
	p, root, raw := freeze_media(t)
	p.samples = slice.clone(
		[]model.Sample {
			p.samples[0],
			{id = "take", name = "Recording"},
			{id = "unused", name = "Unused"},
		},
	)
	p.patterns = slice.clone(
		[]model.Pattern{p.patterns[0], {id = "b", name = "Take", length = 32}},
	)
	p.patterns[1].notes = slice.clone([]model.Note{{"n2", "take", 0, 60, 127, 0, ""}})
	p.clips = slice.clone([]model.Clip{p.clips[0], p.clips[1], {"rec", "t", "b", 0, false}})
	dir := files.subdir(root, "assets")
	defer files.close(dir)
	src, why := model.print_source(&p, "t", "p")
	testing.expect_value(t, why, "")
	check: audio.Media_Check
	sha, err := audio.print_media(dir, &p, &src, &check)
	testing.expect_value(t, err, "")
	f := &p.freezes[0]
	p.prints = slice.clone(
		[]model.Channel_Print{{"t", "p", src.sha256, sha, f.wav_sha256, f.frames, false}},
	)
	testing.expect_value(t, model.validate(&p), "")
	return p, root, raw
}

@(test)
printed_local_voices_are_replaced_once :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root, _ := effect_project(t)
	defer os.remove_all(root)
	testing.expect_value(t, audio.frozen_budget(&p), 17004 * size_of([2]f32))
	p.tracks[0].pan = 0.25
	p.samples[1], p.samples[2] = p.samples[2], p.samples[1]
	for rate in ([?]int{44100, 48000, 96000}) {
		live, err := audio.compile_live(&p, root, rate, "", allow_stale = true)
		if !testing.expect_value(t, err, "") {return}
		offline, why := audio.compile(&p, root, rate)
		if !testing.expect_value(t, why, "") {return}
		testing.expect(t, live.prints[0] == .Active && offline.prints[0] == .Active)
		testing.expect(t, offline.voices == 1 && live.voices == 1 && live.frames == offline.frames)
		_, wave := audio.plan_sample(live, "take")
		_, unused := audio.plan_sample(offline, "take")
		testing.expect(t, wave && !unused)
		ref := make([][2]f32, live.frames)
		got := make([][2]f32, live.frames)
		c1, c2: audio.Cursor
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			audio.process(offline, &c1, ref, false)
			for at := 0; at < len(got); at += 127 {
				audio.process(live, &c2, got[at:min(at + 127, len(got))], false)
			}
			audio.seek(live, &c2, 137)
			audio.process(live, &c2, got[137:571], false)
		}
		testing.expect(t, slice.equal(ref, got))
		if rate == 48000 {
			for value, i in got {
				if !testing.expectf(
					t,
					value == freeze_signal(i) * [2]f32{0.75, 1},
					"sample %d",
					i,
				) {return}
			}
		}
	}
	p.tracks[0].muted = true
	muted, mute_err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, mute_err, "") {return}
	testing.expect(t, muted.voices == 0 && muted.prints[0] == .Muted)
	p.tracks[0].muted = false
	p.prints[0].bypassed = true
	dry, why := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, why, "") {return}
	testing.expect(t, dry.prints[0] == .Bypassed && dry.voices == 2)
}

@(test)
printed_solo_routes_and_inserts :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root, _ := effect_project(t)
	defer os.remove_all(root)
	for key in ([]string{"take", "m"}) {
		spec := audio.Listen {
			solo = []audio.Lane_ID{{"t", key}},
		}
		plan, err := audio.compile(&p, root, 48000, spec)
		if !testing.expect_value(t, err, "") {return}
		testing.expect(t, plan.prints[0] == .Isolated && plan.voices == 1)
		_, raw := audio.plan_sample(plan, "take")
		testing.expect(t, raw == (key == "take"))
	}
	p.tracks = []model.Track{p.tracks[0], {id = "aux", name = "Bus", pan = -1}}
	p.routes = []model.Route{{source = "t", destination = "aux", send = true}}
	p.effects = []model.Effect{{id = "comp", track = "t", kind = "compressor"}}
	p.tracks[0].gain_db = -6
	wet, err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, err, "") {return}
	testing.expect(t, wet.prints[0] == .Active && wet.voices == 1)
	// A single original voice through the identical graph is the reference.
	p.prints = nil
	dry, why := audio.compile(&p, root, 48000, audio.Listen{mute = []audio.Lane_ID{{"t", "m"}}})
	if !testing.expect_value(t, why, "") {return}
	got, ref: [513][2]f32
	for plan, i in ([?]^audio.Plan{wet, dry}) {
		cursor, issue := audio.prepare_cursor(plan, context.allocator)
		if !testing.expect_value(t, issue, "") {return}
		audio.process(plan, &cursor, got[:] if i == 0 else ref[:], false)
	}
	testing.expect(t, got == ref && got[0].x > 0 && got[0].y < 0)
}

@(test)
printed_media_changes_invalidate_only_new_plans :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root, raw := effect_project(t)
	defer os.remove_all(root)
	dir := files.subdir(root, "assets")
	defer files.close(dir)
	cache: audio.Asset_Cache
	old := audio.Asset_Lease {
		cache = &cache,
	}
	next := audio.Asset_Lease {
		cache = &cache,
	}
	defer audio.release_assets(&old)
	defer audio.release_assets(&next)
	plan, err := audio.compile_live(&p, root, 48000, "", lease = &old, allow_stale = true)
	if !testing.expect_value(t, err, "") {return}
	changed := slice.clone(raw)
	changed[len(changed) - 1] += 1
	testing.expect_value(t, files.publish_leaf(dir, "take.wav", changed, true), "")
	_, why := audio.compile(&p, root, 48000, lease = &next)
	testing.expect(t, strings.contains(why, "source WAV changed") && next.count == 0)
	monitor, other := audio.compile_live(&p, root, 48000, "", lease = &next, allow_stale = true)
	if !testing.expect_value(t, other, "") {return}
	testing.expect(t, monitor.prints[0] == .Stale && monitor.voices == 2)
	audio.release_assets(&next)
	testing.expect_value(t, files.publish_leaf(dir, "take.wav", raw, true), "")
	p.patterns[1].notes[0].key += 1
	_, stale := audio.compile(&p, root, 48000)
	testing.expect(t, strings.contains(stale, "is stale"))
	p.patterns[1].notes[0].key -= 1
	// Keep an independent dry take during a damaged print.
	p.prints[0].wav_sha256 = p.plugin_presets[0].sha256
	leaf := audio.freeze_leaf(&model.Frozen_Lane{wav_sha256 = p.prints[0].wav_sha256})
	testing.expect_value(t, files.publish_leaf(dir, leaf, changed, false), "")
	_, bad := audio.compile(&p, root, 48000)
	testing.expect(t, strings.contains(bad, "digest mismatch"))
	files.remove_leaf(dir, leaf)
	fallback, missing := audio.compile_live(&p, root, 48000, "", allow_stale = true)
	if !testing.expect_value(t, missing, "") {return}
	testing.expect(t, fallback.prints[0] == .Missing && fallback.voices == 2)
	cursor: audio.Cursor
	buf: [1][2]f32
	audio.process(plan, &cursor, buf[:], false)
	testing.expect(t, buf[0] == freeze_signal(0) && plan.prints[0] == .Active)
}

@(test)
print_audition_matches_reopen :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root, _ := effect_project(t)
	defer os.remove_all(root)
	// The same waveform is used on a second track after the source
	// finishes. The mix must retain that audio without extending the
	// processor input, rereading it, or applying limiter latency twice.
	p.tracks = []model.Track {
		p.tracks[0],
		{id = "aux", name = "Parallel", pan = -0.4},
		{id = "back", name = "Guide", pan = 0.2},
	}
	p.tracks[0].pan = 0.3
	p.routes = []model.Route{{source = "t", destination = "aux", gain_db = -6, send = true}}
	p.clips = []model.Clip {
		p.clips[0],
		p.clips[1],
		p.clips[2],
		{"backing", "back", "b", 701, false},
	}
	p.effects = []model.Effect {
		{
			id = "comp",
			track = "t",
			kind = "compressor",
			parameters = []model.Parameter{{"threshold_db", -36}},
		},
		{id = "ahead", track = "t", kind = "limiter"},
		{id = "bus", track = "aux", kind = "limiter"},
		{id = "master", kind = "limiter"},
	}
	for rate in ([?]int{44100, 48000, 96000}) {
		plan, err := audio.compile(&p, root, rate)
		if !testing.expect_value(t, err, "") {return}
		want := make([][2]f32, plan.frames)
		cursor, why := audio.prepare_cursor(plan)
		if !testing.expect_value(t, why, "") {return}
		audio.seek(plan, &cursor, 0)
		audio.process(plan, &cursor, want, false)
		got := returned_signal(t, &p, root, "t", rate, 0.5, preinsert = true)
		if !testing.expect_value(t, len(got), len(want)) {return}
		for v, i in got {
			if !testing.expectf(
				t,
				v == want[i],
				"%d Hz frame %d: %v vs %v",
				rate,
				i,
				v,
				want[i],
			) {return}
		}
	}
	// An invalid old effect is precisely when reprinting is needed.
	p.prints[0].source_sha256 = p.plugin_presets[0].sha256
	_, stale := audio.open_preinsert_stream(&p, root, "t", 48000, true)
	testing.expect_value(t, stale, "")
	p.tracks[0].muted = true
	_, muted := audio.open_preinsert_stream(&p, root, "t", 48000, true)
	testing.expect(t, muted != "")
	p.tracks[0].muted = false
	_, bus := audio.open_preinsert_stream(&p, root, "aux", 48000, true)
	testing.expect(t, strings.contains(bus, "incoming routes"))
}
