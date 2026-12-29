package main

import "base:intrinsics"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import objc "core:sys/darwin/ObjectiveC"
import "core:testing"
import "core:thread"
import s "vendor:sdl3"
import "vendor:sdl3/ttf"

// Run alone from the pinned shell on macOS with a display attached.
// odin test apps/desktop -out:build/metal-scroll -o:speed -define:SIG_METAL_BENCH=true -define:ODIN_TEST_INLINE=true -define:ODIN_TEST_FANCY=false -define:ODIN_TEST_TRACK_MEMORY=false -define:ODIN_TEST_NAMES=main.metal_scroll
// This measures private SDL packet enqueue to CPU submission in a hidden
// Metal window. It excludes digitizer latency, AppKit and screen scanout.
when #config(SIG_METAL_BENCH, false) {
	#assert(
		testing.INLINE,
		"Run this benchmark on the main thread with -define:ODIN_TEST_INLINE=true",
	)

	@(test)
	metal_scroll :: proc(t: ^testing.T) {measure_metal(t)}
}

@(private = "file", objc_class = "CAMetalLayer")
Scroll_Layer :: struct {
	using _: intrinsics.objc_object,
}

@(private = "file")
measure_metal :: proc(t: ^testing.T) {
	desktop_hints()
	s.SetHintWithPriority("SDL_MAC_BACKGROUND_APP", "1", .OVERRIDE)
	s.SetHintWithPriority("SDL_MAC_REGISTER_ACTIVATION_HANDLERS", "0", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO})) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	dir, err := os.mkdir_temp("", "sig-motion-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	e^ = {
		root       = fmt.aprintf("%s/Motion.sigproj", dir),
		manifest   = fmt.aprintf("%s/Motion.sigproj/project.json", dir),
		owned_root = true,
		bars       = 8,
		base       = 54,
		octave     = 4,
		take_size  = 1,
	}
	defer close_editor(e)
	if !testing.expect(
		t,
		request(e, "studio", `{"name":"Motion","style":"hyperhouse"}`) && refresh(e, true),
	) {return}
	select_clip(e, 0)
	initial_timeline(e)
	c := new(Canvas)
	defer free(c)
	defer close_canvas(c)
	if !testing.expect(t, open_canvas(c, true) && .HIDDEN in s.GetWindowFlags(c.window)) {return}
	mode := s.GetCurrentDisplayMode(s.GetDisplayForWindow(c.window))
	layer := cast(^Scroll_Layer)s.GetRenderMetalLayer(c.renderer)
	// Hidden SDL windows otherwise get a simulated VSync delay after submission.
	// Keep actual CAMetalLayer synchronization, and only override this hidden window.
	if !testing.expect(
		t,
		layer != nil && mode != nil && mode.refresh_rate > 0 && s.SetRenderVSync(c.renderer, 0),
	) {return}
	intrinsics.objc_send(nil, layer, "setDisplaySyncEnabled:", objc.BOOL(true))
	fmt.printfln("hidden metal %dx%d @ %.2fx  %.2fHz", c.w, c.h, c.scale, mode.refresh_rate)
	event := s.RegisterEvents(1)
	if !testing.expect(t, event != 0) {return}
	for continuous in ([2]bool{false, true}) {
		// Sweep through every phase of a display cycle in one second.
		refresh := int(mode.refresh_rate + 0.5)
		for rate, i in ([5]int{60, 120, 240, refresh - 1, refresh + 1}) {
			if i >= 3 && (!continuous || rate <= 5 || rate > 480) {continue}
			for paced in ([2]bool{false, true}) {
				benchmark_scroll_stream(
					t,
					c,
					e,
					event,
					i64(1e9 / f64(mode.refresh_rate)),
					rate,
					continuous,
					paced,
				)
			}
		}
	}
}

// Keep the playhead, meters and DSP running without opening a device.
@(private = "file")
scroll_playback :: proc(rt: ^Playback) {
	out: [128][2]f32
	start := i64(s.GetTicksNS())
	for i := 1; transport_running(rt); i += 1 {
		process(rt, out[:])
		due := start + i64(i * len(out)) * 1_000_000_000 / RATE
		if wait := due - i64(s.GetTicksNS()); wait > 0 {s.DelayNS(u64(wait))}
	}
}

@(private = "file")
Scroll_Source :: struct {
	event:      u32,
	rate, x, y: int,
}

@(private = "file")
scroll_source :: proc(b: ^Scroll_Source) {
	start := i64(s.GetTicksNS()) + 1_000_000
	for i in 0 ..< 2 * b.rate {
		due := start + i64(i) * 1_000_000_000 / i64(b.rate)
		if rem := due - i64(s.GetTicksNS()); rem > 0 {s.DelayPrecise(u64(rem))}
		ev: s.Event
		ev.type = s.EventType(b.event)
		ev.wheel.mouse_x, ev.wheel.mouse_y = f32(b.x), f32(b.y)
		ev.wheel.integer_y = SCROLL_BEGAN if i == 0 else SCROLL_CHANGED
		// Travel down 200 points in one second, then up 100 in one second.
		ev.wheel.y = f32(-20.0 / f64(b.rate)) if i < b.rate else f32(10.0 / f64(b.rate))
		ev.wheel.timestamp = s.GetTicksNS()
		_ = s.PushEvent(&ev)
	}
}

@(private = "file")
benchmark_scroll_stream :: proc(
	t: ^testing.T,
	c: ^Canvas,
	e: ^Editor,
	event: u32,
	period: i64,
	rate: int,
	continuous, paced: bool,
) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.temp_allocator = vm.arena_allocator(&scratch)
	c.wheel = {}
	palette_open(&e.palette)
	list := palette_layout(c, len(command_items(e))).list
	player: ^thread.Thread
	if continuous {
		transport_play(&e.rt)
		player = thread.create_and_start_with_poly_data(&e.rt, scroll_playback)
	}
	defer {
		if player != nil {
			testing.expect(t, transport_position(&e.rt) > 0)
			transport_stop(&e.rt)
			thread.join(player)
			thread.destroy(player)
		}
	}
	for _ in 0 ..< 12 {draw(c, e); s.RenderPresent(c.renderer)}
	source := Scroll_Source{event, rate, list.x + 20, list.y + 12}
	worker := thread.create_and_start_with_poly_data(&source, scroll_source)
	defer thread.destroy(worker)
	defer thread.join(worker)
	age, interval, submit: [1024]i64
	pace: Frame_Pace
	first := i64(s.GetTicksNS())
	last, recent := first, first
	frames, packets, repeats, budgeted := 0, 0, 0, 0
	updates, bundled := 0, 0
	warm :: 10
	for frames < len(age) && packets < rate * 2 && i64(s.GetTicksNS()) - first < 5_000_000_000 {
		free_all(context.temp_allocator)
		start := i64(s.GetTicksNS())
		ev: s.Event
		budget := pace_wait(pace, start)
		if budget > 0 && (continuous || pace.gather) {budgeted += 1}
		wait := budget if continuous else i32(16)
		ok := s.WaitEventTimeout(&ev, wait)
		if !ok && !continuous {pace = {}; continue}
		scrolling := false
		before := packets
		for count := 0; ok; count += 1 {
			scrolling = u32(ev.type) == event
			if scrolling {
				packets += 1
				recent = i64(ev.wheel.timestamp)
				if paced {pace_packet(&pace, ev.wheel.timestamp, true)}
				navigation_wheel(c, e, ev.wheel, {}, .Contact)
			} else {pace = {}}
			if count == 127 {break}
			ok = pace_poll(&ev, pace, wait)
		}
		begin := i64(s.GetTicksNS())
		_ = resize_canvas(c)
		draw(c, e)
		ready := i64(s.GetTicksNS())
		s.RenderPresent(c.renderer)
		end := i64(s.GetTicksNS())
		if paced &&
		   scrolling {pace.period = period; pace_present(&pace, start, ready, end)} else {pace = {}}
		if frames >= warm {
			if packets == before {
				repeats += 1
			} else {
				bundled += packets - before - 1
				age[updates] = end - recent
				updates += 1
			}
		}
		interval[frames], submit[frames] = end - last, end - begin
		last = end
		frames += 1
	}
	if !testing.expect(
		t,
		frames > warm && packets == rate * 2 && abs(e.palette.viewport.offset - 100) < 0.01,
	) {return}
	fmt.printfln(
		"continuous=%v paced=%v %dHz %d packets %d repeats %d bundled %d budgeted %.2f fps",
		continuous,
		paced,
		rate,
		packets,
		repeats,
		bundled,
		budgeted,
		f64(frames) * 1e9 / f64(last - first),
	)
	percentiles("frame", interval[warm:frames])
	percentiles("draw+submit", submit[warm:frames])
	percentiles("latest fresh packet to submit", age[:updates])
}
