package main

import "../../src/analysis"
import "../../src/audio"
import "../../src/model"
import "core:math"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import s "vendor:sdl3"

@(test)
spectrum_push_variable_blocks_and_zero_alloc :: proc(t: ^testing.T) {
	tap := new(Spectrum_Tap)
	defer free(tap)

	// Verify spectrum_push performs zero heap allocations across small, odd, exact,
	// and oversized (> analysis.SIZE) block sizes.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = prev_alloc

	rate :: 48000
	bin :: 43 // ~1007.8 Hz
	big := make([][2]f32, analysis.SIZE * 2 + 137, prev_alloc)
	defer delete(big, prev_alloc)
	for i in 0 ..< len(big) {
		v := f32(math.cos(math.TAU * f64(bin * i) / f64(analysis.SIZE)))
		big[i] = {v, -v} // anti-phase stereo
	}

	// Empty push is a safe no-op; nil tap is safe.
	spectrum_push(nil, big[:64])
	spectrum_push(tap, big[:0])
	testing.expect(t, !spectrum_consume(tap))

	// Push irregular chunks summing to < analysis.SIZE -> not ready yet.
	sizes := [?]int{1, 17, 63, 64, 128, 257, 513}
	at := 0
	for n in sizes {
		spectrum_push(tap, big[at:at + n])
		at += n
	}
	testing.expect(t, at < analysis.SIZE)
	testing.expect(t, !spectrum_consume(tap))

	// Finish the 2048-frame block + spillover into next frame.
	rem := analysis.SIZE - at + 19
	spectrum_push(tap, big[at:at + rem])
	testing.expect_value(t, tap.write_pos, 19)
	testing.expect(t, spectrum_consume(tap))
	testing.expect(t, !spectrum_consume(tap)) // consumed once, not stale-retriggered

	// Verify captured buffer matches the exact anti-phase sine via FFT.
	analysis.analyze(&tap.scratch, tap.buffers[tap.read_slot][:], rate, &tap.spec)
	testing.expect_value(t, tap.spec.peak_bin, bin)
	testing.expect(t, math.abs(tap.spec.peak_db) < 0.02)

	// Oversized single push (> analysis.SIZE) captures the newest SIZE frames without overflow.
	spectrum_push(tap, big)
	testing.expect_value(t, tap.write_pos, 0)
	testing.expect(t, spectrum_consume(tap))
	analysis.analyze(&tap.scratch, tap.buffers[tap.read_slot][:], rate, &tap.spec)
	testing.expect_value(t, tap.spec.peak_bin, bin)
	testing.expect(t, math.abs(tap.spec.peak_db) < 0.02)

	testing.expect_value(t, track.total_allocation_count, 0)
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
spectrum_overrun_spsc_and_rate_limit_decay :: proc(t: ^testing.T) {
	tap := new(Spectrum_Tap)
	defer free(tap)

	// Producer overruns reader 20x before reader consumes once: triple buffer must stay
	// disjoint (write_slot, shared slot, read_slot) and deliver the latest signal cleanly.
	rate :: 48000
	buf_a: [analysis.SIZE][2]f32
	buf_b: [analysis.SIZE][2]f32
	bin_a :: 20
	bin_b :: 85
	for i in 0 ..< analysis.SIZE {
		va := f32(math.cos(math.TAU * f64(bin_a * i) / f64(analysis.SIZE)))
		vb := f32(math.cos(math.TAU * f64(bin_b * i) / f64(analysis.SIZE)))
		buf_a[i] = {va, va}
		buf_b[i] = {vb, vb}
	}

	for _ in 0 ..< 10 {spectrum_push(tap, buf_a[:])}
	for _ in 0 ..< 10 {spectrum_push(tap, buf_b[:])}

	// Run UI step on fresh block -> picks up bin_b.
	t0 := time.tick_now()
	testing.expect(t, spectrum_step(tap, rate, t0))
	testing.expect_value(t, tap.spec.peak_bin, bin_b)
	peak_after_fft := tap.peak_db
	testing.expect(t, peak_after_fft > -2.0)

	// Immediate next fresh block within 5.5 ms is rate-limited (no redundant FFT).
	spectrum_push(tap, buf_a[:])
	t_soon := time.tick_add(t0, 5 * time.Millisecond)
	testing.expect(t, !spectrum_step(tap, rate, t_soon))
	testing.expect_value(t, tap.spec.peak_bin, bin_b)

	// Once >=5.5 ms has elapsed, fresh block runs FFT.
	t_later := time.tick_add(t0, 8 * time.Millisecond)
	testing.expect(t, spectrum_step(tap, rate, t_later))
	testing.expect_value(t, tap.spec.peak_bin, bin_a)

	// Idle decay: with no fresh audio blocks, smoothed levels decay smoothly toward floor.
	// A fresh 256 samples shifts the window instead of waiting for 2,048.
	spectrum_push(tap, buf_b[:256])
	t_later = time.tick_add(t_later, 8 * time.Millisecond)
	testing.expect(t, spectrum_step(tap, rate, t_later))
	for frame, i in tap.buffers[tap.read_slot] {
		expected :=
			buf_a[(i + 256) % analysis.SIZE] if i < analysis.SIZE - 256 else buf_b[i - (analysis.SIZE - 256)]
		if !testing.expect(t, frame == expected) {break}
	}
	peak_before_idle := tap.peak_db
	now := t_later
	for _ in 0 ..< 80 {
		now = time.tick_add(now, 40 * time.Millisecond)
		testing.expect(t, !spectrum_step(tap, rate, now))
	}
	testing.expect(t, tap.peak_db < peak_before_idle)
	testing.expect(t, tap.peak_db <= -70.0)

	// Concurrent 2-thread SPSC overrun test: producer pushes continuously while consumer reads.
	State :: struct {
		tap:  ^Spectrum_Tap,
		done: bool,
		bad:  bool,
	}
	st := State {
		tap = tap,
	}
	producer := thread.create_and_start_with_poly_data(&st, proc(s: ^State) {
		block: [256][2]f32
		phase := 0
		for !sync.atomic_load(&s.done) {
			for i in 0 ..< len(block) {
				v := f32(math.cos(math.TAU * f64(64 * (phase + i)) / f64(analysis.SIZE)))
				block[i] = {v, -v}
			}
			phase = (phase + len(block)) % analysis.SIZE
			spectrum_push(s.tap, block[:])
		}
	})
	if !testing.expect(t, producer != nil) {return}
	defer {
		sync.atomic_store(&st.done, true)
		thread.join(producer)
		thread.destroy(producer)
	}
	consumed := 0
	warm := false
	for tries := 0; tries < 2000 && consumed < 40; tries += 1 {
		if spectrum_consume(tap) {
			consumed += 1
			analysis.analyze(&tap.scratch, tap.buffers[tap.read_slot][:], rate, &tap.spec)
			// With overlap the first seven windows may still contain the previous tone.
			if tap.spec.peak_bin == 64 && math.abs(tap.spec.peak_db) <= 0.25 {warm = true}
			if warm && (tap.spec.peak_bin != 64 || math.abs(tap.spec.peak_db) > 0.25) {
				st.bad = true
			}
		} else {
			thread.yield()
		}
	}
	testing.expect(t, consumed >= 10 && warm && !st.bad)
}

spectrum_draw_sidebar_and_mixer_software :: proc(t: ^testing.T) {
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true), string(s.GetError())) {return}
	testing.expect(t, resize_canvas(&c))

	tap := new(Spectrum_Tap)
	defer free(tap)
	buf: [analysis.SIZE][2]f32
	for i in 0 ..< analysis.SIZE {
		v := f32(math.cos(math.TAU * f64(43 * i) / f64(analysis.SIZE)))
		buf[i] = {v, v}
	}
	spectrum_push(tap, buf[:])

	// Sidebar size (232x130) and larger mixer size (640x240) both render cleanly.
	spectrum_draw(&c, tap, {0, 0, 232, 130}, 48000)
	spectrum_draw(&c, tap, {260, 0, 640, 240}, 48000)
	testing.expect(t, tap.peak_db > -2.0 && tap.peak_hz > 950 && tap.peak_hz < 1050)
	verify_readout_columns(t, &c)
	verify_spectrum_fill(t, &c)
}

// Compare actual rendered ink at the anchors through sign, digit-count and
// silence changes. This catches proportional text regressions in SDL_ttf too.
verify_readout_columns :: proc(t: ^testing.T, c: ^Canvas) {
	for scale in ([3]int{1, 2, 3}) {
		if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
		for reading, i in ([4][2]f32{{50, -3.1}, {19999, -64.8}, {1234, 0.5}, {0, -200}}) {
			b := Box{0, i * 24, 232, 24}
			fill(c, b, c.theme.strip)
			spectrum_readout(c, b, reading.x, reading.y)
		}
		r := s.Rect{0, 0, i32(232 * scale), i32(96 * scale)}
		image := s.RenderReadPixels(c.renderer, &r)
		if !testing.expect(t, image != nil) {return}
		defer s.DestroySurface(image)
		// The decimal point is anchored 11 logical pixels left of the dB end.
		for col in ([3][2]int{{142, 158}, {192, 196}, {207, 224}}) {
			ink, same := 0, true
			for x in col.x * scale ..< col.y * scale {
				for y in 0 ..< 24 * scale {
					a, b, d := surface_rgb(image, i32(x), i32(y))
					if !pixel_matches(image, i32(x), i32(y), c.theme.strip) {ink += 1}
					for row in 1 ..< 4 {
						z, q, v := surface_rgb(image, i32(x), i32(y + row * 24 * scale))
						if a != z || b != q || d != v {same = false}
					}
				}
			}
			testing.expectf(
				t,
				same && ink > 0,
				"Unstable anchor %v at %dx, ink=%d",
				col,
				scale,
				ink,
			)
		}
	}
}

@(test)
spectrum_release_profile :: proc(t: ^testing.T) {
	origin := time.tick_now()
	signal, silence: [analysis.SIZE][2]f32
	for &s, i in signal {v := f32(math.cos(math.TAU * f64(43 * i) / analysis.SIZE)); s = {v, -v}}
	for fps in ([3]int{60, 120, 240}) {
		tap := new(Spectrum_Tap)
		defer free(tap)
		spectrum_push(tap, signal[:])
		spectrum_step(tap, 48000, origin)
		for i in 1 ..= fps / 2 {
			spectrum_push(tap, silence[:])
			spectrum_step(
				tap,
				48000,
				time.tick_add(origin, time.Duration(i64(i) * 1_000_000_000 / i64(fps))),
			)
		}
		testing.expectf(
			t,
			abs(tap.peak_db + 18) < 0.001,
			"After 500 ms at %d Hz · %.2f dB",
			fps,
			tap.peak_db,
		)
		spectrum_step(tap, 48000, time.tick_add(origin, 6 * time.Second))
		highest := f32(-72)
		for v in tap.hold {highest = max(highest, v)}
		testing.expectf(
			t,
			!tap.decaying && tap.peak_db == -72 && highest == -72 && tap.reading_hz == 0,
			"After suspended renderer · peak %.2f, hold %.2f",
			tap.peak_db,
			highest,
		)
	}
}

// Inspect the software geometry with a known signal.
// The first narrow peak is intentionally near the left edge of a broad plot
// to distinguish a band's center from its left boundary.
@(private)
verify_spectrum_fill :: proc(t: ^testing.T, c: ^Canvas) {
	tap := new(Spectrum_Tap)
	defer free(tap)
	spectrum_init_ui(tap)
	for scale in ([3]int{1, 2, 3}) {
		if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
		for &v in tap.smooth {v = -36}
		tap.smooth[2] = -6
		tap.hold = tap.smooth
		tap.decaying = true
		tap.has_fft_time = true
		tap.last_fft = time.tick_now()
		spectrum_draw(c, tap, {0, 0, 968, 230}, 48000, false)
		r := s.Rect{0, 0, i32(968 * scale), i32(230 * scale)}
		image := s.RenderReadPixels(c.renderer, &r)
		if !testing.expect(t, image != nil) {return}
		defer s.DestroySurface(image)
		// Wide plot [40,958). The lower quarter must be solid fill across
		// the chart including the two outer half-bands.
		holes := 0
		for logical_y in ([3]int{138, 163, 195}) {
			for x in 42 * scale ..< 956 * scale {
				if !pixel_matches(
					image,
					i32(x),
					i32(logical_y * scale),
					tint(c.theme.bg, c.theme.accent, 17),
				) {holes += 1}
			}
		}
		left, right := 100 * scale, 0
		for y in 12 * scale ..< 40 * scale {
			for x in 42 * scale ..< 90 * scale {
				if pixel_matches(
					image,
					i32(x),
					i32(y),
					c.theme.accent,
				) {left = min(left, x); right = max(right, x)}
			}
		}
		center := f64(left + right + 1) / (2 * f64(scale))
		expected := 41.0 + 916.0 * 2.5 / 128
		testing.expectf(
			t,
			holes == 0 && right > left && abs(center - expected) < 1.25,
			"Trace %dx · %d fill gaps · peak x %.2f expected %.2f",
			scale,
			holes,
			center,
			expected,
		)
	}
}

@(test)
spectrum_muted_transport_and_short_crest :: proc(t: ^testing.T) {
	tap := new(Spectrum_Tap)
	defer free(tap)
	rt := Playback {
		scope = tap,
	}
	// A fully muted project compiles with no audible voice lanes.
	plan := audio.Plan {
		rate        = RATE,
		tempo_milli = 120_000,
		tracks      = 1,
		length      = RATE,
		frames      = RATE,
	}
	slot := Snapshot {
		plan = &plan,
	}
	publish(&rt, &slot)
	transport_play(&rt)
	out: [113][2]f32
	for _ in 0 ..< 100 {process(&rt, out[:])}
	testing.expect(t, rt.frame == 11300 && rt.playing && tap.write_seq == 0)

	origin := time.tick_now()
	for ms, i in ([3]int{0, 40, 161}) {
		bin := 43 if i == 1 else 10
		amp := f32(1) if i == 1 else f32(0.1)
		signal: [analysis.SIZE][2]f32
		for &s, n in signal {
			v := amp * f32(math.cos(math.TAU * f64(bin * n) / analysis.SIZE))
			s = {v, -v}
		}
		spectrum_capture(tap, signal[:], true)
		now := time.tick_add(origin, time.Duration(ms) * time.Millisecond)
		testing.expect(t, spectrum_step(tap, RATE, now))
		if i == 1 {testing.expect(t, abs(tap.reading_db + 20) < 0.01)}
	}
	// The peak frequency and level must belong to the same short hit.
	testing.expect(t, abs(tap.reading_db) < 0.01 && abs(tap.reading_hz - 1007.8125) < 0.1)
	testing.expect(t, abs(tap.peak_db + 20) < 0.01)
}

@(test)
spectrum_silent_drain_and_resume :: proc(t: ^testing.T) {
	tap := new(Spectrum_Tap)
	defer free(tap)
	signal: [256][2]f32
	for &s, i in signal {v := f32(math.cos(math.TAU * f64(i) / 32)); s = {v, -v}}
	zero: [113][2]f32
	spectrum_capture(tap, signal[:], true)
	testing.expect(t, spectrum_consume(tap))
	// After an arbitrary number of silent frames the supplied signal
	// has been flushed. Additional silence cannot schedule a transform.
	for _ in 0 ..< 21 {spectrum_capture(tap, zero[:], false)}
	testing.expect(t, spectrum_consume(tap))
	testing.expect(t, tap.buffers[tap.read_slot] == [analysis.SIZE][2]f32{})
	for _ in 0 ..< 1000 {spectrum_capture(tap, zero[:], false)}
	testing.expect(t, !spectrum_consume(tap))
	spectrum_capture(tap, signal[:], true)
	testing.expect(t, spectrum_consume(tap))
	for s, i in tap.buffers[tap.read_slot] {
		at := i - (analysis.SIZE - len(signal))
		if !testing.expect(t, s == (signal[at] if at >= 0 else [2]f32{})) {return}
	}
	tap.decaying, tap.painted = true, true
	testing.expect(t, spectrum_animating(tap))
	testing.expect(t, !spectrum_animating(tap))
	tap.painted, tap.decaying = true, false
	testing.expect(t, !spectrum_animating(tap))
}

@(test)
spectrum_peak_meter_suspended_and_channel_decay :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	tracks := [1]model.Track{{id = "channel"}}
	p := model.Project {
		tracks = tracks[:],
	}
	slot := Snapshot {
		project = &p,
	}
	e.current = &slot
	origin := time.tick_now()
	e.rt.track_peaks[0] = {65536, 0}
	update_levels(e, origin)
	testing.expect(t, e.level_ui.channels_active && e.meters == {} && e.channels[0].x == 1)
	update_levels(e, time.tick_add(origin, 500 * time.Millisecond))
	testing.expect(t, abs(e.channels[0].x - 0.12589254) < 0.0001)
	e.rt.peak = {65536, 81920}
	update_levels(e, time.tick_add(origin, 505 * time.Millisecond))
	testing.expect_value(t, e.level_ui.value, f32(1.25))
	update_levels(e, time.tick_add(origin, 510 * time.Millisecond))
	update_levels(e, time.tick_add(origin, 6 * time.Second))
	testing.expect(
		t,
		e.channels[0] == {} &&
		e.meters == {} &&
		e.level_ui.value == 0 &&
		!e.level_ui.channels_active,
	)
}
