package core_tests

import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:slice"
import "core:testing"
import "core:time"

@(private = "file")
PRINT_A :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
@(private = "file")
PRINT_B :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

@(private = "file")
print_song :: proc() -> model.Project {
	p := model.Project {
		name        = "Takes",
		tempo_milli = 120000,
	}
	p.tracks = slice.clone([]model.Track{{id = "a", name = "Lead"}, {id = "b", name = "Other"}})
	p.plugin_presets = slice.clone(
		[]model.Plugin_Preset {
			{"fx", "Tape", "", "clap", "dev.sig.fx", PRINT_A, 80},
			{"inst", "Strings", "", "vst3", "0123456789ABCDEF0123456789ABCDEF", PRINT_B, 120},
		},
	)
	p.samples = slice.clone(
		[]model.Sample {
			{id = "drum", name = "Drum", loop_start = 16, loop_end = 80},
			{id = "keys", name = "Keys", kind = model.SOUND_KEYS},
			{id = "m", name = "Score", kind = model.SOUND_MIDI, preset = "inst"},
			{id = "other", name = "Backing"},
		},
	)
	p.patterns = slice.clone(
		[]model.Pattern {
			{id = "main", name = "Verse", length = 96},
			{id = "midi", name = "Melody", length = 96},
			{id = "other", name = "Other", length = 96},
		},
	)
	p.patterns[0].notes = slice.clone(
		[]model.Note{{"d", "drum", 0, 60, 100, 60, ""}, {"k", "keys", 0, 72, 90, 60, ""}},
	)
	p.patterns[0].expression = slice.clone(
		[]model.Expression_Event {
			{"hold", "sustain", "before", 5, 127},
			{"move", "bend", "attack", 20, 12288},
			{"bar", "mod", "after", 8, 9},
		},
	)
	p.patterns[1].notes = slice.clone([]model.Note{{"m", "m", 8, 50, 90, 40, ""}})
	p.patterns[2].notes = slice.clone([]model.Note{{"x", "other", 0, 60, 90, 0, ""}})
	p.clips = slice.clone(
		[]model.Clip {
			{"a", "a", "main", 0, false},
			{"repeat", "a", "main", 96, false},
			{"score", "a", "midi", 0, false},
			{"extra", "a", "other", 10, true},
			{"other", "b", "other", 30, false},
		},
	)
	return p
}

@(test)
channel_print_identity :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p := print_song()
	if !testing.expect_value(t, model.validate(&p), "") {return}
	base, why := model.print_source(&p, "a", "fx")
	if !testing.expect_value(t, why, "") {return}
	// Independent SHA-256 of length-prefixed UTF-8 and LE32 fields.
	testing.expect_value(
		t,
		base.sha256,
		"6926f69569a3565cb0663ea68e38e95fbb82f414f26c87637454f744b41a5290",
	)
	testing.expect(t, base.samples == [model.MAX_ITEMS]bool{0 = true})
	testing.expect(t, base.participants == [model.MAX_ITEMS]bool{0 = true, 1 = true, 2 = true})

	// Changing downstream processing, order in the library or UI names
	// cannot change the pre-insert signal. A silent MIDI score is inert.
	p.name, p.patterns[0].name, p.samples[0].name = "New", "Intro", "Bell"
	p.tracks[0] = {
		id             = "a",
		name           = "Moved",
		gain_db        = -32,
		pan            = 1,
		muted          = true,
		solo           = true,
		midi_channel   = 9,
		output_gain_db = -20,
	}
	p.meter = {4, 4}
	p.plugin_presets[0].name, p.plugin_presets[0].track = "Warm", "b"
	p.patterns[0].notes[0].id, p.clips[0].id = "n", "c"
	p.patterns[0].expression[2].value = 127
	p.patterns[1].notes[0].key += 2
	p.patterns[2].notes[0].velocity -= 7
	p.clips[4].tick += 100
	p.routes = []model.Route{{"a", "b", -3, true}}
	p.effects = []model.Effect{{id = "fx", track = "a", kind = "limiter"}}
	p.automation = []model.Automation_Lane {
		{track = "a", parameter = "pan", points = {{0, -0.5, "step"}}},
	}
	p.samples[0], p.samples[3] = p.samples[3], p.samples[0]
	testing.expect_value(t, model.validate(&p), "")
	next, err := model.print_source(&p, "a", "fx")
	testing.expect_value(t, err, "")
	testing.expect_value(t, next.sha256, base.sha256)
	testing.expect(t, next.samples == [model.MAX_ITEMS]bool{3 = true})
	for i in 0 ..< 18 {
		q := print_song()
		pat := &q.patterns[0]
		switch i {
		case 0:
			q.tempo_milli += 1
		case 1:
			q.meter = {7, 8}
		case 2:
			q.plugin_presets[0].sha256 = PRINT_B
		case 3:
			q.plugin_presets[0].class_id = "dev.sig.other"
		case 4:
			q.clips[1].tick += 1
		case 5:
			q.clips[1].muted = true
		case 6:
			q.clips[3].muted = false
		case 7:
			pat.notes[0], pat.notes[1] = pat.notes[1], pat.notes[0]
		case 8:
			pat.notes[0].key += 1
		case 9:
			pat.notes[1].velocity -= 1
		case 10:
			pat.notes[1].duration -= 1
		case 11:
			pat.expression[0].value = 0
		case 12:
			pat.expression[1].value = 8000
		case 13:
			q.samples[0].loop_start -= 1
		case 14:
			q.samples[0].loop_end += 1
		case 15:
			q.samples[1].kind = ""
		case 16:
			pat.notes[0].sample = "other"
		case 17:
			pat.notes[0].tick += 1
		}
		changed, problem := model.print_source(&q, "a", "fx")
		testing.expectf(
			t,
			problem == "" && changed.sha256 != base.sha256,
			"change %d: %s",
			i,
			problem,
		)
	}
}

@(test)
channel_print_recording :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p := print_song()
	p.patterns[0].notes = []model.Note{{"d", "drum", 0, 60, 100, 0, ""}}
	p.patterns[0].expression = nil
	p.clips = []model.Clip{{"a", "a", "main", 1, false}, {"b", "b", "other", 1, false}}
	p.audio_clips = []model.Audio_Clip {
		{"a", "drum", 48000, 4800, 0, -17, 8, 2383, 499, 998, 0, 4800},
		{"b", "other", 44100, 4410, 0, 0, 23, 2205, 0, 0, 0, 4410},
	}
	p.blends = []model.Blend{{"a", "b", 1, 96, 5}}
	if !testing.expect_value(t, model.validate(&p), "") {return}
	original, why := model.print_source(&p, "a", "fx")
	if !testing.expect_value(t, why, "") {return}
	testing.expect(t, original.samples == [model.MAX_ITEMS]bool{0 = true})
	// The peer contributes its placement clock, never its own PCM.
	p.clips[1].muted = true
	p.audio_clips[1].fade_in = 100
	p.patterns[2].notes[0].velocity = 127
	again, _ := model.print_source(&p, "a", "fx")
	testing.expect_value(t, again, original)
	for i in 0 ..< 8 {
		q := p
		q.audio_clips = slice.clone(p.audio_clips)
		q.blends = slice.clone(p.blends)
		a, b := &q.audio_clips[0], &q.audio_clips[1]
		switch i {
		case 0:
			a.fade_in += 1
		case 1:
			a.fade_start += 1
		case 2:
			a.fade_end -= 1
		case 3:
			b.origin_tick, b.origin_frame = 1, 23
		case 4:
			b.rate, b.start_frame, b.end_frame = 48000, 25, 2400
		case 5:
			q.blends[0].milliseconds += 1
		case 6:
			q.blends[0].from, q.blends[0].to = "b", "a"
		case 7:
			q.blends = nil
		}
		testing.expect_value(t, model.validate(&q), "")
		changed, err := model.print_source(&q, "a", "fx")
		testing.expectf(
			t,
			err == "" && changed.sha256 != original.sha256,
			"recording change %d",
			i,
		)
	}
	p.blends = nil
	split, _ := model.print_source(&p, "a", "fx")
	p.audio_clips[0].end_frame -= 1
	cut, _ := model.print_source(&p, "a", "fx")
	testing.expect(t, cut.sha256 != split.sha256)
	p.audio_clips[0].origin_frame -= 1
	shift, _ := model.print_source(&p, "a", "fx")
	testing.expect(t, shift.sha256 != cut.sha256)
}

@(test)
channel_print_midi :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p := print_song()
	base, _ := model.print_source(&p, "a", "fx")
	h, err := model.freeze_hash(&p, "a", "m")
	if !testing.expect_value(t, err, "") {return}
	p.freezes = []model.Frozen_Lane{{"a", "m", h, PRINT_B, 900, false}}
	wet, why := model.print_source(&p, "a", "fx")
	testing.expect_value(t, why, "")
	testing.expect(t, base.sha256 != wet.sha256 && base.samples == wet.samples)
	p.freezes[0].wav_sha256 = PRINT_A
	changed, _ := model.print_source(&p, "a", "fx")
	testing.expect(t, wet.sha256 != changed.sha256)
	p.tracks[0].midi_channel = 3
	_, why = model.print_source(&p, "a", "fx")
	testing.expect_value(t, why, "reprint, bypass or thaw the stale MIDI lane first")
	p.freezes[0].bypassed = true
	dry, _ := model.print_source(&p, "a", "fx")
	testing.expect_value(t, dry, base)
	p.freezes[0].bypassed = false
	p.clips[2].muted = true
	silent, _ := model.print_source(&p, "a", "fx")
	testing.expect(t, silent.sha256 == base.sha256 && !silent.participants[2])
	p.clips[0].muted, p.clips[1].muted = true, true
	_, why = model.print_source(&p, "a", "fx")
	testing.expect_value(t, why, "no unmuted audio on this source track")
	p.clips[2].muted, p.tracks[0].midi_channel = false, 1
	midi_only, issue := model.print_source(&p, "a", "fx")
	testing.expect_value(t, issue, "")
	testing.expect(
		t,
		midi_only.samples == {} && midi_only.participants == [model.MAX_ITEMS]bool{2 = true},
	)
}

@(test)
channel_print_validation :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p := print_song()
	source, _ := model.print_source(&p, "a", "fx")
	item := model.Channel_Print {
		"a",
		"fx",
		source.sha256,
		PRINT_A,
		PRINT_B,
		model.MAX_FREEZE_FRAMES,
		true,
	}
	p.prints = []model.Channel_Print{item}
	testing.expect_value(t, model.validate(&p), "")
	testing.expect_value(t, model.print_index(&p, "a"), 0)
	testing.expect_value(t, model.print_index(&p, "b"), -1)
	testing.expect(t, model.preset_in_use(&p, "fx"))
	p.plugin_presets[0].class_id = "other"
	testing.expect_value(t, model.validate(&p), "")
	stale, _ := model.print_source(&p, "a", "fx")
	testing.expect(t, stale.sha256 != item.source_sha256)
	other := item
	other.track = "b"
	p.prints = []model.Channel_Print{item, other}
	testing.expect_value(t, model.validate_prints(&p), "")
	for i in 0 ..< 9 {
		bad := item
		switch i {
		case 0:
			bad.track = "absent"
		case 1:
			bad.preset = "absent"
		case 2:
			bad.source_sha256 = ""
		case 3:
			bad.media_sha256 = "abc"
		case 4:
			bad.wav_sha256 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
		case 5:
			bad.frames = 0
		case 6:
			bad.frames += 1
		case 7:
			bad.track = "b"
		case 8:
			bad.frames -= 1
		}
		p.prints[0] = bad
		testing.expectf(t, model.validate(&p) != "", "invalid print %d", i)
	}
	p.prints = make([]model.Channel_Print, model.MAX_PRINTS + 1)
	testing.expect_value(t, model.validate_prints(&p), "too many channel prints")
	p.prints = nil
	testing.expect(t, !model.preset_in_use(&p, "fx"))
	for send in ([2]bool{true, false}) {
		p.routes = []model.Route{{"b", "a", -12, send}}
		p.tracks[1].muted = true
		_, why := model.print_source(&p, "a", "fx")
		testing.expect_value(t, why, "choose a source track without incoming routes")
	}
	p.routes = nil
	for i in 0 ..< 4 {
		q := print_song()
		switch i {
		case 0:
			q.plugin_presets = nil
		case 1:
			q.samples = nil
		case 2:
			q.patterns = nil
		case 3:
			q.tracks = nil
		}
		_, why := model.print_source(&q, "a", "fx")
		testing.expectf(t, why != "", "missing dependency %d", i)
	}
}

@(test)
channel_print_linked :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p := print_song()
	p.patterns = p.patterns[:1]
	p.patterns[0].notes = make([]model.Note, 128)
	for &n, i in p.patterns[0].notes {n = {fmt.aprintf("n%d", i), "keys", i / 2, 50 + i % 16, 80, 2, ""}}
	p.clips = make([]model.Clip, model.MAX_CLIPS)
	for &c, i in p.clips {c = {fmt.aprintf("c%d", i), "a", "main", i * 96, false}}
	testing.expect_value(t, model.validate(&p), "")
	before, err := model.print_source(&p, "a", "fx")
	if !testing.expect_value(t, err, "") {return}
	p.clips[len(p.clips) - 1].tick += 1
	after, why := model.print_source(&p, "a", "fx")
	testing.expect(t, why == "" && before.sha256 != after.sha256)
	if !#config(SIG_PRINT_BENCH, false) {return}
	times: [128]i64
	for i in -8 ..< len(times) {
		start := time.tick_now()
		check, issue := model.print_source(&p, "a", "fx")
		elapsed := time.tick_since(start)
		if !testing.expect(t, issue == "" && check == after) {return}
		if i >= 0 {times[i] = i64(elapsed)}
	}
	slice.sort(times[:])
	fmt.printfln(
		"Print identity 2048 placements × 128 notes, 128 rounds, ns p50/p95/p99 %d/%d/%d",
		times[64],
		times[121],
		times[126],
	)
}
