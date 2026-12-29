package main

import "../../src/audio"
import "../../src/files"
import bridge "../../src/monitor"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private)
instrument_wait :: proc(t: ^testing.T, c: ^Capture, done := false) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 5 * time.Second {
		v := capture_poll(c)
		if v.done {return testing.expect(t, done, v.problem)}
		if v.ready && !done {return true}
		time.sleep(time.Millisecond)
	}
	return testing.expect(t, false, "Instrument capture timed out")
}

// Exercise the actual ring consumer, compensated mixer, callback and file
// writer with no plug-in process or audio device. Prime fixture adds native
// inserts, backing impulses and an independent summed track.
@(test)
instrument_capture_audio :: proc(t: ^testing.T) {
	for mode in ([?]string{"playing", "parked", "underrun", "disconnect", "shutdown", "invalid", "expression", "bad-wheel", "no-gates"}) {
		a: vm.Arena
		defer vm.arena_destroy(&a)
		context.allocator = vm.arena_allocator(&a)
		slot := prime_fixture(t, &a, count = 2, live = true)
		if !testing.expect(t, slot != nil && slot.plan.latency > 0) {return}
		rt := new(Playback)
		page := new(bridge.Page)
		root, err := os.mkdir_temp("", "sig-instrument-*", context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer os.remove_all(root)
		c: Capture
		defer capture_close(&c)
		testing.expect(t, instrument_capture_begin(&c, root, rt, slot) != "")
		bridge.connect(&slot.input, page)
		bridge.connect(&rt.monitor, page)
		publish(rt, slot)
		rt.once = true
		click_set(rt, true, -6)
		// A seek queued before the first packet is not yet in rt.frame.
		start := 0 if mode == "playing" else 317
		if mode != "parked" {transport_play(rt)}
		transport_seek(rt, start)
		n := 1111 if mode == "underrun" else 2051
		for &v, i in page.samples[:n] {
			if mode == "playing" && i < 64 {continue}
			v = {0.375, -0.125}
			if i % 41 == 0 {v = {-2, 0.5}}
		}
		page.latency = 512
		keys: bridge.Played_Keys
		for first := 0; first < n; first += bridge.BLOCK {
			events: []bridge.Note
			if first == 0 {
				events = []bridge.Note{{0, 60, 80, 0, 3}, {0, 60, 0, 18, 3}, {0, 65, 77, 127, 16}}
			}
			controls: []bridge.Gesture
			if first == 0 && (mode == "expression" || mode == "bad-wheel") {
				controls = []bridge.Gesture{{0, 0, 0x4f01b3}, {1, 9, 0x0027d3}}
			}
			if first == 0 && mode == "no-gates" {
				events = nil
				controls = []bridge.Gesture{{0, 7, 0x4000e3}}
			}
			bridge.publish_played(page, &keys, u32(first), events, controls)
		}
		if mode == "invalid" {page.played[0].count = bridge.MAX_NOTES + 1}
		if mode == "bad-wheel" {page.played[0].wheels.events[0].first = 64}
		page.write = u32(n)
		if !testing.expect_value(t, instrument_capture_begin(&c, root, rt, slot), "") {return}
		if !instrument_wait(t, &c) {return}
		testing.expect_value(t, sync.atomic_load(&slot.borrows), i32(2))
		testing.expect(t, !os.exists(c.job.path))
		_, pending := instrument_performance(&c)
		testing.expect(t, pending != "")
		out: [2051][2]f32
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			process(rt, out[:17])
			if mode == "parked" {transport_play(rt)} else {transport_stop(rt)}
			process(rt, out[17:])
		}
		v := capture_poll(&c)
		testing.expect_value(t, v.frames, n)
		testing.expect_value(t, c.job.start_frame, start)
		testing.expect(t, v.peak > 0)
		if mode == "playing" {
			// The click is audible even where the instrument alone was silent.
			sound := false
			for sample in out[:17] {sound = sound || sample != {}}
			testing.expect(t, sound)
		}
		path := strings.clone(c.job.path)
		if mode == "disconnect" {instrument_capture_interrupt(&c)}
		if mode == "shutdown" {
			// A final device callback is not required for the join.
			capture_close(&c)
		} else {
			capture_stop(&c)
			instrument_capture_interrupt(&c)
			bridge.connect(&slot.input, nil)
			bridge.connect(&rt.monitor, nil)
			if !instrument_wait(t, &c, true) {return}
			page.played = {}
			v = capture_poll(&c)
			testing.expect_value(t, v.path, path)
			if mode == "underrun" {
				testing.expect(t, strings.contains(v.problem, "underrun"))
			} else if mode == "disconnect" {
				testing.expect(t, strings.contains(v.problem, "interrupted"))
			} else {testing.expect_value(t, v.problem, "")}
			take, issue := instrument_performance(&c)
			if mode == "invalid" {
				testing.expect(t, issue != "" && len(take.notes) == 0)
			} else if mode == "no-gates" {
				testing.expect(t, issue == "" && len(take.notes) == 0 && len(take.gestures) == 1)
				testing.expect(t, c.job.score == {} && !os.exists(score_leaf(path)))
			} else {
				if !testing.expect_value(t, issue, "") ||
				   !testing.expect_value(t, len(take.notes), 2) {return}
				testing.expect(
					t,
					take.frames == n && take.latency == 512 && take.start_frame == start,
				)
				testing.expect_value(
					t,
					take.notes[0],
					bridge.Played_Note{0, 18, 60, 80, 3, false, false},
				)
				testing.expect_value(
					t,
					take.notes[1],
					bridge.Played_Note{127, u32(n - 127), 65, 77, 16, false, true},
				)
			}
			if mode == "expression" || mode == "bad-wheel" {
				mid, read_err := files.read(score_leaf(path), 1 << 16)
				if !testing.expect(t, read_err == "" && c.job.score.notes == 2) {return}
				testing.expect(t, strings.contains(string(mid), "\x00\x93\x3c\x50"))
				if mode == "expression" {
					testing.expect(t, c.job.score.issue == .None && !take.expression_lost)
					testing.expect(
						t,
						strings.contains(
							string(mid),
							"\x00\xb3\x01\x4f\x00\x93\x3c\x50\x09\xd3\x27",
						),
					)
				} else {
					testing.expect(t, c.job.score.issue == .Notes_Only && take.expression_lost)
					e := new(Editor)
					e.recorder.score = c.job.score
					instrument_receipt(e, &Placement{path = path}, "Keys")
					testing.expect(
						t,
						e.report.error &&
						strings.contains(string(e.report.hint[:e.report.hint_size]), "expression"),
					)
					testing.expect(t, !strings.contains(string(mid), "\xd3\x27"))
				}
			}
			capture_close(&c)
		}
		testing.expect(t, slot.tap.current == nil && !slot.tap.writing && slot.borrows == 1)
		data, why := files.read(path, 1 << 16)
		if !testing.expect_value(t, why, "") {return}
		wav, issue := audio.parse_wave(data)
		if !testing.expect_value(t, issue, "") {return}
		if !testing.expect(
			t,
			wav.frames == n && wav.channels == 2 && wav.width == 2 && wav.rate == RATE,
		) {return}
		pcm := ([^][2]i16)(raw_data(wav.data))[:n]
		for v, i in pcm {
			for sample, ch in page.samples[i] {
				ramp := f32(min(i + 1, bridge.RAMP)) / bridge.RAMP
				value := clamp(sample, -1, 1) * audio.CONTROLLER_GAIN * ramp
				if !testing.expect_value(t, v[ch], i16(math.round(value * 32768))) {return}
			}
		}
	}
}

@(test)
instrument_capture_boundaries :: proc(t: ^testing.T) {
	// A ring wrap followed by an overrun or the ten-minute limit keeps
	// only the uninterrupted prefix, with no post-stop writes.
	for capped in ([2]bool{true, false}) {
		j := new(Capture_Job)
		defer free(j)
		j.produced = CAPTURE_LIMIT - 3 if capped else CAPTURE_RING - 2
		j.consumed = j.produced if capped else 1
		base := j.produced
		pcm := [4][2]f32{{1, -1}, {0.5, -0.25}, {0, 0.75}, {1, 1}}
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			instrument_capture_write(j, pcm[:], 4, 0)
			instrument_capture_write(j, pcm[:], 4, 0)
		}
		testing.expect(t, j.stop && j.overrun == !capped && !j.underrun)
		testing.expect_value(t, j.produced, base + 3)
		testing.expect_value(t, j.pcm[2 * (base & (CAPTURE_RING - 1))], i16(32767))
		testing.expect_value(t, j.pcm[2 * ((base + 2) & (CAPTURE_RING - 1)) + 1], i16(24576))
	}
}

// Stop while a callback has acquired the old slot. Detaching the page and
// stopping the device must not require another callback to finish the take.
@(test)
instrument_capture_retirement :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	slot := prime_fixture(t, &a, count = 1, live = true)
	if slot == nil {return}
	root, err := os.mkdir_temp("", "sig-instrument-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	rt := new(Playback)
	p := new(bridge.Page)
	bridge.connect(&slot.input, p)
	bridge.connect(&rt.monitor, p)
	c: Capture
	defer capture_close(&c)
	if !testing.expect_value(t, instrument_capture_begin(&c, root, rt, slot), "") {return}
	if !instrument_wait(t, &c) {return}
	tap := &slot.tap
	j := instrument_tap_acquire(tap)
	defer sync.atomic_store(&tap.writing, false)
	if !testing.expect(t, j == c.job && slot.borrows == 1) {return}
	capture_stop(&c)
	bridge.connect(&slot.input, nil)
	bridge.connect(&rt.monitor, nil)
	start := time.tick_now()
	for sync.atomic_load(&tap.current) != nil && time.tick_since(start) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&tap.current) == nil && !capture_poll(&c).done)
	samples := [1][2]f32{{-1, 1}}
	instrument_capture_write(j, samples[:], 1, 0)
	sync.atomic_store(&tap.writing, false)
	if !instrument_wait(t, &c, true) {return}
	v := capture_poll(&c)
	testing.expect(t, v.path == "" && v.frames == 0 && v.problem != "" && !os.exists(c.job.path))
	take, issue := instrument_job_performance(j)
	testing.expect(t, issue == "" && take.frames == 0 && len(take.notes) == 0)
	capture_close(&c)
	testing.expect(t, slot.borrows == 0 && instrument_tap_acquire(tap) == nil)
}

// A new device must not receive even one sample from the old input.
// Cover both a running instrument and a slot awaiting its successor.
@(test)
instrument_endpoint_change :: proc(t: ^testing.T) {
	for retiring in ([2]bool{false, true}) {
		a: vm.Arena
		defer vm.arena_destroy(&a)
		context.allocator = vm.arena_allocator(&a)
		e := new(Editor)
		old := prime_fixture(t, &a, count = 1, live = true)
		base := prime_fixture(t, &a, count = 1)
		if !testing.expect(t, old != nil && base != nil) {return}
		job := new(Monitor_Job)
		page := new(bridge.Page)
		job.region.page, job.base, job.armed = page, base, old
		e.current = base
		e.monitor = {
			job   = job,
			ready = true,
		}
		if retiring {
			e.monitor.retiring, job.armed = old, new(Snapshot)
			bridge.connect(&job.armed.input, page)
		}
		bridge.connect(&e.rt.monitor, page)
		bridge.connect(&old.input, page)
		publish(&e.rt, old)
		out: [1024][2]f32
		for &frame in page.samples[:len(out)] {frame = {0.3, -0.15}}
		page.write = len(out)
		process(&e.rt, out[:])
		if !testing.expect(t, old.input.warm == bridge.RAMP && old.input.last.x > 0) {return}
		output_quiet(e, false)
		if !testing.expect(
			t,
			e.monitor.stopping && old.input.last == {} && old.input.warm == 0,
		) {return}
		process(&e.rt, out[:])
		for v in out {if !testing.expect(t, v == {}) {return}}
	}
}

// Even a valid transcript can overflow the SMF budget when channel 1 is
// also needed on a separate Typing track. Retry only the notes on disk.
@(test)
instrument_typing_mirror_budget :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	root, err := os.mkdir_temp("", "sig-mirror-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	dir, why := files.open_dir(root)
	if !testing.expect_value(t, why, "") {return}
	defer files.close(dir)
	j := new(Capture_Job)
	j.clock.tempo, j.leaf = 120000, "mirror.wav"
	j.transcript = new(bridge.Transcript)
	j.transcript.expression = new(bridge.Expression_Take)
	page := new(bridge.Page)
	port := bridge.Port {
		current = page,
	}
	keys: bridge.Played_Keys
	wheels: [bridge.BLOCK]bridge.Gesture
	for &g, i in wheels {g = {0, i, 0x35d0}}
	out: [bridge.BLOCK][2]f32
	for _ in 0 ..= bridge.MAX_PLAYED_GESTURES / (2 * bridge.BLOCK) {
		notes: []bridge.Note
		if page.write == 0 {notes = {{0, 60, 90, 127, 0}, {1, 61, 91, 127, 16}}}
		bridge.publish_played(page, &keys, page.write, notes, wheels[:])
		page.write += bridge.BLOCK
		bridge.mix(&port, out[:], 1, transcript = j.transcript)
	}
	frames := int(page.read)
	bridge.finish_performance(j.transcript, 0, frames)
	take, issue := instrument_job_performance(j)
	if !testing.expect(t, issue == "" && len(take.gestures) == frames) {return}
	score := save_take_score(j, dir, frames)
	testing.expect(t, score.issue == .Notes_Only && score.notes == 2)
	data, problem := files.read_child(root, "mirror.mid", 1024)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect(
		t,
		strings.contains(string(data), "\x90\x3c\x5a") &&
		strings.contains(string(data), "\x91\x3d\x5b"),
	)
}
