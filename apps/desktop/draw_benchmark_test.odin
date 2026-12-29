package main

import ws "../../src/workspace"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

// Opt in through software_canvas. This reuses its dummy video driver and
// software renderer. The generated project, settings and gestures stay local
// to this test. Audio and draw run serially without opening a device.
benchmark_workspace :: proc(t: ^testing.T, c: ^Canvas) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.temp_allocator = vm.arena_allocator(&scratch)
	dir, err := os.mkdir_temp("", "sig-draw-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	e^ = {
		root       = fmt.aprintf("%s/Sugar Voltage.sigproj", dir),
		manifest   = fmt.aprintf("%s/Sugar Voltage.sigproj/project.json", dir),
		owned_root = true,
		bars       = 8,
		base       = 54,
		octave     = 4,
		take_size  = 1,
	}
	defer close_editor(e)
	if !testing.expect(
		t,
		request(e, "studio", `{"name":"Sugar Voltage","style":"hyperhouse"}`) &&
		refresh(e, true) &&
		e.current.plan != nil,
	) {return}
	select_clip(e, 0)
	e.device = true
	transport_play(&e.rt)
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(c, 1440, 900, scale)) {return}
		for preset in ws.Preset {benchmark_scene(t, c, e, preset, false)}
		benchmark_scene(t, c, e, .Mix, true)
	}
}

@(private = "file")
benchmark_scene :: proc(
	t: ^testing.T,
	c: ^Canvas,
	e: ^Editor,
	preset: ws.Preset,
	hide_spectrum: bool,
) {
	use_layout(e, ws.preset(preset))
	arrange_panels(c, e)
	mx, my := 0, 0
	if preset == .Mix {
		// Use the real fader target and drag code. Cancelling discards the
		// live preview without writing a revision or rebuilding the plan.
		r := e.space.geometry.panel_rects[.Mixer]
		v := enter_panel(c, .Mixer, r, false)
		ml, _, _ := mixer_geometry(c, e, layout(c, e))
		mx = r.x + mixer_strip_parts(ml, 0).fader_x - SIDE
		my = r.y + ml.fader_top + ml.fader_len / 4
		leave_panel(c, v, false)
		c.mx, c.my = mx, my
		hit := draw(c, e)
		if !testing.expect(t, hit.op == .Fader) {return}
		panel_press(c, e, hit, false, false, {})
		if !testing.expect(t, e.drag.action.op == .Fader) {return}
	}
	defer cancel_drag(e)
	transport_seek(&e.rt, 4 * RATE)
	N :: 240
	WARMUP :: 20
	layout_ns, draw_ns, flush_ns, total_ns, audio_ns, fill_ns: [N]i64
	tap := e.rt.scope
	buf: [256][2]f32
	nfft, drawn, audio_count := 0, 0, 0
	for i in 0 ..< N + WARMUP {
		free_all(context.temp_allocator)
		c.labels = 0
		if preset == .Mix {
			c.mx, c.my = mx, my + abs(i % 200 - 100) - 50
			panel_motion(c, e)
		} else {
			c.mx, c.my = 250 + i * 4, 130 + i * 9 % 650
		}

		// Advance whole 256-frame blocks up to the next 120 Hz display frame.
		t0 := time.tick_now()
		for audio_count * len(buf) < (i + 1) * RATE / 120 {
			process(&e.rt, buf[:])
			audio_count += 1
		}
		t1 := time.tick_now()
		for _ in 0 ..< 32 {arrange_panels(c, e)}
		t2 := time.tick_now()
		// The loop deliberately runs faster than display time. Make each
		// fresh publication eligible for one transform without sleeping.
		tap.last_fft = time.tick_add(t2, -time.Second / 120)
		tap.last_draw = tap.last_fft
		prior := tap.last_fft
		if hide_spectrum {e.rt.scope = nil}
		start := time.tick_now()
		draw(c, e)
		submitted := time.tick_now()
		ok := s.FlushRenderer(c.renderer)
		done := time.tick_now()
		e.rt.scope = tap
		if !ok {testing.expect(t, false, string(s.GetError())); return}
		if tap.last_fft != prior {nfft += 1}
		drawn += c.labels

		// Measure the cost of a single opaque full-window pass separately.
		base := time.tick_now()
		fill(c, {0, 0, c.w, c.h}, c.theme.bg)
		s.FlushRenderer(c.renderer)
		after := time.tick_now()
		if i >= WARMUP {
			k := i - WARMUP
			layout_ns[k] = i64(time.tick_diff(t1, t2)) / 32
			draw_ns[k] = i64(time.tick_diff(start, submitted))
			flush_ns[k] = i64(time.tick_diff(submitted, done))
			total_ns[k] = i64(time.tick_diff(start, done))
			audio_ns[k] = i64(time.tick_diff(t0, t1))
			fill_ns[k] = i64(time.tick_diff(base, after))
		}
	}
	name := "Mix (plot hidden)" if hide_spectrum else ws.preset_name(preset)
	fmt.printfln(
		"%s %dx · %d FFTs in %d frames · %d labels/frame",
		name,
		int(c.scale),
		nfft,
		N + WARMUP,
		drawn / (N + WARMUP),
	)
	percentiles("  Draw + flush", total_ns[:])
	percentiles("  Draw", draw_ns[:])
	percentiles("  Flush", flush_ns[:])
	percentiles("  Layout", layout_ns[:])
	percentiles("  Audio", audio_ns[:])
	percentiles("  One full fill", fill_ns[:])
}
