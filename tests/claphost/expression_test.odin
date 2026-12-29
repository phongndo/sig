package claphost_tests

import m "../../src/monitor"
import h "../../src/pluginhost"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

// Both synth fixtures route three controls on channel 16 to Level.
// Check the parameter queue when an edit and gestures hit the same ID.
// block() forbids allocation throughout the processor call.
@(private)
controller_blocks :: proc(t: ^testing.T, p: ^h.Instance, start: int) {
	samples := new([2][128]f32)
	out := [2][]f32{samples[0][:], samples[1][:]}
	for msg in ([]u32{0x80, 0x7f409f, 0x8001bf, 0x8040ef, 0x0100df, 0x7f07cf}) {
		testing.expect(t, !block(p, out, start, {{midi = msg}}))
	}
	testing.expect(t, !block(p, out, start, {{channel = 16}}))
	events := []h.Event {
		{key = 116, velocity = 127, channel = 15},
		{offset = 2, midi = 0x7f01be}, // unmapped, stale ID on VST3
		{offset = 4, midi = 0x7f01bf},
		{offset = 8, midi = 0x7f7fef},
		{offset = 8, midi = 0x0000df}, // last point at this offset wins
		{offset = 10, midi = 0x4000ef},
		{offset = 11, midi = 0x0001ef}, // bend LSB
		{offset = 15, midi = 0x7f7fef},
		{offset = 16, midi = 0x0000ef},
		{offset = 18, midi = 0x0040df},
	}
	if !testing.expect(t, block(p, out, start, events, {{10, 0.25}})) {return}
	for x, i in out[0] {
		want: f32
		switch {
		case i < 4:
			want = 0.25
		case i < 8:
			want = 1
		case i < 10:
			want = 0
		case i < 11:
			want = 0.5
		case i < 15:
			want = 1.0 / 16384
		case i < 16:
			want = 1
		case i < 18:
			want = 0
		case:
			want = 64.0 / 127
		}
		if !testing.expect_value(t, x, want * 0.5) {return}
	}
	// A new block must not replay old points. An unsupported CLAP port
	// receives notes without fabricated expression, even if the fixture
	// itself could handle MIDI.
	if c := p.clap_instance; c != nil {c.ports.supports_midi = false}
	ignored := u32(0x7f01bf) if p.clap_instance != nil else u32(0x7f01b0)
	if !testing.expect(
		t,
		block(
			p,
			out,
			start + 128,
			{{midi = ignored}, {offset = 3, key = 116, channel = 15}},
			{{10, 0.75}},
		),
	) {return}
	testing.expect_value(t, out[0][2], f32(0.375))
	testing.expect_value(t, out[0][3], f32(0))

}

// Real process, shared timing and note transcript. No device I/O.
@(private)
controller_child :: proc(t: ^testing.T, kind, path, id: string, delayed := false) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	cli, ok := os.lookup_env("SIG_LISTEN_TEST_CLI", context.allocator)
	if !ok || cli == "" {return}
	region: m.Mapping
	created: bool
	if delayed {
		region, created = m.create(128, 100000, {{10, 0.25}})
	} else {
		region, created = m.create(128, 66100, {{10, 0.25}}, meter = {7, 8})
	}
	if !testing.expect(t, created) {return}
	defer m.close(&region)
	p := region.page
	// The first loop edge coincides with CC1 exactly. The native fixtures
	// independently check song time, bar, play/cycle flags and steady time.
	BAR :: 100800000
	port: m.Port
	m.connect(&port, p)
	if !delayed {
		m.publish_motion(p, 0, {BAR + 80, BAR, BAR + 128, true, true})
		m.midi(&port, 0x7f3c9f, 100)
		m.midi(&port, 0x7f01bf, 101)
		m.midi(&port, 0x4000ef, 102)
		m.midi(&port, 0x0000df, 103)
		m.midi(&port, 0x7f01bf, 104)
		m.midi(&port, 0x003c8f, 105)
	}
	root, why := os.mkdir_temp("", "sig-expression-*", context.allocator)
	if !testing.expect(t, why == nil) {return}
	defer os.remove_all(root)
	stage := fmt.aprintf("%s/unused.sigstate", root)
	child, err := os.process_start(
		{command = {cli, "_instrument", m.name(&region), kind, path, id, stage}},
	)
	if !testing.expect(t, err == nil) {return}
	start := time.tick_now()
	for sync.atomic_load(&p.phase) == .Opening && time.tick_since(start) < 5 * time.Second {
		sync.atomic_add(&p.heart, 1)
		time.sleep(time.Millisecond)
	}
	transcript := new(m.Transcript)
	transcript.expression = new(m.Expression_Take)
	// Two blocks of lead. Park the cursor, seek inside an asymmetric
	// loop, then let the song end 44 frames into a processing block.
	steps := [?]m.Motion {
		{frame = BAR + 217},
		{BAR + 257, BAR + 200, BAR + 273, true, true},
		{frame = BAR - 300, end = BAR, playing = true},
	}
	if delayed {
		// No arrangement. The first silent process reported 301 frames
		// latency. Play and release after priming, still parked throughout.
		steps = {}
		m.midi(&port, 0x7f3c90, 100)
		m.midi(&port, 0x003c80, 101)
	}
	for &step, i in steps {
		if sync.atomic_load(&p.phase) != .Playing {break}
		if i == 2 && !delayed {
			// Sustain across EOF. The release 96 frames later must reach
			// the parked span at offset 52 without retrigger or truncation.
			m.midi(&port, 0x7f3c9f, 200)
			m.midi(&port, 0x003c8f, 202)
		}
		discard: [128][2]f32
		m.mix(&port, discard[:], 1, nil, transcript if delayed || i < 2 else nil, &step)
		target := u32(384 + i * 128)
		for sync.atomic_load(&p.write) < target &&
		    sync.atomic_load(&p.phase) == .Playing &&
		    time.tick_since(start) < 5 * time.Second {
			sync.atomic_add(&p.heart, 1)
			time.sleep(time.Millisecond)
		}
	}
	sync.atomic_store(&p.stop, true)
	state, result := os.process_wait(child, 2 * time.Second)
	if result != nil {
		_ = os.process_kill(child)
		_, _ = os.process_wait(child, 2 * time.Second)
	}
	if !testing.expectf(
		t,
		result == nil && state.success && p.write == 640,
		"%s instrument exit %d, processed %d frames",
		kind,
		state.exit_code,
		p.write,
	) {return}
	if delayed {
		testing.expect_value(t, p.latency, u32(301))
		for x, i in p.samples[:640] {
			want: f32 = 0.25 if i >= 557 && i < 605 else 0
			if !testing.expect_value(t, x[0], want) {return}
		}
		m.finish_performance(transcript, 0, 384)
		take, problem := m.performance(transcript)
		if !testing.expect_value(t, problem, "") ||
		   !testing.expect_value(t, len(take.notes), 1) {return}
		testing.expect_value(t, take.latency, 301)
		testing.expect_value(t, take.notes[0], m.Played_Note{256, 48, 60, 127, 0, false, false})
		return
	}
	levels := [6]f32{0.25, 1, 0.5, 0, 1, 0}
	for x, i in p.samples[:256] {
		if !testing.expect_value(t, x[0], levels[i / 48]) {return}
	}
	for x, i in p.samples[512:640] {
		want: f32 = 1 if i < 96 else 0
		if !testing.expect_value(t, x[0], want) {return}
	}
	m.finish_performance(transcript, 0, 256)
	take, problem := m.performance(transcript)
	if !testing.expect_value(t, problem, "") ||
	   !testing.expect_value(t, len(take.notes), 1) {return}
	testing.expect_value(t, take.notes[0], m.Played_Note{0, 240, 60, 127, 15, false, false})
	// These are the input messages sent to the host, before VST mapping.
	expected := [?]m.Played_Gesture {
		{48, 4, 0xbf, 1, 127},
		{96, 4, 0xef, 0, 64},
		{144, 2, 0xdf, 0, 0},
		{192, 2, 0xbf, 1, 127},
	}
	if !testing.expect(t, !take.expression_lost && len(take.gestures) == len(expected)) {return}
	for g, i in take.gestures {testing.expect_value(t, g, expected[i])}
}
