package main

import "core:fmt"
import "core:math"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:time"
import ma "vendor:miniaudio"
import s "vendor:sdl3"
import "vendor:sdl3/ttf"

@(private = "file")
PROBE_CALLBACK_CAP :: 4096
@(private = "file")
PROBE_VIEW_FRAMES :: 60
@(private = "file")
PROBE_FRAMES :: len(View) * PROBE_VIEW_FRAMES

@(private = "file")
Probe_Stage :: enum {
	Events,
	Resize,
	Draw,
	Present,
}

@(private = "file")
Probe_Frame :: struct {
	view:   View,
	total:  i64,
	stages: [Probe_Stage]i64,
}

// Only the opt-in probe uses this callback. Process the normal project
// path into private scratch, keeping the device output silent throughout.
Probe :: struct {
	rt:      ^Playback,
	scratch: [1024][2]f32,
	times:   [PROBE_CALLBACK_CAP]i64,
	starts:  [PROBE_CALLBACK_CAP]time.Tick,
	frames:  [PROBE_CALLBACK_CAP]u32,
	count:   int,
	total:   int,
}

probe_audio :: proc "c" (device: ^ma.device, output, input: rawptr, frames: u32) {
	start := time.tick_now()
	p := (^Probe)(device.pUserData)
	for &sample in ([^][2]f32)(output)[:frames] {sample = {}}
	for at := 0; at < int(frames); at += len(p.scratch) {
		device_output(p.rt, p.scratch[:min(len(p.scratch), int(frames) - at)])
	}
	p.total += 1
	if p.count < len(p.times) {
		p.times[p.count] = i64(time.tick_since(start))
		p.starts[p.count] = start
		p.frames[p.count] = frames
		p.count += 1
	}
}

// Sorting and reporting only happen after device teardown. Never sort
// paired observations until the interval calculations are complete.
percentiles :: proc(title: string, values: []i64) {
	n := len(values)
	if n == 0 {return}
	slice.sort(values)
	fmt.printfln(
		"%s    n %d    ns    p50 %d    p95 %d    p99 %d    max %d",
		title,
		n,
		values[(n - 1) / 2],
		values[(n * 95 - 1) / 100],
		values[(n * 99 - 1) / 100],
		values[n - 1],
	)
}

interval_error :: proc(previous, current: time.Tick, frames: u32) -> i64 {
	expected := (i64(frames) * 1_000_000_000 + RATE / 2) / RATE
	return i64(time.tick_diff(previous, current)) - expected
}

report_callbacks :: proc(p: ^Probe) {
	jitter, late: [PROBE_CALLBACK_CAP]i64
	lo, hi, over, long := max(u32), u32(0), 0, 0
	for n, i in p.frames[:p.count] {
		lo = min(lo, n)
		hi = max(hi, n)
		if p.times[i] * RATE > i64(n) * 1_000_000_000 {over += 1}
		if i == 0 {continue}
		delta := interval_error(p.starts[i - 1], p.starts[i], p.frames[i - 1])
		jitter[i - 1] = abs(delta)
		late[i - 1] = max(delta, 0)
		if delta * RATE >= i64(p.frames[i - 1]) * 1_000_000_000 {long += 1}
	}
	fmt.printfln(
		"Observed frames %d–%d    callbacks %d (recorded %d)    above nominal duration %d    gaps >= 2 engine blocks %d",
		lo,
		hi,
		p.total,
		p.count,
		over,
		long,
	)
	percentiles("Silent callback", p.times[:p.count])
	percentiles("Callback absolute jitter", jitter[:max(0, p.count - 1)])
	percentiles("Callback excess over period", late[:max(0, p.count - 1)])
}

report_frame :: proc(kind: string, f: Probe_Frame, i: int) {
	fmt.printfln(
		"%s #%d  %v    ns    total %d    events %d    resize %d    draw %d    present %d",
		kind,
		i,
		f.view,
		f.total,
		f.stages[.Events],
		f.stages[.Resize],
		f.stages[.Draw],
		f.stages[.Present],
	)
}

report_frames :: proc(frames: []Probe_Frame) {
	totals: [PROBE_FRAMES]i64
	warm: [View][PROBE_VIEW_FRAMES]i64
	sizes: [View]int
	worst, steady := 0, -1
	for f, i in frames {
		totals[i] = f.total
		if f.total > frames[worst].total {worst = i}
		if i == 0 || f.view != frames[i - 1].view {report_frame("First", f, i); continue}
		warm[f.view][sizes[f.view]] = f.total
		sizes[f.view] += 1
		if steady < 0 || f.total > frames[steady].total {steady = i}
	}
	report_frame("Worst", frames[worst], worst)
	if steady >= 0 {report_frame("Worst warm", frames[steady], steady)}
	percentiles("Hidden frame submission", totals[:len(frames)])
	for view in View {percentiles(fmt.tprintf("Warm %v", view), warm[view][:sizes[view]])}
	for stage in Probe_Stage {
		for f, i in frames {totals[i] = f.stages[stage]}
		percentiles(fmt.tprintf("Frame stage %v", stage), totals[:len(frames)])
	}
}

// A zero period opts out of application-side fixed block conversion for
// the diagnostic. Format and rate conversion still apply at the backend.
@(private = "file")
probe_config :: proc(period: int, p: ^Probe) -> ma.device_config {
	cfg := output_config(period)
	cfg.noFixedSizedCallback = period == 0
	cfg.dataCallback = probe_audio
	cfg.pUserData = p
	return cfg
}

probe :: proc(root: string, period: int) -> int {
	e := Editor {
		root      = root,
		manifest  = fmt.aprintf("%s/project.json", root),
		bars      = 8,
		octave    = 4,
		take_size = 1,
	}
	defer delete(e.manifest)
	defer close_editor(&e)
	if !refresh(&e, true) {fmt.eprintln(string(e.hint[:e.hint_size])); return 1}
	if e.current.plan == nil ||
	   e.current.plan.length == 0 {fmt.eprintln("No playable plan", e.current.problem); return 1}
	if !s.Init({.VIDEO}) {fmt.eprintln(s.GetError()); return 1}
	defer s.Quit()
	if !ttf.Init() {fmt.eprintln(s.GetError()); return 1}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !open_canvas(&c, true) {fmt.eprintln("No renderer", s.GetError()); return 1}
	fmt.printfln(
		"Hidden SDL %s    %dx%d    scale %.1f    revision %d",
		s.GetRendererName(c.renderer),
		c.w,
		c.h,
		c.scale,
		e.current.revision,
	)
	p := new(Probe)
	defer free(p)
	p.rt = &e.rt
	if !start_primer(&e.rt) {fmt.eprintln("Could not start the playback worker"); return 1}
	defer stop_primer(&e.rt)
	cfg := probe_config(period, p)
	device: ma.device
	frames: [PROBE_FRAMES]Probe_Frame
	{
		if r := ma.device_init(nil, &cfg, &device);
		   r != .SUCCESS {fmt.eprintln("Output device unavailable", r); return 1}
		defer ma.device_uninit(&device)
		if device.pContext.backend == .null {fmt.eprintln("No native output device"); return 1}
		fmt.printfln(
			"Silent %v    engine %s at %d Hz    backend period %d at %d Hz",
			device.pContext.backend,
			"variable" if period == 0 else fmt.tprintf("%d", period),
			RATE,
			device.playback.internalPeriodSizeInFrames,
			device.playback.internalSampleRate,
		)
		if period > 0 &&
		   i64(period) * i64(device.playback.internalSampleRate) !=
			   i64(RATE) * i64(device.playback.internalPeriodSizeInFrames) {
			fmt.println(
				"The device and engine periods differ. Fixed callbacks may arrive in batches. Use --probe native to disable batching.",
			)
		}
		e.device = true
		transport_play(&e.rt)
		if r := ma.device_start(&device);
		   r != .SUCCESS {fmt.eprintln("Device start failed", r); return 1}
		for &frame, i in frames {
			free_all(context.temp_allocator)
			view := View(i / PROBE_VIEW_FRAMES)
			e.view = view
			t0 := time.tick_now()
			event: s.Event
			for s.PollEvent(&event) {if event.type == .QUIT {return 1}}
			t1 := time.tick_now()
			if !resize_canvas(&c) {return 1}
			t2 := time.tick_now()
			draw(&c, &e)
			t3 := time.tick_now()
			if !s.RenderPresent(c.renderer) {fmt.eprintln(s.GetError()); return 1}
			t4 := time.tick_now()
			ev := max(i64(0), i64(time.tick_diff(t0, t1)))
			rs := max(i64(0), i64(time.tick_diff(t1, t2)))
			dr := max(i64(0), i64(time.tick_diff(t2, t3)))
			pr := max(i64(0), i64(time.tick_diff(t3, t4)))
			frame = Probe_Frame {
				view = view,
				total = ev + rs + dr + pr,
				stages = {.Events = ev, .Resize = rs, .Draw = dr, .Present = pr},
			}
			time.sleep(8 * time.Millisecond)
		}
	}
	// Device teardown joins the only writer before inspecting timings.
	if p.count == 0 ||
	   sync.atomic_load(&e.rt.frame) == 0 {fmt.eprintln("Transport did not advance"); return 1}
	report_callbacks(p)
	report_frames(frames[:])
	return 0
}

@(test)
probe_device_contract :: proc(t: ^testing.T) {
	p := new(Probe)
	defer free(p)
	for frames in AUDIO_PERIODS {
		cfg := output_config(frames)
		testing.expect(t, cfg.periodSizeInFrames == u32(frames) && !cfg.noFixedSizedCallback)
		testing.expect(t, cfg.sampleRate == RATE && !cfg.coreaudio.allowNominalSampleRateChange)
		fixed := probe_config(frames, p)
		testing.expect(t, fixed.periodSizeInFrames == u32(frames) && !fixed.noFixedSizedCallback)
	}
	native := probe_config(0, p)
	testing.expect(t, native.periodSizeInFrames == 0 && bool(native.noFixedSizedCallback))
	testing.expect(t, native.dataCallback == probe_audio && native.pUserData == p)
	testing.expect(t, !native.coreaudio.allowNominalSampleRateChange)
	input := capture_config(nil)
	testing.expect(t, !input.coreaudio.allowNominalSampleRateChange && input.sampleRate == RATE)
}

@(test)
probe_jitter :: proc(t: ^testing.T) {
	base := time.Tick{}
	testing.expect_value(
		t,
		interval_error(base, time.tick_add(base, time.Duration(1_333_333)), 64),
		i64(0),
	)
	testing.expect_value(
		t,
		interval_error(base, time.tick_add(base, time.Duration(2_000_000)), 128),
		i64(-666_667),
	)
	testing.expect_value(
		t,
		interval_error(base, time.tick_add(base, time.Duration(7_000_000)), 256),
		i64(1_666_667),
	)
}

@(test)
probe_audio_silent_and_bounded :: proc(t: ^testing.T) {
	p := new(Probe)
	defer free(p)
	rt: Playback
	p.rt = &rt
	dev: ma.device
	dev.pUserData = p
	out: [64][2]f32
	for &sample in out {sample = {0.75, -0.5}}

	probe_audio(&dev, &out[0], nil, u32(len(out)))
	for sample in out {
		testing.expect(t, sample[0] == 0 && sample[1] == 0)
	}
	testing.expect_value(t, p.count, 1)
	testing.expect_value(t, p.total, 1)
	testing.expect_value(t, p.frames[0], u32(64))
	testing.expect(t, p.times[0] >= 0)

	// Verify capacity bound does not overflow when total exceeds PROBE_CALLBACK_CAP.
	p.count = PROBE_CALLBACK_CAP
	p.total = PROBE_CALLBACK_CAP
	probe_audio(&dev, &out[0], nil, u32(len(out)))
	testing.expect_value(t, p.count, PROBE_CALLBACK_CAP)
	testing.expect_value(t, p.total, PROBE_CALLBACK_CAP + 1)
}

// Opt-in transport-independent timing. This uses the production callback and
// analyzer, with no device, renderer, writer, filesystem or background jobs.
@(test)
probe_spectrum :: proc(t: ^testing.T) {
	rt := new(Playback)
	defer free(rt)
	taps: [2]^Spectrum_Tap
	for &tap in taps {tap = new(Spectrum_Tap)}
	defer {for tap in taps {free(tap)}}
	rt.scope = taps[0]
	samples: [256][2]f32
	anchor := time.tick_now()
	analyzed, n := 0, 0
	for i in 0 ..< 1875 {
		process(rt, samples[:])
		if (i + 1) * 256 >= (n + 1) * 400 {
			n += 1
			if spectrum_step(
				rt.scope,
				RATE,
				time.tick_add(anchor, time.Duration(i64(n) * 1_000_000_000 / 120)),
			) {analyzed += 1}
		}
	}
	testing.expect(t, n == 1200 && analyzed == 0 && rt.scope.write_seq == 0)
	if !#config(SIG_SCOPE_BENCH, false) {return}
	fmt.printfln(
		"Stopped 10 s · %d writes · %d FFTs · %d repaints",
		rt.scope.write_seq,
		analyzed,
		n,
	)
	for mode in 0 ..< 3 {
		for &x, i in samples {v := f32(math.cos(math.TAU * f64(i) / 32)); x = {v, -v}}

		times: [1024]i64
		rt.scope = nil if mode == 0 else taps[0]
		for &elapsed in times {
			start := time.tick_now()
			for _ in 0 ..< 32 {
				if mode <
				   2 {process(rt, samples[:])} else {spectrum_capture(taps[1], samples[:], true)}
			}
			elapsed = i64(time.tick_since(start)) / 32
		}
		labels := [3]string {
			"Stopped callback without tap",
			"Stopped callback with tap",
			"Capture only (256 frames)",
		}
		percentiles(labels[mode], times[:])
	}
}
