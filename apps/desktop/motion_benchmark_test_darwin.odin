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
// SIG_METAL_EDITS=1 just bench-metal isolates pending saves during continuous redraw.
// Measure private SDL packets from enqueue to RenderPresent return in a
// hidden Metal window. Excludes digitizer, AppKit and screen scanout.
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
	event := s.RegisterEvents(3)
	if !testing.expect(t, event != 0) {return}
	period := i64(1e9 / f64(mode.refresh_rate))
	if os.get_env("SIG_METAL_EDITS", context.temp_allocator) == "1" {
		e.writes.enabled = true
		// Simulate near-refresh trackpad input. Change the initial phase
		// so an edit is not always queued at the same display boundary.
		refresh := int(mode.refresh_rate + 0.5)
		if !testing.expect(t, refresh >= 30 && refresh <= 360) {return}
		offsets := [3]int{0, -1, 1}
		for phase in 0 ..< 9 {
			rate := refresh + offsets[phase % 3]
			benchmark_scroll_stream(
				t,
				c,
				e,
				event,
				period,
				rate,
				true,
				true,
				delay = i64(phase) * period / 9,
				editing = true,
			)
		}
		return
	}
	for continuous in ([2]bool{false, true}) {
		// Sweep through every phase of a display cycle in one second.
		refresh := int(mode.refresh_rate + 0.5)
		for rate, i in ([5]int{60, 120, 240, refresh - 1, refresh + 1}) {
			if i >= 3 && (!continuous || rate <= 5 || rate > 480) {continue}
			for paced in ([2]bool{false, true}) {
				benchmark_scroll_stream(t, c, e, event, period, rate, continuous, paced)
			}
		}
	}
	// Change the nominal launch phase relative to the last warm-up present.
	// This is not a hardware display timestamp.
	for third in 1 ..= 2 {
		for paced in ([2]bool{false, true}) {
			benchmark_scroll_stream(
				t,
				c,
				e,
				event,
				period,
				120,
				true,
				paced,
				delay = i64(third) * period / 3,
			)
		}
	}
	benchmark_scroll_stream(t, c, e, event, period, 120, false, true, kind = .Glide)
	for legacy in ([2]bool{true, false}) {
		benchmark_scroll_stream(
			t,
			c,
			e,
			event,
			period,
			120,
			false,
			true,
			kind = .Grab,
			legacy = legacy,
		)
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
Scroll_Trace :: enum {
	Sweep,
	Glide,
	Grab,
}

@(private = "file")
Scroll_Source :: struct {
	event:             u32,
	rate, x, y, total: int,
	kind:              Scroll_Trace,
	start:             i64,
}

@(private = "file")
SCROLL_GRAB :: 48

@(private = "file")
scroll_source :: proc(b: ^Scroll_Source) {
	for i in 0 ..< b.total {
		due := b.start + i64(i) * 1_000_000_000 / i64(b.rate)
		if rem := due - i64(s.GetTicksNS()); rem > 0 {s.DelayPrecise(u64(rem))}
		if b.kind == .Grab && i == SCROLL_GRAB {
			// A private marker, never a window keyboard event.
			key: s.Event
			key.type = s.EventType(b.event + 2)
			key.common.timestamp = s.GetTicksNS()
			_ = s.PushEvent(&key)
		}
		ev: s.Event
		ev.type = s.EventType(b.event)
		ev.wheel.mouse_x, ev.wheel.mouse_y = f32(b.x), f32(b.y)
		ev.wheel.integer_y = SCROLL_BEGAN if i == 0 else SCROLL_CHANGED
		if b.kind == .Sweep {
			// Travel down 200 points in one second, then up 100 in one second.
			ev.wheel.y = f32(-20.0 / f64(b.rate)) if i < b.rate else f32(10.0 / f64(b.rate))
		} else if i < 12 {
			ev.wheel.y = -0.2
		} else {
			// 12 two-point samples, then 108 progressively smaller momentum packets.
			fraction := f32(b.total - i) / 108
			ev.type = s.EventType(b.event + 1)
			ev.wheel.y = -0.4 * fraction * fraction
		}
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
	delay := i64(0),
	kind := Scroll_Trace.Sweep,
	legacy := false,
	editing := false,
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
		if !testing.expect(t, player != nil) {transport_stop(&e.rt); return}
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
	first := i64(s.GetTicksNS())
	total := 2 * rate if kind == .Sweep else 120
	source := Scroll_Source {
		event,
		rate,
		list.x + 20,
		list.y + 12,
		total,
		kind,
		first + 1_000_000 + delay,
	}
	worker := thread.create_and_start_with_poly_data(&source, scroll_source)
	if !testing.expect(t, worker != nil) {return}
	defer thread.destroy(worker)
	defer thread.join(worker)
	interval, draw_time, present_time, wait_time: [1024]i64
	oldest_pump, latest_pump, oldest_age, latest_age: [1024]i64
	launch, first_age, last_age, key_age: i64
	selected := -1
	pace: Frame_Pace
	last := first
	frames, packets, repeats, budgeted := 0, 0, 0, 0
	updates, bundled, held := 0, 0, 0
	rejected, tail_frames := 0, 0
	warm :: 10
	commits, initial := 0, e.current.revision
	busy_frames, busy_repeats := 0, 0
	for frames < len(interval) && packets < total && i64(s.GetTicksNS()) - first < 5_000_000_000 {
		free_all(context.temp_allocator)
		start := i64(s.GetTicksNS())
		ev: s.Event
		budget := pace_wait(pace, start)
		if budget > 0 && (continuous || pace.gather) {budgeted += 1}
		wait := budget if continuous else i32(16)
		busy := edit_busy(e)
		if busy {wait = min(wait, 1)}
		elapsed: i64
		if wait > 0 {elapsed = -i64(s.GetTicksNS())}
		ok := s.WaitEventTimeout(&ev, wait)
		if wait > 0 {elapsed += i64(s.GetTicksNS())}
		if editing {
			_ = edit_poll(e)
			// Sixteen evenly spaced edits through the ordinary writer,
			// compiler and snapshot handoff on this temporary project.
			if commits < 16 && packets >= 4 + commits * (total - 8) / 16 && !edit_busy(e) {
				if edit(e, encode(struct {
						op, track:    string,
						gain_db, pan: f64,
					}{"mixer.set", e.current.project.tracks[0].id, -3 - f64(commits % 2), 0})) {
					commits += 1
				}
			}
		}
		scrolling, redraw, other := false, continuous, false
		oldest, latest, key: i64
		count := 0
		before := packets
		for i := 0; ok; i += 1 {
			input := Frame_Input.Other
			if u32(ev.type) == event || u32(ev.type) == event + 1 {
				received := i64(s.GetTicksNS())
				packets += 1
				if packets == 1 {launch = i64(ev.wheel.timestamp) - first}
				phase := Wheel_Phase.Contact if u32(ev.type) == event else Wheel_Phase.Momentum
				accepted := navigation_wheel(c, e, ev.wheel, {}, phase)
				if accepted {
					latest = i64(ev.wheel.timestamp)
					if count == 0 {
						oldest = latest
						oldest_pump[updates] = received - oldest
					}
					latest_pump[updates] = received - latest
					count += 1
				} else {rejected += 1}
				// Reproduce the old redraw policy without changing motion.
				input = .Precise if accepted || legacy && kind == .Grab else .Discarded
			} else {
				other = true
				if u32(ev.type) == event + 2 {
					key = i64(ev.common.timestamp)
					wheel_keyboard(c, &e.palette)
					key_event(e, {key = s.K_DOWN})
					selected = e.palette.selected
				}
			}
			scrolling = pace_event(&pace if paced else nil, &redraw, input, ev.common.timestamp)
			if i == 127 {break}
			ok = pace_poll(&ev, pace, wait, &elapsed)
		}
		if !redraw {pace = {}; continue}
		prev_y, prev_px := e.palette.drawn_y, e.palette.drawn_px
		begin := i64(s.GetTicksNS())
		_ = resize_canvas(c)
		draw(c, e)
		ready := i64(s.GetTicksNS())
		s.RenderPresent(c.renderer)
		end := i64(s.GetTicksNS())
		if paced &&
		   scrolling {pace.period = period; pace_present(&pace, start, ready, end)} else {pace = {}}
		if key != 0 {key_age = end - key}
		if before >= SCROLL_GRAB &&
		   kind == .Grab &&
		   packets > before &&
		   !other &&
		   count == 0 {tail_frames += 1}
		if count > 0 {
			if first_age == 0 {first_age = end - oldest}
			last_age = end - latest
		}
		if frames >= warm {
			if busy {busy_frames += 1; if count == 0 {busy_repeats += 1}}
			if count == 0 {repeats += 1} else {
				bundled += count - 1
				oldest_age[updates] = end - oldest
				latest_age[updates] = end - latest
				updates += 1
				if prev_y == e.palette.drawn_y && prev_px == e.palette.drawn_px {held += 1}
			}
		}
		interval[frames], wait_time[frames] = end - last, elapsed
		draw_time[frames], present_time[frames] = ready - begin, end - ready
		last = end
		frames += 1
	}
	if editing {
		testing.expect(
			t,
			wait_edits(e) && commits == 16 && e.current.revision == initial + 16 && !e.error,
		)
		fmt.printfln("edit pending %d repeats %d", busy_frames, busy_repeats)
	}
	if !testing.expect(t, frames > warm && packets == total) {return}
	if kind == .Grab {
		testing.expect(
			t,
			key_age > 0 &&
			selected >= 0 &&
			selected == e.palette.selected &&
			(legacy || tail_frames == 0) &&
			rejected == total - SCROLL_GRAB,
		)
	} else {
		expected := 100.0 if kind == .Sweep else 24.0 + 4.0 * 109 * 217 / (6 * 108)
		testing.expect(t, rejected == 0 && abs(e.palette.viewport.offset - expected) < 0.01)
	}
	fmt.printfln(
		"%v delay=%dns legacy=%v continuous=%v paced=%v %dHz %d packets %d repeats %d bundled %d held %d budgeted %.2f fps",
		kind,
		delay,
		legacy,
		continuous,
		paced,
		rate,
		packets,
		repeats,
		bundled,
		held,
		budgeted,
		f64(frames) * 1e9 / f64(last - first),
	)
	fmt.printfln(
		"ns launch %d first %d last %d key %d rejected %d tail_frames %d",
		launch,
		first_age,
		last_age,
		key_age,
		rejected,
		tail_frames,
	)
	percentiles("frame", interval[warm:frames])
	percentiles("wait calls", wait_time[warm:frames])
	percentiles("build", draw_time[warm:frames])
	percentiles("present", present_time[warm:frames])
	percentiles("oldest to pump", oldest_pump[:updates])
	percentiles("latest to pump", latest_pump[:updates])
	percentiles("oldest to return", oldest_age[:updates])
	percentiles("latest to return", latest_age[:updates])
}
