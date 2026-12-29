package audio_tests

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import le "core:encoding/endian"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
freeze_project :: proc() -> model.Project {
	p := model.Project {
		name        = "Song",
		tempo_milli = 120000,
	}
	p.tracks = slice.clone([]model.Track{{id = "t", name = "Track"}})
	p.plugin_presets = slice.clone(
		[]model.Plugin_Preset {
			{
				id = "p",
				name = "Synth",
				format = "clap",
				class_id = "com.sig.synth",
				bytes = 100,
				sha256 = "1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef",
			},
		},
	)
	p.samples = slice.clone(
		[]model.Sample{{id = "m", name = "Midi", kind = model.SOUND_MIDI, preset = "p"}},
	)
	p.patterns = slice.clone([]model.Pattern{{id = "a", name = "Phrase", length = 32}})
	p.patterns[0].notes = slice.clone([]model.Note{{"n", "m", 0, 60, 95, 15, ""}})
	p.patterns[0].expression = slice.clone(
		[]model.Expression_Event{{"b", "bend", "attack", 8, 8900}},
	)
	p.clips = slice.clone([]model.Clip{{"c", "t", "a", 0, false}, {"d", "t", "a", 32, false}})
	return p
}

@(test)
freeze_identity :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p := freeze_project()
	h, why := model.freeze_hash(&p, "t", "m")
	if !testing.expect_value(t, why, "") {return}
	// Independent SHA-256 over fixed LE fields and length-prefixed UTF-8.
	testing.expect_value(t, h, "6696877318bc06f5330433a69eb4f0994a1a2ddc15ae33c987af0b02d1866204")
	f := model.Frozen_Lane{"t", "m", h, h, 1, false}
	p.freezes = []model.Frozen_Lane{f}
	testing.expect_value(t, model.freeze_index(&p, "t", "m"), 0)
	testing.expect_value(t, model.freeze_index(&p, "t", "other"), -1)
	testing.expect_value(t, model.validate(&p), "")
	p.tracks[0] = {
		id           = "t",
		name         = "New",
		gain_db      = 4,
		pan          = -1,
		muted        = true,
		solo         = true,
		midi_channel = 1,
	}
	p.meter = {4, 4}
	p.patterns[0].notes[0].id = "renamed"
	p.plugin_presets[0].name = "New"
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		assert(model.freeze_current(&p, &f))
	}
	for i in 0 ..< 19 {
		q := freeze_project()
		pat := &q.patterns[0]
		switch i {
		case 0:
			q.tempo_milli += 1
		case 1:
			q.meter = {7, 8}
		case 2:
			q.tracks[0].midi_channel = 2
		case 3:
			q.samples[0].preset = ""
		case 4:
			q.plugin_presets[0].sha256 = h
		case 5:
			q.plugin_presets[0].class_id = "other"
		case 6:
			q.clips[1].tick += 1
		case 7:
			q.clips[0].muted = true
		case 8:
			q.clips[0], q.clips[1] = q.clips[1], q.clips[0]
		case 9:
			pat.length -= 1
		case 10:
			pat.notes[0].tick += 1
		case 11:
			pat.notes[0].key += 1
		case 12:
			pat.notes[0].duration = 0
		case 13:
			pat.notes[0].velocity -= 1
		case 14:
			pat.expression[0].phase = "after"
		case 15:
			pat.expression[0].value -= 1
		case 16:
			pat.expression[0].tick += 1
		case 17:
			pat.notes = []model.Note{pat.notes[0], {id = "x", sample = "other"}}
		case 18:
			q.plugin_presets[0].id, q.samples[0].preset = "new", "new"
		}
		testing.expectf(t, !model.freeze_current(&q, &f), "stale case %d", i)
	}
	p.samples[0].preset = ""
	testing.expect_value(t, model.validate_freezes(&p), "")
	p.samples[0].preset = "p"
	testing.expect(t, model.freeze_current(&p, &f))
	for i in 0 ..< 8 {
		p.freezes = []model.Frozen_Lane{f}
		switch i {
		case 0:
			p.freezes[0].sample = "missing"
		case 1:
			p.freezes[0].track = "missing"
		case 2:
			p.freezes[0].frames = 0
		case 3:
			p.freezes[0].frames = 600 * model.FREEZE_RATE + 1
		case 4:
			p.freezes[0].source_sha256 = h[1:]
		case 5:
			p.freezes[0].wav_sha256 = "../bad"
		case 6:
			p.freezes = []model.Frozen_Lane{f, f}
		case 7:
			p.freezes = make([]model.Frozen_Lane, model.MAX_FREEZES + 1)
		}
		testing.expectf(t, model.validate_freezes(&p) != "", "validation %d", i)
	}
}

@(private)
freeze_signal :: proc(i: int) -> [2]f32 {
	return {f32(4096 + i % 79) / 32768, -f32(1024 + i % 17) / 32768}
}

@(private)
freeze_media :: proc(t: ^testing.T, frames := 17003) -> (model.Project, string, []byte) {
	p := freeze_project()
	root, err := os.mkdir_temp("", "sig-frozen-*", context.allocator)
	assert(err == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", root)) == nil)
	src := make([]byte, 44 + 4 * frames)
	header := audio.header(48000, 2, frames)
	copy(src, header[:])
	for i in 0 ..< frames {
		for v, ch in freeze_signal(i) {le.unchecked_put_u16le(src[44 + 4 * i + 2 * ch:], u16(i16(v * 32768)))}
	}
	dir := files.subdir(root, "assets")
	defer files.close(dir)
	testing.expect_value(t, files.publish_leaf(dir, "take.wav", src, false), "")
	r, issue := files.open_leaf_reader(dir, "take.wav", len(src))
	assert(issue == "")
	defer files.close_reader(&r)
	sum, why := audio.frozen_wave_digest(&r, frames)
	testing.expect_value(t, why, "")
	hash, _ := model.freeze_hash(&p, "t", "m")
	p.freezes = slice.clone([]model.Frozen_Lane{{"t", "m", hash, sum, frames, false}})
	f := &p.freezes[0]
	testing.expect_value(t, audio.verify_frozen_wave(&r, f), "")
	testing.expect_value(t, files.publish_leaf(dir, audio.freeze_leaf(f), src, false), "")
	return p, root, src
}

@(test)
frozen_pcm_and_seek :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root, _ := freeze_media(t)
	defer os.remove_all(root)
	p.tracks[0].pan = 0.5
	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, err, "") {return}
	testing.expect(t, plan.voices == 1 && plan.length == 1600 && plan.frames == 17003)
	_, has_sample := audio.plan_sample(plan, "m")
	testing.expect(t, !has_sample)
	gain := [2]f32{0.5, 1}
	out := make([][2]f32, plan.frames + 1)
	cur: audio.Cursor
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		audio.process(plan, &cur, out[:511], false)
		audio.process(plan, &cur, out[511:], false)
	}
	for v, i in out[:plan.frames] {
		if !testing.expectf(t, v == freeze_signal(i) * gain, "frame %d", i) {return}
	}
	testing.expect(t, out[plan.frames] == {})
	audio.seek(plan, &cur, 503)
	audio.process_region(plan, &cur, out[:1024], {start = 333, end = 540})
	for v, i in out[:1024] {
		if !testing.expectf(
			t,
			v == freeze_signal(333 + (503 - 333 + i) % 207) * gain,
			"loop %d",
			i,
		) {return}
	}
	stems, why := audio.stems(&p, root, fmt.aprintf("%s/stems", root), 48000)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, stems.frames, plan.frames)
	stem := rack_read(t, fmt.aprintf("%s/stems/t.wav", root))
	if !testing.expect_value(t, len(stem), plan.frames) {return}
	for v, i in stem {
		if !testing.expectf(
			t,
			rack_close(v, freeze_signal(i) * gain, 1.0 / 32768),
			"stem %d",
			i,
		) {return}
	}
}

@(test)
frozen_stale_and_missing :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root, raw := freeze_media(t)
	defer os.remove_all(root)
	f := &p.freezes[0]
	dir := files.subdir(root, "assets")
	defer files.close(dir)
	leaf := audio.freeze_leaf(f)
	files.remove_leaf(dir, leaf)
	p.patterns[0].notes[0].key += 1
	want :: "Frozen lane t/m is stale. Reprint, bypass or thaw it."
	_, render_err := audio.render(&p, root, "", 48000)
	testing.expect_value(t, render_err, want)
	testing.expect_value(t, audio.frozen_budget(&p), 0)
	_, stem_err := audio.stems(&p, root, fmt.aprintf("%s/no", root), 48000)
	testing.expect_value(t, stem_err, want)
	for track in ([2]string{"", "t"}) {
		plan, err := audio.compile_live(&p, root, 48000, track, allow_stale = true)
		if !testing.expect_value(t, err, "") {return}
		testing.expect(t, plan.voices == 0 && plan.length == 1600)
	}
	p.patterns[0].notes[0].key -= 1
	_, offline := audio.compile_live(&p, root, 48000, "", allow_stale = true)
	testing.expect(t, strings.contains(offline, leaf))
	f.bypassed = true
	testing.expect_value(t, audio.frozen_budget(&p), 0)
	_, bypassed := audio.render(&p, root, "", 48000)
	testing.expect_value(t, bypassed, "")
	f.bypassed = false
	p.tracks[0].muted = true
	testing.expect_value(t, audio.frozen_budget(&p), 8 * (f.frames + 1))
	_, muted := audio.render(&p, root, "", 48000)
	testing.expect_value(t, muted, "")
	p.tracks[0].muted = false

	cache: audio.Asset_Cache
	old, next := audio.Asset_Lease {
			cache = &cache,
		}, audio.Asset_Lease {
			cache = &cache,
		}
	defer audio.release_assets(&old)
	defer audio.release_assets(&next)
	testing.expect_value(t, files.publish_leaf(dir, leaf, raw, false), "")
	original, err := audio.compile(&p, root, 48000, lease = &old)
	if !testing.expect_value(t, err, "") {return}
	size := cache.bytes
	_, shared := audio.compile(&p, root, 44100, lease = &next)
	testing.expect(t, shared == "" && cache.bytes == size)
	audio.release_assets(&next)
	// Same length, final chunk changed. Old plan remains valid on its lease.
	for i in 0 ..< 3 {
		bad := slice.clone(raw)
		switch i {
		case 0:
			bad[len(bad) - 1] += 1
		case 1:
			bad[24] += 1
		case 2:
			bad = bad[:len(bad) - 1]
		}
		testing.expect_value(t, files.publish_leaf(dir, leaf, bad, true), "")
		_, changed := audio.compile(&p, root, 48000, lease = &next)
		testing.expectf(
			t,
			strings.contains(changed, leaf) && next.count == 0 && cache.bytes == size,
			"case %d: %s",
			i,
			changed,
		)
	}
	cur: audio.Cursor
	buf: [1][2]f32
	audio.process(original, &cur, buf[:], false)
	testing.expect(t, buf[0] == freeze_signal(0))
}

@(test)
frozen_rehearsal_replaces_one_lane :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root, _ := freeze_media(t)
	defer os.remove_all(root)
	p.tracks = []model.Track{p.tracks[0], {id = "u", name = "U", pan = 1}}
	p.samples = []model.Sample {
		p.samples[0],
		{id = "k", name = "K", kind = model.SOUND_MIDI, preset = "p"},
	}
	p.patterns = []model.Pattern {
		p.patterns[0],
		{id = "b", name = "B", length = 32, notes = []model.Note{{"j", "k", 0, 70, 70, 0, ""}}},
	}
	p.clips = []model.Clip {
		p.clips[0],
		p.clips[1],
		{"e", "t", "b", 0, false},
		{"f", "u", "a", 0, false},
	}
	other_sound, _ := model.freeze_hash(&p, "t", "k")
	other_track, _ := model.freeze_hash(&p, "u", "m")
	f := p.freezes[0]
	p.freezes = []model.Frozen_Lane {
		f,
		{"t", "k", other_sound, f.wav_sha256, f.frames, false},
		{"u", "m", other_track, f.wav_sha256, f.frames, false},
	}
	testing.expect_value(t, model.validate(&p), "")
	cache: audio.Asset_Cache
	lease := audio.Asset_Lease {
		cache = &cache,
	}
	defer audio.release_assets(&lease)
	plan, err := audio.compile(&p, root, 48000, lease = &lease)
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(t, audio.frozen_budget(&p), cache.bytes)
	testing.expect(t, plan.voices == 3 && lease.count == 1 && cache.bytes == 8 * (f.frames + 1))
	variant, solo := audio.compile(&p, root, 48000, {solo = []audio.Lane_ID{{"t", "m"}}})
	if !testing.expect_value(t, solo, "") {return}
	testing.expect(t, variant.voices == 1)
	p.freezes[0].source_sha256 = f.wav_sha256
	// Even a stale version must be absent while auditioning its replacement.
	live, why := audio.plan_instrument_mix(&p, root, "t", 48000, "m")
	if !testing.expect_value(t, why, "") {return}
	m, issue := audio.open_instrument_mix(live, 0)
	if !testing.expect_value(t, issue, "") {return}
	data, out: [2][128]f32
	data[0][0] = 0.25
	ok := audio.process_track_mix(m, {data[0][:], data[1][:]}, {out[0][:], out[1][:]})
	testing.expect(t, ok && m.latency == 0)
	for i in 0 ..< 128 {
		expected := freeze_signal(i) * [2]f32{1, 2}
		expected.x += data[0][i]
		if !testing.expectf(
			t,
			[2]f32{out[0][i], out[1][i]} == expected,
			"mixed frame %d",
			i,
		) {return}
	}
	_, wrong := audio.plan_instrument_mix(&p, root, "t", 48000, "k")
	testing.expect(t, strings.contains(wrong, "t/m is stale"))
}

@(test)
frozen_routing_matches_pcm_source :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root, _ := freeze_media(t, 1703)
	defer os.remove_all(root)
	p.tracks = []model.Track{p.tracks[0], {id = "bus", name = "Bus"}}
	p.routes = []model.Route{{"t", "bus", -9, true}}
	p.automation = []model.Automation_Lane {
		{
			track = "t",
			parameter = "pan",
			points = []model.Automation_Point{{0, -1, "linear"}, {60, 1, "step"}},
		},
	}
	p.effects = []model.Effect {
		{id = "fx", track = "bus", kind = "convolver", asset = ":studio"},
		{
			id = "l",
			track = "t",
			kind = "limiter",
			parameters = []model.Parameter{{"lookahead_ms", 1}},
		},
	}
	q := p
	q.freezes = nil
	q.samples = []model.Sample{{id = "take", name = "Print"}}
	q.patterns = []model.Pattern {
		{
			id = "a",
			name = "WAV",
			length = 64,
			notes = []model.Note{{"n", "take", 0, 60, 127, 0, ""}},
		},
	}
	q.clips = q.clips[:1]
	for rate in ([3]int{44100, 48000, 96000}) {
		a := fmt.aprintf("%s/frozen-%d.wav", root, rate)
		b := fmt.aprintf("%s/wav-%d.wav", root, rate)
		_, why := audio.render(&p, root, a, rate)
		if !testing.expect_value(t, why, "") {return}
		_, why = audio.render(&q, root, b, rate)
		if !testing.expect_value(t, why, "") {return}
		frozen, source := rack_read(t, a), rack_read(t, b)
		if !testing.expect_value(t, len(frozen), len(source)) {return}
		testing.expect(t, len(frozen) > rate / 20 && frozen[0].x != 0)
		for v, i in frozen {
			if !testing.expectf(t, v == source[i], "rate %d, frame %d", rate, i) {return}
		}
	}
}

// One 10-second stereo print at 48 kHz with 128 linked placements,
// 32768 notes after expansion. No instrument, IPC or audio devices.
@(test)
frozen_benchmark :: proc(t: ^testing.T) {
	if !#config(SIG_FREEZE_BENCH, false) {return}
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root, _ := freeze_media(t, 480000)
	defer os.remove_all(root)
	p.clips = make([]model.Clip, 128)
	p.patterns[0].length = 150
	p.patterns[0].notes = make([]model.Note, 256)
	for &n, i in p.patterns[0].notes {
		n = {fmt.aprintf("n%d", i), "m", i / 2, 60 + i % 16, 60, 2, ""}
	}
	for &c, i in p.clips {c = {fmt.aprintf("c%d", i), "t", "a", 150 * i, false}}
	f := &p.freezes[0]
	f.source_sha256, _ = model.freeze_hash(&p, "t", "m")
	cache: audio.Asset_Cache
	hold, lease := audio.Asset_Lease {
			cache = &cache,
		}, audio.Asset_Lease {
			cache = &cache,
		}
	defer audio.release_assets(&hold)
	defer audio.release_assets(&lease)
	start := time.tick_now()
	plan, why := audio.compile(&p, root, 48000, lease = &hold)
	cold := time.tick_since(start)
	if !testing.expect_value(t, why, "") {return}
	if !testing.expect(t, plan.frames == 480000 && plan.voices == 1) {return}
	identity, cached: [256]i64
	for i in -16 ..< len(cached) {
		work: vm.Arena
		defer vm.arena_destroy(&work)
		context.allocator = vm.arena_allocator(&work)
		a := time.tick_now()
		current := model.freeze_current(&p, f)
		b := time.tick_now()
		_, err := audio.compile(&p, root, 48000, lease = &lease)
		c := time.tick_now()
		audio.release_assets(&lease)
		if !testing.expect(t, current) || !testing.expect_value(t, err, "") {return}
		if i >= 0 {identity[i] = i64(time.tick_diff(a, b)); cached[i] = i64(time.tick_diff(b, c))}
	}
	slice.sort(identity[:])
	slice.sort(cached[:])
	fmt.printfln(
		"Cold decode+compile %v. 256 rounds, ns p50/p95/p99 identity %d/%d/%d cached compile %d/%d/%d",
		cold,
		identity[128],
		identity[243],
		identity[253],
		cached[128],
		cached[243],
		cached[253],
	)
}

@(test)
preinsert_frozen :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root, _ := freeze_media(t)
	defer os.remove_all(root)
	p.tracks[0].pan = 0.5
	s, why := audio.open_preinsert_stream(&p, root, "t", 48000)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, s.frames, 17003)
	left, right: [1]f32
	testing.expect(t, audio.read_track_stream(s, {left[:], right[:]}))
	testing.expect_value(t, [2]f32{left[0], right[0]}, freeze_signal(0))
	p.tempo_milli += 1
	_, why = audio.open_preinsert_stream(&p, root, "t", 48000)
	testing.expect(t, strings.contains(why, "stale"))
	p.freezes[0].bypassed = true
	_, why = audio.open_preinsert_stream(&p, root, "t", 48000)
	testing.expect_value(t, why, "no unmuted audio on this source track")
}
