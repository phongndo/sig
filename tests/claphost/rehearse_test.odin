package claphost_tests

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import m "../../src/monitor"
import h "../../src/pluginhost"
import "../../src/session"
import "../../src/store"
import le "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
source_wav :: proc(t: ^testing.T, root, name: string, left: []int) {
	header := audio.header(48000, 2, len(left))
	data := make([]byte, 44 + 4 * len(left))
	copy(data, header[:])
	for x, i in left {
		le.unchecked_put_u16le(data[44 + i * 4:], u16(x))
		le.unchecked_put_u16le(data[46 + i * 4:], u16(-x / 2))
	}
	testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/assets/%s.wav", root, name), data) == nil,
	)
}

@(private = "file")
REHEARSAL_END :: 3 * 161 * 30

// Two live occurrences, one muted copy, unrelated MIDI on a second
// track and a different MIDI sound on the selected track. A stereo
// backing pulse shares the instrument's strip and feeds a second row.
@(private = "file")
rehearsal_song :: proc(t: ^testing.T, root: string) -> []byte {
	if !testing.expect_value(t, store.create(root, "Rehearsal"), "") {return nil}
	pulse := make([]int, REHEARSAL_END)
	for &x, i in pulse {x = 512 + 2 * (i % 317)}
	source_wav(t, root, "pulse", pulse)
	ir: [601]int
	ir[0], ir[600] = 8192, 16384
	source_wav(t, root, "ir", ir[:])
	state := session.create("Rehearsal")
	state.project = {
		name        = "Rehearsal",
		tempo_milli = 100000,
		meter       = {5, 8},
		tracks      = {
			{id = "lead", name = "Lead", output_gain_db = -2, midi_channel = 16},
			{id = "back", name = "Backing"},
			{id = "send", name = "Send", gain_db = -3},
		},
		samples     = {
			{id = "lane", name = "Play", kind = model.SOUND_MIDI},
			{id = "other", name = "Ignore", kind = model.SOUND_MIDI},
			{id = "pulse", name = "Pulse"},
			{id = "ir", name = "Impulse"},
		},
		patterns    = {
			{
				"p",
				"Pattern",
				161,
				{
					{"z", "lane", 160, 116, 127, 0, ""},
					{"a", "lane", 0, 60, 127, 100, ""},
					{"b", "lane", 100, 60, 127, 12, ""},
					{"e", "lane", 7, 64, 127, 50, ""},
					{"d", "other", 0, 62, 127, 161, ""},
				},
				nil,
			},
			{"q", "Backing", 1, {{"drum", "pulse", 0, 60, 127, 0, ""}}, nil},
		},
		clips       = {
			{"c", "lead", "p", 322, false},
			{"silent", "lead", "p", 161, true},
			{"alt", "back", "p", 0, false},
			{"a", "lead", "p", 0, false},
			{"b", "back", "q", 0, false},
			{"u", "lead", "q", 0, false},
		},
		routes      = {{"lead", "send", -3, true}, {"back", "send", -6, true}},
		automation  = {
			{"lead", "gain_db", false, {{0, -3, "linear"}, {330, -6, "step"}}},
			{"lead", "pan", false, {{0, 0.3, "linear"}, {300, -0.5, "step"}}},
		},
		effects     = {
			{id = "lead-fx", track = "lead", kind = "limiter", parameters = {{"lookahead_ms", 1}}},
			{id = "back-fx", track = "back", kind = "limiter", parameters = {{"lookahead_ms", 2}}},
			{
				id = "verb",
				track = "send",
				kind = "convolver",
				asset = "ir",
				parameters = {{"wet", 1}},
			},
			{id = "bus", track = "send", kind = "limiter"},
			{id = "master", kind = "limiter", parameters = {{"true_peak", 1}}},
		},
	}
	keep: store.Validated
	if !testing.expect_value(t, store.save(root, &state, keep = &keep), "") {return nil}
	return keep.manifest
}

// A separate, ordinary graph reads an exact PCM16 oracle instead of the
// instrument. Derive gate values directly, without the note scheduler.
@(private = "file")
rehearsal_reference :: proc(
	t: ^testing.T,
	project: model.Project,
	root: string,
	enabled: bool,
	fade := -1,
	restore := -1,
	change := -1,
) -> [][2]f32 {
	p := project
	pcm := make([]int, REHEARSAL_END + 3)
	if enabled {
		for &tail in pcm[REHEARSAL_END:] {tail = 2048}
		for origin in ([2]int{0, 322 * 30}) {
			for &x in pcm[origin:origin + 112 * 30] {x += 4096}
			for &x in pcm[origin + 7 * 30:origin + 57 * 30] {x += 4096}
			// Both synth fixtures halve key 116 only on channel 16.
			for &x in pcm[origin + 160 * 30:origin + 161 * 30] {x += 2048}
		}
	}
	if fade >= 0 {
		// Gain 3840/32768 lets the independent reference express a 240
		// sample ramp exactly, without quantizing either stereo channel.
		for &x, i in pcm[:REHEARSAL_END] {
			amount := 240 - clamp(i + 1 - fade, 0, 240) + clamp(i + 1 - restore, 0, 240)
			x = x / 2048 * (4096 if i >= change else 8 * amount)
		}
	}
	source_wav(t, root, "oracle", pcm)
	p.samples = make([]model.Sample, 5)
	p.samples[0] = {
		id   = "lane",
		kind = model.SOUND_MIDI,
	}
	p.samples[1] = {
		id   = "other",
		kind = model.SOUND_MIDI,
	}
	p.samples[2] = {
		id = "pulse",
	}
	p.samples[3] = {
		id = "ir",
	}
	p.samples[4] = {
		id = "oracle",
	}
	p.patterns = []model.Pattern {
		p.patterns[1],
		{"test", "Reference", 483, {{"on", "oracle", 0, 60, 127, 0, ""}}, nil},
	}
	p.clips = []model.Clip {
		{"a", "lead", "test", 0, false},
		{"b", "back", "q", 0, false},
		{"u", "lead", "q", 0, false},
	}
	plan, why := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, why, "") {return nil}
	cursor, issue := audio.prepare_cursor(plan)
	if !testing.expect_value(t, issue, "") {return nil}
	out := make([][2]f32, plan.frames)
	audio.process(plan, &cursor, out, false)
	return out
}

@(private)
rehearsal_direct :: proc(
	t: ^testing.T,
	p: ^model.Project,
	root, kind, path, id: string,
	want: [][2]f32,
	wet: u32,
) {
	s, issue := h.plan_rehearsal(p, root, "lead", "lane", m.RATE)
	if !testing.expect_value(t, issue, "") {return}
	inst, why := h.open(kind, path, id, live = true)
	if !testing.expect_value(t, why, "") {return}
	defer h.close(inst)
	problem := h.prepare_listener(s, inst, m.BLOCK, {{10, 0.125}}, wet)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect_value(t, inst.latency, 301)
	if !testing.expect_value(t, s.frames, len(want)) {return}
	for at, calls := 0, 0; at < len(want); calls += 1 {
		if !testing.expect(t, calls < 200) {return}
		block: [2][]f32
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			block, problem = h.listen_block(s, nil, wet)
		}
		if !testing.expect_value(t, problem, "") {return}
		for x, i in block[0] {
			got := [2]f32{x, block[1][i]}
			if !testing.expectf(
				t,
				got == want[at],
				"%s wet %d at %d got %v want %v",
				kind,
				wet,
				at,
				got,
				want[at],
			) {return}
			at += 1
		}
	}
	testing.expect_value(t, h.release_rehearsal(s), "")
}

@(test)
finite_midi_rehearsal :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	tmp, err := os.mkdir_temp("", "sig-rehearsal-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/MIDI rehearsal.sigproj", tmp)
	data := rehearsal_song(t, root)
	if len(data) == 0 {return}
	state, why := store.load(root)
	if !testing.expect_value(t, why, "") {return}
	wet := rehearsal_reference(t, state.project, root, true)
	dry := rehearsal_reference(t, state.project, root, false)
	if !testing.expect(
		t,
		len(wet) > REHEARSAL_END && len(wet) == len(dry) && wet[0] != dry[0] && dry[0] != {},
	) {return}
	expected := fmt.aprintf("%s/exact manifest", tmp)
	if !testing.expect(t, os.write_entire_file(expected, data) == nil) {return}
	cli, child := os.lookup_env("SIG_LISTEN_TEST_CLI", context.allocator)
	for kind in ([2]string{"clap", "vst3"}) {
		fh, ok := acquire_fixture(t, kind)
		if !ok {return}
		defer release_fixture(&fh)
		id := "dev.sig.test.tone" if kind == "clap" else "BA43010274724D0EA6ED32719D412F71"
		rehearsal_direct(t, &state.project, root, kind, fh.path, id, wet, 1000)
		rehearsal_direct(t, &state.project, root, kind, fh.path, id, dry, 0)
		rehearsal_controls(t, &state.project, root, kind, fh.path, id)
		if kind == "clap" {
			rehearsal_direct(
				t,
				&state.project,
				root,
				kind,
				fh.path,
				"dev.sig.test.midi",
				wet,
				1000,
			)
		}
		if child {
			for mode in ([?]Rehearse_Case{.Play, .Stop, .Wrong_Source, .Stale, .Meter}) {
				rehearsal_child(t, cli, root, expected, kind, fh.path, id, wet, mode)
				if testing.failed(t) {return}
			}
		}
	}
}

@(private)
Rehearse_Case :: enum {
	Play,
	Stop,
	Wrong_Source,
	Stale,
	Meter,
}

@(private)
rehearsal_child :: proc(
	t: ^testing.T,
	cli, root, expected, kind, path, id: string,
	want: [][2]f32,
	mode: Rehearse_Case,
	print_mix := true,
) {
	region, ok := m.create(128, 100000, {{10, 0.125}}, audition = true, meter = {5, 8})
	if !testing.expect(t, ok) {return}
	defer m.close(&region)
	p := region.page
	name := "pulse" if mode == .Wrong_Source else "lane"
	if mode == .Meter {p.meter = {4, 4}}
	invalid := mode != .Play && mode != .Stop
	// A non-module proves project and source validation precede loading.
	module := expected if invalid else path
	args := []string {
		cli,
		"_rehearse",
		m.name(&region),
		kind,
		module,
		id,
		root,
		"lead",
		"1" if mode == .Stale else "0",
		expected,
		name,
		"",
	}
	command := args[:len(args) - 1]
	if mode == .Play {
		stage := fmt.aprintf("%s/%s.sigstate", root, kind)
		inst, why := h.open(kind, path, id)
		if !testing.expect_value(t, why, "") {return}
		_, issue := h.save_state(inst, {{10, 0.125}}, stage)
		h.close(inst)
		if !testing.expect_value(t, issue, "") {return}
		p.initial_count = 0
		args[len(args) - 1] = stage
		command = args
	}
	child, err := os.process_start({command = command})
	if !testing.expect(t, err == nil) {return}
	done := false
	defer if !done {
		_ = os.process_kill(child)
		_, _ = os.process_wait(child, 2 * time.Second)
	}
	start := time.tick_now()
	at := 0
	for {
		if !testing.expect(
			t,
			time.tick_since(start) < 8 * time.Second,
			"Rehearsal timed out",
		) {return}
		sync.atomic_add(&p.heart, 1)
		if sync.atomic_load(&p.phase) == .Playing && !sync.atomic_load(&p.stop) {
			head := int(sync.atomic_load(&p.write))
			if !testing.expect(
				t,
				!invalid &&
				int(p.total) == len(want) &&
				p.latency == 301 &&
				head >= at &&
				head <= len(want) &&
				head - at <= m.CAPACITY,
			) {return}
			if mode == .Stop {sync.atomic_store(&p.stop, true)} else {
				end := min(head, at + 193)
				for i in at ..< end {
					got := p.samples[i & (m.CAPACITY - 1)]
					if !testing.expectf(
						t,
						got == want[i],
						"%s worker frame %d got %v want %v",
						kind,
						i,
						got,
						want[i],
					) {return}
				}
				at = end
				sync.atomic_store(&p.read, u32(at))
			}
		}
		state, result := os.process_wait(child, 0)
		if result == .Timeout {time.sleep(time.Millisecond); continue}
		done = result == nil
		msg := strings.trim_right(string(p.error[:]), "\x00")
		if invalid {
			testing.expect(t, done && !state.success && p.phase == .Failed && p.write == 0)
			expected_error :=
				"Select a MIDI-only sound" if mode == .Wrong_Source else "Project changed. Reopen Plug-ins."
			testing.expect_value(t, msg, expected_error)
		} else {
			testing.expectf(
				t,
				done && state.success && p.phase == .Stopped,
				"%s %v exit %d: %s",
				kind,
				mode,
				state.exit_code,
				msg,
			)
			testing.expect_value(t, at, len(want) if mode == .Play else 0)
			if mode == .Stop {testing.expect(t, p.stop && p.write > 0 && int(p.write) < len(want))}
			if mode == .Play && !testing.failed(t) {
				rehearsal_print(t, cli, root, kind, path, id, want, print_mix)
			}
		}
		return
	}
}

@(test)
rehearsal_limits :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	notes := make([]model.Note, 449)
	for &note, i in notes {note = {fmt.aprintf("n%d", i), "lane", 0, i % 100, 127, 1, ""}}
	p := model.Project {
		tempo_milli = 120000,
		meter       = {5, 8},
		tracks      = {{id = "lead"}, {id = "bus"}},
		samples     = {{id = "lane", kind = model.SOUND_MIDI}},
		patterns    = {{"p", "Part", 2, notes[:1], nil}},
		clips       = {{"c", "lead", "p", 0, true}},
	}
	check :: proc(t: ^testing.T, p: ^model.Project, want: string) {
		_, why := h.plan_rehearsal(p, "", "lead", "lane", m.RATE)
		testing.expect_value(t, why, want)
	}
	check(t, &p, "No unmuted notes on this MIDI lane")
	p.clips[0].muted = false
	p.tracks[0].midi_channel = 17
	check(t, &p, "Invalid MIDI channel")
	p.tracks[0].midi_channel = 16
	{
		fh, ok := acquire_fixture(t, "vst3")
		if !ok {return}
		defer release_fixture(&fh)
		s, why := h.plan_rehearsal(&p, "", "lead", "lane", m.RATE)
		if !testing.expect_value(t, why, "") {return}
		inst, err := h.open("vst3", fh.path, "BA43010274724D0EA6ED32719D412F71", live = true)
		if !testing.expect_value(t, err, "") {return}
		defer h.close(inst)
		inst.vst_instance.note_channels = 1
		testing.expect_value(
			t,
			h.prepare_listener(s, inst, m.BLOCK, nil, 1000),
			"Instrument does not support this track’s MIDI channel",
		)
		testing.expect_value(t, inst.rate, 0)
	}
	p.tracks[0].midi_channel = 0
	p.tracks[0].muted = true
	check(t, &p, "MIDI track is muted")
	p.tracks[0].muted = false
	p.tracks[1].solo = true
	p.routes = {{"bus", "lead", 0, false}}
	check(t, &p, "Solo excludes this MIDI lane")
	p.tracks[1].solo = false
	p.tracks[1].muted = true
	p.routes = {{"lead", "bus", 0, false}}
	check(t, &p, "MIDI track has no active route to Master")
	p.routes = nil
	p.patterns[0].length = 1_152_001
	check(t, &p, "Rehearsal exceeds 10 minutes")
	p.patterns[0].length = 2
	p.patterns[0].notes = notes
	check(t, &p, "More than 448 MIDI events at one frame")
	p.patterns[0].notes = notes[:448]
	check(t, &p, "")
	{
		// MIDI 1.0 cannot identify overlapping gates of the same pitch.
		fh, ok := acquire_fixture(t, "clap")
		if !ok {return}
		defer release_fixture(&fh)
		s, why := h.plan_rehearsal(&p, "", "lead", "lane", m.RATE)
		if !testing.expect_value(t, why, "") {return}
		inst, err := h.open("clap", fh.path, "dev.sig.test.midi", live = true)
		if !testing.expect_value(t, err, "") {return}
		defer h.close(inst)
		testing.expect_value(
			t,
			h.prepare_listener(s, inst, m.BLOCK, nil, 1000),
			"Overlapping pitches need an instrument with note IDs",
		)
	}
	// 128 repeated two-tick chords. Each 128-frame packet must shrink
	// before its 449th edge and preserve every same-pitch retrigger.
	for &note in notes[128:256] {note.tick = 1}
	p.patterns[0].notes = notes[:256]
	p.clips = make([]model.Clip, 257)
	for &clip, i in p.clips {clip = {fmt.aprintf("c%d", i), "lead", "p", 2 * i, false}}
	check(t, &p, "MIDI lane exceeds 65536 notes including repeats")
	p.clips = p.clips[:128]
	for kind in ([2]string{"clap", "vst3"}) {
		fh, ok := acquire_fixture(t, kind)
		if !ok {return}
		defer release_fixture(&fh)
		id := "dev.sig.test.tone" if kind == "clap" else "BA43010274724D0EA6ED32719D412F71"
		s, why := h.plan_rehearsal(&p, "", "lead", "lane", m.RATE)
		if !testing.expect_value(t, why, "") {return}
		inst, err := h.open(kind, fh.path, id, live = true)
		if !testing.expect_value(t, err, "") {return}
		defer h.close(inst)
		if !testing.expect_value(
			t,
			h.prepare_listener(s, inst, 128, {{10, 0.015625}}, 1000),
			"",
		) {return}
		if !testing.expect_value(t, s.frames, 6400) {return}
		page := new(m.Page)
		for at := 0; at < s.frames; {
			block: [2][]f32
			{
				context.allocator, context.temp_allocator =
					mem.panic_allocator(), mem.panic_allocator()
				block, why = h.listen_block(s, nil, 1000)
			}
			if !testing.expect(
				t,
				why == "" && len(block[0]) > 0 && len(block[0]) < 128,
				why,
			) {return}
			for x, i in block[0] {
				if !testing.expectf(
					t,
					x == 2 && block[1][i] == -1,
					"%s %d expected 2/-1 got %g/%g",
					kind,
					at,
					x,
					block[1][i],
				) {return}
				page.samples[at] = {x, block[1][i]}
				at += 1
			}
		}
		// Keep float headroom to the last consumer. The device bridge
		// clamps only after the whole mixer has had a chance to attenuate.
		page.write = u32(s.frames)
		port := m.Port {
			current = page,
		}
		out: [128][2]f32
		m.mix(&port, out[:], 1)
		testing.expect_value(t, out[127], [2]f32{1, -1})
		testing.expect_value(t, h.release_rehearsal(s), "")
		buf: [2][128]f32
		problem := h.process_instrument(
			inst,
			{},
			{buf[0][:], buf[1][:]},
			nil,
			nil,
			inst.next_frame,
			120,
			{meter = {5, 8}},
		)
		testing.expect_value(t, problem, "")
		testing.expect_value(t, buf, [2][128]f32{})
	}
}

// Wet changes apply to the compensated instrument only. A parameter edit
// reaches an earlier stage and therefore incurs the plug-in delay too.
@(private = "file")
rehearsal_controls :: proc(t: ^testing.T, p: ^model.Project, root, kind, path, id: string) {
	s, issue := h.plan_rehearsal(p, root, "lead", "lane", m.RATE)
	if !testing.expect_value(t, issue, "") {return}
	inst, why := h.open(kind, path, id, live = true)
	if !testing.expect_value(t, why, "") {return}
	defer h.close(inst)
	problem := h.prepare_listener(s, inst, 128, {{10, 3840.0 / 32768}}, 1000)
	if !testing.expect_value(t, problem, "") {return}
	got := make([][2]f32, s.frames)
	fade, restore, change := -1, -1, -1
	wet := u32(1000)
	for at, calls := 0, 0; at < s.frames; calls += 1 {
		if !testing.expect(t, calls < 200) {return}
		settings: []h.Setting
		if at > 383 && fade < 0 {
			fade = at + s.mix.latency
			wet = 0
		} else if at > 1800 && restore < 0 {
			restore = at + s.mix.latency
			wet = 1000
		} else if at > 3100 && change < 0 {
			change = at + s.mix.latency + 301
			settings = {{10, 0.25}}
		}
		block: [2][]f32
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			block, problem = h.listen_block(s, settings, wet)
		}
		if !testing.expect_value(t, problem, "") {return}
		for x, i in block[0] {got[at] = {x, block[1][i]}; at += 1}
	}
	want := rehearsal_reference(t, p^, root, true, fade, restore, change)
	if !testing.expect_value(t, len(got), len(want)) {return}
	for sample, i in got {
		if !testing.expectf(
			t,
			sample == want[i],
			"%s ramp %d/%d edit %d frame %d got %v want %v",
			kind,
			fade,
			restore,
			change,
			i,
			sample,
			want[i],
		) {return}
	}
}

// Print with exactly the snapshot used by the child and compare every
// PCM16 value with the independent stereo reference just heard over IPC.
@(private = "file")
rehearsal_print :: proc(
	t: ^testing.T,
	cli, root, kind, path, id: string,
	want: [][2]f32,
	in_mix: bool,
) {
	dst := fmt.aprintf("%s/%s.wav", root, kind)
	stage := fmt.aprintf("%s/%s.sigstate", root, kind)
	args := []string {
		cli,
		kind,
		"bounce",
		path,
		"--project",
		root,
		"--track",
		"lead",
		"--lane",
		"lane",
		"--expected-revision",
		"0",
		"--plugin-id",
		id,
		"--state",
		stage,
		"--output",
		dst,
		"--json",
		"--in-mix",
	}
	command := args
	if !in_mix {command = command[:len(args) - 1]}
	status, stdout, stderr, err := os.process_exec({command = command}, context.allocator)
	if !testing.expectf(
		t,
		err == nil && status.success,
		"%s: %s %s",
		kind,
		string(stdout),
		string(stderr),
	) {return}
	pcm, why := files.read(dst, 44 + 4 * len(want))
	if !testing.expect_value(t, why, "") ||
	   !testing.expect_value(t, len(pcm), 44 + 4 * len(want)) {return}
	for sample, i in want {
		for x, ch in sample {
			q := i16(clamp(math.round(f64(x) * 32768), -32768.0, 32767.0))
			got := i16(le.unchecked_get_u16le(pcm[44 + 4 * i + 2 * ch:]))
			if !testing.expectf(
				t,
				got == q,
				"%s print %d/%d: got %d want %d",
				kind,
				i,
				ch,
				got,
				q,
			) {return}
		}
	}
}
