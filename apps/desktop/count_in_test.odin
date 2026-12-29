package main

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "core:fmt"
import "core:os"
import "core:testing"
import ma "vendor:miniaudio"
import s "vendor:sdl3"

@(test)
count_in_clock :: proc(t: ^testing.T) {
	// Different input and output quanta, fractional BPM, odd meter,
	// and an odd-sized block spanning the start of the take.
	tempo :: 137231
	signature := model.Meter{7, 8}
	beat, bar := model.beat_ticks(signature), model.bar_ticks(signature)
	length := model.frame(2 * bar, tempo, RATE)
	music := model.Project {
		tempo_milli = tempo,
		meter       = signature,
	}
	plan := audio.Plan {
		rate        = RATE,
		tempo_milli = tempo,
		beat_ticks  = beat,
		bar_ticks   = bar,
		length      = length,
		frames      = length,
	}
	e := new(Editor)
	defer free(e)
	e.device = true
	e.settings.current.recording_count_in_bars = 2
	e.current = &Snapshot{plan = &plan, project = &music}
	rt := &e.rt
	publish(rt, e.current)
	click_set(rt, false, 0)
	clock, why := record_prepare(e)
	if !testing.expect_value(t, why, "") {return}
	testing.expect(t, clock.lead.waiting.backing && clock.lead.waiting.left == u64(length))
	j := new(Capture_Job)
	defer free(j)
	j.clock = clock
	d := ma.device {
		pUserData = j,
	}
	d.capture.channels = 3
	buf: [547][3]i16
	out := make([][2]f32, length + 17)
	want := make([][2]f32, len(out))
	defer delete(out)
	defer delete(want)
	device_output(rt, out[:64])
	testing.expect(t, silent_click_buffer(out[:64]) && !transport_running(rt))
	for at := 0; at < length + 17; {
		n := min(len(buf), length + 17 - at)
		for &v, i in buf[:n] {
			// No count-in leakage. The channel stride must also survive the split.
			k := i16(at + i - length + 1)
			v = {k, -k, 32767} if k > 0 && at + i >= length else {-32768, -32768, -32768}
		}
		capture_data(&d, nil, &buf[0], u32(n))
		at += n
		if at <= length {testing.expect(t, j.produced == 0 && j.peak == 0 && !j.stop)}
	}
	testing.expect(
		t,
		j.skipped == length && j.produced == 17 && j.peak == 17 && j.start_frame == 0,
	)
	for i in 0 ..< 17 {
		testing.expect(t, j.pcm[i * 2] == i16(i + 1) && j.pcm[i * 2 + 1] == -i16(i + 1))
	}
	click_span(want[:length], 0, tempo, RATE, 1, beat, bar)
	for first := 0; first < length - 9; {
		n := min(length - 9 - first, 173)
		device_output(rt, out[first:first + n])
		first += n
	}
	testing.expect(t, !transport_running(rt) && rt.click.count.state.left == 9)
	device_output(rt, out[length - 9:])
	testing.expect(t, rt.click.count.state.phase == .Started && transport_running(rt))
	testing.expect_value(t, transport_position(rt), 17)
	testing.expect_value(t, click_view(rt), Click_View{false, 0})
	for got, i in out {
		if got != want[i] {testing.expect_value(t, got, want[i]); break}
	}
	// A second recording during playback bypasses the stopped preference.
	rolling, problem := record_prepare(e)
	testing.expect(t, problem == "" && rolling.lead.count == nil)
}

@(test)
count_in_pending_tempo :: proc(t: ^testing.T) {
	// Publish the new tempo immediately before Record. A normal paused
	// transport would transfer frame 24,017 to 48,034 on the next block.
	for in_flight in ([2]bool{false, true}) {
		e := new(Editor)
		defer free(e)
		e.device = true
		e.settings.current.recording_count_in_bars = 1
		rt := &e.rt
		old := audio.Plan {
			tempo_milli = 120000,
			rate        = RATE,
			length      = 96000,
			frames      = 96000,
		}
		slow := audio.Plan {
			tempo_milli = 60000,
			rate        = RATE,
			length      = 192000,
			frames      = 192000,
		}
		publish(rt, &Snapshot{plan = &old})
		transport_seek(rt, 24017)
		out: [257][2]f32
		device_output(rt, out[:])
		music := model.Project {
			tempo_milli = slow.tempo_milli,
		}
		e.current = &Snapshot{plan = &slow, project = &music}
		if !in_flight {publish(rt, e.current)}
		clock, why := record_prepare(e)
		if !testing.expect_value(t, why, "") {return}
		testing.expect(t, clock.lead.frame == 24017 && clock.lead.waiting.backing)
		// Exercise the same state as a callback which already claimed the
		// publication but has yet to transfer the old cursor at arm time.
		if in_flight {publish(rt, e.current)}
		click_arm(clock.anchor, clock.before, clock.lead.frame, clock.tempo, clock.meter)
		if !testing.expect(t, count_activate(clock.lead)) {return}
		device_output(rt, out[:])
		if in_flight {
			testing.expect(t, rt.click.count.state.phase == .Failed && !transport_running(rt))
			continue
		}
		for left := int(clock.lead.waiting.left) - len(out); left > 0; left -= len(out) {
			device_output(rt, out[:min(left, len(out))])
		}
		device_output(rt, out[:])
		testing.expect(t, rt.click.count.state.phase == .Started && transport_running(rt))
		testing.expect_value(t, rt.frame, 24017 + len(out))
	}
}

@(test)
count_in_cancel :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-count-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	rt := new(Playback)
	defer free(rt)
	j := new(Capture_Job)
	defer free(j)
	j.root, j.leaf = dir, "Cancelled.wav"
	j.clock = {
		frame  = &rt.frame,
		anchor = &rt.click.anchor,
		tempo  = 120000,
		meter  = {4, 4},
	}
	j.clock.lead = count_begin(rt, 1, 0, 120000, {4, 4}, false)
	d := ma.device {
		pUserData = j,
	}
	d.capture.channels = 1
	input: [32]i16
	out: [32][2]f32
	capture_data(&d, nil, &input, 32)
	device_output(rt, out[:])
	testing.expect(t, !silent_click_buffer(out[:]))
	c := Capture {
		job = j,
	}
	capture_stop(&c)
	click_record_stop(rt)
	device_output(rt, out[:])
	testing.expect(t, silent_click_buffer(out[:]) && !transport_running(rt))
	// Even if the input clock was ahead, cancellation discards the stage.
	j.produced = 17
	why := capture_save(j, proc(j: ^Capture_Job, w: ^files.Writer) -> string {return ""})
	testing.expect(
		t,
		why == "" && !j.published && !os.exists(fmt.tprintf("%s/recordings/Cancelled.wav", dir)),
	)
	old := j.clock.lead
	count_reset(rt)
	next := count_begin(rt, 1, 0, 120000, {4, 4}, false)
	count_cancel(old)
	testing.expect(t, !count_activate(old) && count_activate(next))
	transport_seek(rt, 141)
	device_output(rt, out[:])
	testing.expect(t, rt.click.count.state.phase == .Failed && !transport_running(rt))
	testing.expect_value(t, transport_position(rt), 141)
}

@(test)
count_in_placement :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	music := model.Project {
		tempo_milli = 120000,
	}
	plan := audio.Plan {
		rate        = RATE,
		tempo_milli = 120000,
		frames      = 96000,
		length      = 96000,
	}
	e.current = &Snapshot{project = &music, plan = &plan}
	rt := &e.rt
	plain, why := record_prepare(e)
	testing.expect(t, why == "" && plain.lead.count == nil)
	e.settings.current.recording_count_in_bars = 1
	_, problem := record_prepare(e)
	testing.expect(t, problem != "" && rt.click.count.state.phase == .Off)
	e.device = true
	rt.loop_ticks = u64(model.PPQ) << 32 | u64(2 * model.PPQ)
	loop, msg := record_prepare(e)
	testing.expect(t, msg == "" && loop.lead.frame == 24000 && transport_position(rt) == 24000)
	count_cancel(loop.lead)
	testing.expect(t, !count_activate(loop.lead))
	count_reset(rt)
	// Empty project, microphone-only take at the parked frame.
	e.current.plan = nil
	rt.loop_ticks = 0
	click_set(rt, true, 0)
	transport_seek(rt, 24017)
	free_take, empty_error := record_prepare(e)
	testing.expect(
		t,
		empty_error == "" && free_take.lead.frame == 24017 && !free_take.lead.waiting.backing,
	)
	j := new(Capture_Job)
	defer free(j)
	j.clock = free_take
	d := ma.device {
		pUserData = j,
	}
	d.capture.channels = 1
	input: [33]i16
	input[32] = 171
	out: [500][2]f32
	capture_data(&d, nil, &input, 32)
	device_output(rt, out[:])
	want: [500][2]f32
	click_span(want[:], 24017, 120000, RATE, transmute(f32)rt.click.count.gain)
	testing.expect(t, out == want)
	for _ in 1 ..< 192 {device_output(rt, out[:])}
	testing.expect(t, rt.click.count.state.phase == .Started && !transport_running(rt))
	// No backing plan can supply the post-count click position here.
	device_output(rt, out[:])
	testing.expect(t, out == want && out[0].x != 0)
	for _ in 1 ..< 3000 {capture_data(&d, nil, &input, 32)}
	capture_data(&d, nil, &input[32], 1)
	testing.expect(t, j.produced == 1 && j.pcm[0] == 171 && j.start_frame == 24017)
}

@(private)
verify_count_footer :: proc(t: ^testing.T, c: ^Canvas) {
	e := new(Editor)
	defer free(e)
	project := model.Project {
		tempo_milli = 120000,
		meter       = {7, 8},
	}
	e.current = &Snapshot{project = &project}
	e.device = true
	e.settings.current.recording_count_in_bars = 2
	clock, why := record_prepare(e)
	if !testing.expect_value(t, why, "") {return}
	j := new(Capture_Job)
	defer free(j)
	j.clock = clock
	e.recorder.input.job = j
	e.recorder.base = e.current
	r := clock.lead.waiting
	r.phase = .Counting
	// The bar number, beat number and pulse rail remain in fixed cells.
	for beat in 0 ..< 14 {
		r.left = u64((14 - beat) * 12000)
		e.rt.click.count.state = r
		record_footer(c, e)
		surf := s.RenderReadPixels(c.renderer, nil)
		if !testing.expect(t, surf != nil) {return}
		for i in 0 ..< 7 {
			ink := c.theme.accent if i == beat % 7 else c.theme.keyline
			testing.expect(
				t,
				pixel_matches(surf, i32(236 + i * 130 / 7 + 2), i32(c.h - FOOT + FOOT / 2), ink),
			)
		}
		s.DestroySurface(surf)
	}
}
