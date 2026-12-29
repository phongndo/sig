package main

import "../../src/audio"
import "../../src/model"
import bridge "../../src/monitor"
import "core:math"
import vm "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:testing"

// Simulate a producer one block ahead. A pre-roll tap must be absent,
// while the voice held over the downbeat starts at recorded frame zero.
// The split is inside both the worker block and the device packet.
@(test)
instrument_count_split :: proc(t: ^testing.T) {
	for mode in 0 ..< 4 {
		backing := mode != 0
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		e := new(Editor)
		root, err := os.mkdir_temp("", "sig-lead-*", context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer os.remove_all(root)
		p := model.Project {
			name        = "Pickup",
			tempo_milli = 137231,
			meter       = {7, 8},
			tracks      = []model.Track{{id = "live", name = "Live"}},
		}
		if mode == 2 {
			p.tempo_milli = 120000
			p.tempo_points = []model.Tempo_Point{{480, 60000, 0}}
			if !testing.expect(t, model.index_tempos(model.clock(&p))) {return}
		}
		if mode == 3 {
			p.tempo_milli = 120000
			p.meter_points = []model.Meter_Point{{960, 3, 8, 0}, {2400, 5, 4, 0}}
			if !testing.expect(t, model.index_meters(model.meter_map(&p))) {return}
		}
		if backing {
			p.patterns = []model.Pattern {
				{id = "part", name = "Part", length = 2 * model.bar_ticks(p.meter)},
			}
			p.clips = []model.Clip{{id = "p", pattern = "part", track = "live"}}
		}
		slot := new(Snapshot)
		slot.project = &p
		slot.plan, slot.problem = audio.compile_live(&p, root, RATE, "live")
		if !testing.expect_value(t, slot.problem, "") {return}
		slot.seed, slot.problem = audio.prepare_cursor(slot.plan)
		if !testing.expect_value(t, slot.problem, "") {return}
		e.device, e.current = true, slot
		e.settings.current.recording_count_in_bars = 2
		rt := &e.rt
		publish(rt, slot)
		page := new(bridge.Page)
		bridge.connect(&rt.monitor, page)
		bridge.connect(&slot.input, page)
		c: Capture
		defer capture_close(&c)
		start := 417 if backing else 0
		if mode == 2 {
			// A stale clock may not arm an instrument even when the base
			// tempo matches. Prepare the map before trying again.
			if !testing.expect(
				t,
				instrument_capture_begin(&c, root, rt, slot) != "" && c.job == nil,
			) {return}
			start = 60000 // Tick 1440, 1.25 seconds into this 7/8 pickup.
		}
		if mode == 3 {
			// Map mismatch alone must also reject the instrument clock.
			if !testing.expect(
				t,
				instrument_capture_begin(&c, root, rt, slot) != "" && c.job == nil,
			) {return}
			start = 96017
		}
		transport_seek(rt, start)
		clock, issue := record_prepare(e)
		if !testing.expect(
			t,
			issue == "" && clock.lead.count != nil && clock.lead.waiting.backing == backing,
			issue,
		) {return}
		if mode == 2 {
			// 5280 ticks before zero + 480 at 120 BPM + 960 at 60 BPM.
			testing.expect_value(t, clock.lead.waiting.left, u64(192000))
		}
		if mode == 3 {
			// Tick 3840 is offset 1440 in 5/4. The 7/8 pickup ends
			// at tick 960, so use its last beat at 480, plus 17 frames.
			testing.expect_value(t, clock.lead.waiting.left, u64(84000))
		}
		if !testing.expect_value(
			   t,
			   instrument_capture_begin(&c, root, rt, slot, clock.lead),
			   "",
		   ) ||
		   !instrument_wait(t, &c) {return}
		keys: bridge.Played_Keys
		out: [379][2]f32
		downbeat := len(out) + int(clock.lead.waiting.left)
		if !testing.expect(t, downbeat % len(out) != 0 && downbeat % bridge.BLOCK != 0) {return}
		for int(page.read) <= downbeat + 512 {
			for int(page.write) < int(page.read) + len(out) {
				at := int(page.write)
				events: []bridge.Note
				gestures: []bridge.Gesture
				if at == 0 {
					events = []bridge.Note {
						{0, 48, 80, 0, 2},
						{0, 48, 0, 24, 2},
						{1, 69, 78, 25, 2},
					}
					gestures = []bridge.Gesture{{1, 4, 0x4512e2}, {3, 32, 0x4318e2}}
				}
				bridge.publish_played(page, &keys, page.write, events, gestures)
				for i in 0 ..< bridge.BLOCK {
					sample: f32 = 0.5 if at + i >= downbeat else -0.25
					page.samples[(at + i) % bridge.CAPACITY] = {sample, -sample}
				}
				page.write += bridge.BLOCK
			}
			at := page.read
			device_output(rt, out[:])
			if !testing.expect(t, page.read - at == len(out)) {return}
			song, coherent := bridge.motion_at(page, page.read)
			if !testing.expect(
				t,
				coherent && song.frame == rt.cursor.frame && song.playing == rt.playing,
			) {return}
			if int(page.read) <= downbeat &&
			   !testing.expect(t, sync.atomic_load(&c.job.produced) == 0) {return}
		}
		capture_stop(&c)
		if !instrument_wait(t, &c, true) {return}
		expected := int(page.read) - downbeat
		if !testing.expect_value(t, c.job.problem, "") {return}
		testing.expect_value(t, rt.playing, backing)
		take, msg := instrument_performance(&c)
		if !testing.expect(t, msg == "" && len(take.notes) == 1, msg) {return}
		if !testing.expect(t, len(take.gestures) == 1 && !take.expression_lost) {return}
		testing.expect_value(t, take.gestures[0], bridge.Played_Gesture{0, 0, 0xe2, 24, 67})
		n := take.notes[0]
		testing.expect(
			t,
			n.pitch == 69 &&
			n.start_frame == 0 &&
			int(n.duration_frames) == expected &&
			n.clipped_start &&
			n.clipped_end,
		)
		testing.expect_value(t, take.start_frame, start)
		testing.expect_value(t, take.frames, expected)
		wav, why := os.read_entire_file(c.job.path, context.allocator)
		if !testing.expect(t, why == nil) {return}
		pcm, invalid := audio.parse_wave(wav)
		if !testing.expect(t, invalid == "" && pcm.frames == expected) {return}
		for pair in ([^][2]i16)(raw_data(pcm.data))[:expected] {
			if !testing.expect(
				t,
				pair.x == i16(math.round(0.5 * 32768 * audio.CONTROLLER_GAIN)) &&
				pair.y == -pair.x,
			) {return}
		}
	}
}

// A loop-internal seek, pause, EOF and underrun exercise the callback
// clock against the actual live renderer.
@(test)
instrument_transport :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	slot := prime_fixture(t, &a, count = 2, live = true)
	if !testing.expect(t, slot != nil) {return}
	e := new(Editor)
	e.current = slot
	rt := &e.rt
	p := new(bridge.Page)
	p.write = 193
	bridge.connect(&slot.input, p)
	bridge.connect(&rt.monitor, p)
	publish(rt, slot)
	rt.loop_ticks = u64(4) << 32 | 7 // [100,175)
	transport_play(rt)
	transport_seek(rt, 131)
	monitor_seed_motion(e, p)
	first, valid := bridge.motion_at(p, 0)
	testing.expect(t, valid && first == bridge.Motion{131, 100, 175, true, true})
	tile: [93][2]f32
	for want, i in ([?]int{149, 149, 100, slot.plan.frames}) {
		switch i {
		case 1:
			transport_pause(rt)
		case 2:
			transport_play(rt)
			transport_seek(rt, 157)
		case 3:
			rt.once = true
			transport_seek(rt, slot.plan.frames - 42)
		}
		process(rt, tile[:])
		song, ok := bridge.motion_at(p, p.read)
		testing.expect_value(t, rt.cursor.frame, want)
		testing.expect(t, ok && song.playing == rt.playing && song.frame == rt.cursor.frame)
		if i == 0 {
			testing.expect(t, song.loop && song.start == 100 && song.end == 175)
			ahead, ahead_ok := bridge.motion_at(p, p.write)
			testing.expect(t, ahead_ok && ahead.frame == 174)
		}
	}
	testing.expect(t, !rt.playing && p.read == 193 && p.underruns == 2)
}
