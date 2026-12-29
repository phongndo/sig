package main

import "../../src/api"
import "../../src/audio"
import "../../src/model"
import le "core:encoding/endian"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

// Every level must retain both polarities, independent channels and the
// odd-sized final bin. Compare against the original audio at each level.
@(test)
clip_wave_peaks :: proc(t: ^testing.T) {
	frames: [10073][2]f32
	for &frame, i in frames {
		frame = {f32((i * 7919) % 203) / 128 - 0.6, f32((i * 31) % 127) / 128 - 0.9}
	}
	frames[len(frames) - 1] = {1, -1}
	w := make_clip_wave(frames[:], 44100)
	defer delete(w.storage)
	size := CLIP_BIN
	for level in w.levels {
		if len(level) == 0 {break}
		testing.expect_value(t, len(level), (len(frames) + size - 1) / size)
		for peak, i in level {
			start := i * size
			lo, hi := frames[start], frames[start]
			for frame in frames[start:min(start + size, len(frames))] {
				for ch in 0 ..< 2 {
					lo[ch] = min(lo[ch], frame[ch])
					hi[ch] = max(hi[ch], frame[ch])
				}
			}
			testing.expect_value(t, peak, Clip_Peak{lo, hi})
		}
		size *= 2
	}
	testing.expect(t, len(w.storage) < 2 * len(w.levels[0]) + len(w.levels))
}

// A real portable reference, with separate DC steps at the middle and
// three-quarter point. Drive the production callback without any hardware.
@(test)
clip_wave_reference :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	dir, err := os.mkdir_temp("", "sig-clip-wave-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(dir)
	file := fmt.aprintf("%s/marks.wav", dir)
	HZ :: 8000
	N :: 130 * HZ + 451
	wav := make([]byte, 44 + 4 * N)
	header := audio.header(HZ, 2, N)
	copy(wav, header[:])
	for i in 0 ..< HZ / 4 {
		le.unchecked_put_u16le(wav[44 + (2 * HZ + i) * 4:], 0x4000)
		le.unchecked_put_u16le(wav[46 + (3 * HZ + i) * 4:], 0xe000)
	}
	if !testing.expect(t, os.write_entire_file(file, wav) == nil) {return}
	e := new(Editor)
	e.root = fmt.aprintf("%s/signal.sigproj", dir)
	e.manifest = fmt.aprintf("%s/project.json", e.root)
	defer close_editor(e)
	testing.expect_value(t, api.reference(file, e.root, 120000), "")
	if !testing.expect(t, refresh(e, true) && e.current.plan != nil) {return}
	initial_timeline(e)
	testing.expect(t, e.rt.once && e.arranged_ticks > 64 * model.BAR)
	testing.expect_value(
		t,
		timeline_window(e),
		Time_Window{0, f64(e.current.project.patterns[0].length)},
	)
	w := e.clip_waves[0]
	if !testing.expect(t, w != nil && w.rate == HZ && w.frames == N) {return}
	first := raw_data(w.storage)
	testing.expect_value(t, envelope(e, 0).frames, N)
	for sec in 2 ..= 3 {
		transport_seek(&e.rt, sec * RATE)
		transport_play(&e.rt)
		buf: [271][2]f32
		process(&e.rt, buf[:])
		expected := [2]f32{0.5, 0} if sec == 2 else [2]f32{0, -0.25}
		for frame in buf[FADE:] {testing.expect_value(t, frame, expected)}
		testing.expect_value(t, transport_position(&e.rt), sec * RATE + len(buf))
	}
	if !testing.expect(t, refresh(e, true)) {return}
	testing.expect(t, raw_data(e.clip_waves[0].storage) == first)
	// Reload explicitly replaces same-ID, same-length media.
	le.unchecked_put_u16le(wav[44:], 0x6000)
	asset := fmt.aprintf("%s/assets/reference.wav", e.root)
	if !testing.expect(t, os.write_entire_file(asset, wav) == nil) {return}
	dispatch(e, {op = .Reload})
	if !testing.expect(t, e.clip_waves[0] != nil) {return}
	testing.expect_value(t, e.clip_waves[0].levels[0][0].high[0], f32(0.75))
	testing.expect_value(t, envelope(e, 0).peak, f32(0.75))
	// A solo change may drop the source from the plan while the UI retains
	// the same peaks. Gating, transposition or a second hit restore MIDI marks.
	compiled := e.current.plan
	p := e.current.project^
	pat := p.patterns[0]
	n := pat.notes[0]
	p.patterns = []model.Pattern{pat}
	p.patterns[0].notes = []model.Note{n}
	e.current = &Snapshot{project = &p, plan = &audio.Plan{}}
	sync_clip_waves(e)
	testing.expect(t, e.clip_waves[0] != nil)
	e.current.plan = compiled
	note := &p.patterns[0].notes[0]
	note.duration = 120
	sync_clip_waves(e)
	testing.expect(t, e.clip_waves[0] == nil)
	note.duration, note.key = 0, 61
	sync_clip_waves(e)
	testing.expect(t, e.clip_waves[0] == nil)
	note.key = 60
	p.patterns[0].notes = []model.Note{n, n}
	sync_clip_waves(e)
	testing.expect(t, e.clip_waves[0] == nil)
	clear_waves(e)
	testing.expect(t, e.waves[0] == nil)

	// Short source files become editable waveforms only when the pattern
	// really covers the recording or the project already contains slices.
	other := new(Editor)
	defer close_editor(other)
	other.root = fmt.aprintf("%s/short.sigproj", dir)
	other.manifest = fmt.aprintf("%s/project.json", other.root)
	if !testing.expect(t, os.write_entire_file(file, audio.fixture()) == nil) {return}
	if !testing.expect_value(t, api.reference(file, other.root, 120000), "") {return}
	if !testing.expect(t, refresh(other, true) && other.clip_waves[0] != nil) {return}
	short := other.current.project^
	short.patterns = []model.Pattern{short.patterns[0]}
	short.patterns[0].length = model.BAR
	other.current = &Snapshot{project = &short, plan = other.current.plan}
	sync_clip_waves(other)
	testing.expect(t, other.clip_waves[0] == nil)
}

// Off-origin panel geometry at device resolution, with an offscreen clip
// origin. The pulse should align with the transport at every scale and zoom.
verify_clip_wave :: proc(t: ^testing.T, c: ^Canvas) {
	if !testing.expect(t, configure_snapshot(c, 1060, 680, 1)) {return}
	if #config(SIG_CLIP_WAVE_BENCH, false) {benchmark_clip_wave(t, c)}
	saved_scale, ox, oy, width := c.scale, c.ox, c.oy, c.w
	defer {c.scale, c.ox, c.oy, c.w = saved_scale, ox, oy, width}
	p := model.Project {
		tempo_milli = 120000,
	}
	e := new(Editor)
	defer free(e)
	e.current = &Snapshot{project = &p}
	frames := make([][2]f32, 4 * 44100)
	defer delete(frames)
	frames[2 * 44100] = {1, 0}
	frames[3 * 44100] = {0, -1}
	w := make_clip_wave(frames, 44100)
	defer delete(w.storage)
	c.ox, c.oy, c.w = LEFT - 4, HEADER, LEFT + PAD + 320
	changes := []model.Tempo_Point {
		{tick = 7098, tempo_milli = 60_000},
		{tick = 7099, tempo_milli = 240_000},
		{tick = 7100, tempo_milli = 90_000},
	}
	if !testing.expect(t, model.index_tempos({p.tempo_milli, changes})) {return}
	for scale in ([4]f32{1, 1.5, 2, 3}) {
		c.scale = scale
		for bars, i in ([6]f64{1, 1.5, 4, 64, 1, 64}) {
			p.tempo_points = changes if i >= 4 else nil
			e.nav.timeline = {model.BAR + 3 * model.PPQ + 0.375, model.BAR * bars}
			fill(c, {LEFT - 4, HEADER, 328, 48}, 0)
			draw_clip_wave(c, e, &w, {LEFT, HEADER + 4, 320, 40}, model.BAR, 0xffffff)
			r := s.Rect{0, 0, i32(328 * scale), i32(48 * scale)}
			surf := s.RenderReadPixels(c.renderer, &r)
			if !testing.expect(t, surf != nil) {return}
			defer s.DestroySurface(surf)
			for sec in 2 ..= 3 {
				y := i32(4 * scale) if sec == 2 else i32(44 * scale) - 1
				frame := (sec + 2) * RATE
				want :=
					int(4 * scale) +
					window_head(timeline_window(e), frame, model.clock(&p), int(320 * scale))
				hits := 0
				for x in 0 ..< int(r.w) {
					red, _, _ := surface_rgb(surf, i32(x), y)
					if red > 0 {
						testing.expectf(
							t,
							abs(x - want) <= 1,
							"scale %.1f bars %.1f expected %d, got %d",
							scale,
							bars,
							want,
							x,
						)
						hits += 1
					}
				}
				testing.expect_value(t, hits, 1)
			}
		}
	}
	p.tempo_points = nil
	// Moving a cut re-anchors source second 1 to project zero. The left
	// pulse now falls at project second 1, halfway through a two-second fade.
	slice := model.Audio_Clip {
		rate         = w.rate,
		frames       = w.frames,
		origin_frame = w.rate,
		start_frame  = w.rate,
		end_frame    = w.frames,
		fade_start   = w.rate,
		fade_end     = w.frames,
		fade_in      = 2 * w.rate,
		fade_out     = w.rate,
	}
	e.nav.timeline = {0, model.BAR * 2}
	for scale in ([4]f32{1, 1.5, 2, 3}) {
		c.scale = scale
		fill(c, {LEFT - 4, HEADER, 328, 48}, 0)
		draw_clip_wave(c, e, &w, {LEFT, HEADER + 4, 240, 40}, 0, 0xffffff, 0, slice, true)
		r := s.Rect{0, 0, i32(328 * scale), i32(48 * scale)}
		surf := s.RenderReadPixels(c.renderer, &r)
		if !testing.expect(t, surf != nil) {return}
		defer s.DestroySurface(surf)
		hit := false
		for x in i32(84 * scale) - 1 ..= i32(84 * scale) + 1 {
			for y in i32(8 * scale) - 1 ..= i32(10 * scale) {
				red, _, _ := surface_rgb(surf, x, y)
				if red == 255 {hit = true}
			}
			red, _, _ := surface_rgb(surf, x, i32(4 * scale))
			testing.expect_value(t, red, u8(0))
		}
		testing.expectf(t, hit, "missing faded peak at scale %.1f", scale)
	}
	// The fixed selection border must not eat either extreme of the source.
	frames[0], frames[len(frames) - 1] = [2]f32{1, 0}, [2]f32{0, -1}
	edge := make_clip_wave(frames, 44100)
	defer delete(edge.storage)
	e.nav.timeline = {0, model.BAR * 2}
	c.scale = 1
	fill(c, {LEFT - 4, HEADER, 328, 48}, 0)
	draw_clip_wave(c, e, &edge, {LEFT + 2, HEADER + 4, 316, 40}, 0, 0xffffff, 2)
	r := s.Rect{0, 0, 328, 48}
	surf := s.RenderReadPixels(c.renderer, &r)
	if !testing.expect(t, surf != nil) {return}
	defer s.DestroySurface(surf)
	for point in ([2][2]i32{{6, 4}, {321, 43}}) {
		red, _, _ := surface_rgb(surf, point[0], point[1])
		testing.expect_value(t, red, u8(255))
	}
}

benchmark_clip_wave :: proc(t: ^testing.T, c: ^Canvas) {
	if !testing.expect(t, configure_snapshot(c, 1440, 900, 1)) {return}
	frames := make([][2]f32, 120 * RATE)
	defer delete(frames)
	for &f, i in frames {f = {f32(i % 32768) / 16384 - 1, f32(i % 512) / 256 - 1}}
	cold: [8]i64
	w: Clip_Wave
	defer delete(w.storage)
	for &ns in cold {
		delete(w.storage)
		begin := time.tick_now()
		w = make_clip_wave(frames, RATE)
		ns = i64(time.tick_since(begin))
	}
	fmt.printfln("120 s stereo @ 48 kHz, %d peak bytes", len(w.storage) * size_of(Clip_Peak))
	percentiles("Peak construction", cold[:])
	p := model.Project {
		tempo_milli = 120000,
	}
	e := new(Editor)
	defer free(e)
	e.current = &Snapshot{project = &p}
	v := enter_panel(c, .Arrangement, {0, 0, c.w, c.h}, true)
	defer leave_panel(c, v, true)
	times: [240]i64
	for bars, pass in ([4]f64{1, 60, 60, 60}) {
		slice: model.Audio_Clip
		name := "source"
		if pass >= 2 {
			name = "trim + fades"
			slice = {
				rate         = RATE,
				frames       = w.frames,
				origin_frame = 1234,
				start_frame  = 1234,
				end_frame    = w.frames - 1234,
				fade_start   = 1234,
				fade_end     = w.frames - 1234,
				fade_in      = RATE * 8,
				fade_out     = RATE * 4,
			}
		}
		if pass == 3 {
			name = "trim + fades + 4096 changes"
			// 100 and 150 BPM average the same elapsed time as 120 BPM.
			p.tempo_milli = 100000
			p.tempo_points = make([]model.Tempo_Point, model.MAX_TEMPO_POINTS)
			defer delete(p.tempo_points)
			for &pt, i in p.tempo_points {
				pt = {
					tick        = (i + 1) * 60 * model.BAR / len(p.tempo_points),
					tempo_milli = 150000 if i % 2 == 0 else 100000,
				}
			}
			if !testing.expect(t, model.index_tempos(model.clock(&p))) {return}
		}
		for i in -20 ..< len(times) {
			e.nav.timeline = {f64(i + 20) * 2.25, bars * model.BAR}
			start := time.tick_now()
			draw_clip_wave(
				c,
				e,
				&w,
				{LEFT, LANES, c.w - LEFT - PAD, 49},
				0,
				c.theme.accent,
				0,
				slice,
				pass >= 2,
			)
			s.FlushRenderer(c.renderer)
			if i >= 0 {times[i] = i64(time.tick_since(start))}
		}
		percentiles(
			fmt.tprintf("%s · %.0f bars · %d px submit + flush", name, bars, c.w - LEFT - PAD),
			times[:],
		)
	}
}

// Hit-test the rendered lane in a detached panel, not just the clock math.
verify_recording_lane :: proc(t: ^testing.T, c: ^Canvas) {
	verify_audio_gestures(t, c)
	if !testing.expect(t, configure_snapshot(c, 1060, 680, 1)) {return}
	p := model.Project {
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "a", name = "Input"}},
		patterns    = []model.Pattern{{id = "p", name = "Take", length = 8 * model.BAR}},
		clips       = []model.Clip{{id = "rec", track = "a", pattern = "p"}},
	}
	plan := new(audio.Plan)
	defer free(plan)
	plan.rate, plan.length, plan.recording = RATE, 16 * RATE, true
	e := new(Editor)
	defer free(e)
	e.current = &Snapshot{project = &p, plan = plan, revision = 7}
	e.arranged_ticks = song_end(&p)
	frames := make([][2]f32, 16 * 8000)
	defer delete(frames)
	wave := make_clip_wave(frames, 8000)
	defer delete(wave.storage)
	e.clip_waves[0] = &wave
	initial_timeline(e)
	reindex(&e.grid, &p)
	defer delete(e.grid.rows)
	v := enter_panel(c, .Arrangement, {136, 27, 906, 381}, true)
	defer leave_panel(c, v, true)
	l := layout(c, e)
	_, last, step := clock_marks(timeline_window(e), model.clock(&p), c.w - LEFT - PAD)
	testing.expect(t, l.lane > 250 && last == 16_000 && step == 2000)
	plan.recording = false
	testing.expect_value(t, layout(c, e), l)
	c.mx, c.my = LEFT + (c.w - LEFT - PAD) / 2, LANES + 8
	a: Action
	arrangement(c, e, l, &a)
	testing.expect(t, a.op == .Move && !a.grip)
	c.my = LANES + 100
	arrangement(c, e, l, &a)
	if !testing.expect(t, a.op == .Ruler) {return}
	press(c, e, a, false)
	testing.expect_value(t, display_frame(e), 8 * RATE)
	c.mx += 101
	motion(c, e)
	testing.expect(t, display_frame(e) > 8 * RATE)
	finish_scrub(e, true)
	testing.expect_value(t, display_frame(e), 0)
	c.my = LANES + l.lane - 15
	arrangement(c, e, l, &a)
	testing.expect(t, a.op == .Ruler)
	x := c.mx
	press(c, e, a, false, s.KMOD_SHIFT | s.KMOD_ALT)
	c.mx -= 37
	motion(c, e)
	release(e)
	testing.expect_value(
		t,
		selection(&e.rt),
		Section{ruler_tick(c, e, c.mx, 1), ruler_tick(c, e, x, 1)},
	)
	testing.expect(t, selection(&e.rt).first % STEP != 0 && e.current.revision == 7)
	e.recording_view = false
	l = layout(c, e)
	c.my = LANES + 50
	arrangement(c, e, l, &a)
	testing.expect(t, l.lane == 86 && a.op == .Move)
}

// A split through a ramp must keep the original phase. Transients immediately
// outside the cut must not leak from the coarse overview into this fragment.
@(test)
clip_wave_slice :: proc(t: ^testing.T) {
	frames := make([][2]f32, 9600)
	defer delete(frames)
	for &f in frames {f = {0.5, -0.25}}
	a := model.Audio_Clip {
		rate         = RATE,
		frames       = len(frames),
		origin_tick  = 120,
		origin_frame = 1021,
		start_frame  = 2017,
		end_frame    = 7135,
		fade_start   = 1517,
		fade_end     = 7135,
		fade_in      = 1000,
		fade_out     = 1500,
	}
	frames[a.start_frame - 1], frames[a.end_frame] = [2]f32{1, -1}, [2]f32{1, -1}
	w := make_clip_wave(frames, RATE)
	defer delete(w.storage)
	view := Time_Window{120, 320} // 8000 source frames, not aligned to the cut.
	tick := model.tick_at_source(a, 120000, a.start_frame)
	left, right := a.start_frame - a.origin_frame, a.end_frame - a.origin_frame
	tempo := model.Clock {
		base_milli = 120000,
	}
	cols := clip_columns(&w, view, tick, tempo, 8000, a, frames)
	for x in ([2]int{left - 1, right}) {
		_, ok := clip_column(cols, x, x + 1)
		testing.expect(t, !ok)
	}
	for x in ([3]int{left, left + 1200, right - 750}) {
		peak, ok := clip_column(cols, x, x + 1)
		want := f32(0.5 if x == left + 1200 else 0.25)
		testing.expect(
			t,
			ok && abs(peak.high.x - want) < 0.001 && peak.low.y == -0.5 * peak.high.x,
		)
		testing.expect_value(t, peak.high, peak.low)
	}
	// Compare one overview column through one pixel per source frame.
	a.fade_in, a.fade_out = 0, 0
	for width in ([5]int{1, 3, 19, 1024, 8000}) {
		cols = clip_columns(&w, view, tick, tempo, width, a, frames)
		for i in 0 ..< width {
			peak, ok := clip_column(cols, i, i + 1)
			visible := (i + 1) * 8000 > left * width && i * 8000 < right * width
			testing.expect_value(t, ok, visible)
			if ok {
				testing.expect_value(t, peak.low, frames[a.start_frame])
				testing.expect_value(t, peak.high, peak.low)
			}
		}
	}
	a.end_frame = a.start_frame + 1
	cols = clip_columns(&w, view, tick, tempo, 1, a, frames)
	peak, ok := clip_column(cols, 0, 1)
	testing.expect(t, ok && peak.high == frames[a.start_frame] && peak.low == peak.high)
}

@(test)
clip_wave_fade_targets :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	p := model.Project {
		tempo_milli = 120000,
	}
	e.current = &Snapshot{project = &p}
	e.nav.timeline = {0, model.BAR}
	c := Canvas {
		w = LEFT + 400 + PAD,
	}
	b := Box{LEFT + 2, 40, 396, 80}
	a := model.Audio_Clip {
		rate      = RATE,
		frames    = 96000,
		end_frame = 96000,
		fade_end  = 96000,
	}
	target := clip_fade_handles(&c, e, b, a)
	testing.expect_value(t, target[0], Box{b.x, b.y, 11, 11})
	testing.expect_value(t, target[1], Box{b.x + b.w - 11, b.y, 11, 11})
	a.fade_in, a.fade_out = 24000, 48000
	target = clip_fade_handles(&c, e, b, a)
	testing.expect_value(t, target[0].x + 5, LEFT + 100)
	testing.expect_value(t, target[1].x + 5, LEFT + 200)
	a.fade_in = 48000
	target = clip_fade_handles(&c, e, b, a)
	testing.expect(t, target[0].x + 11 <= target[1].x)
	e.nav.timeline.first = 3 * model.PPQ
	testing.expect_value(t, clip_fade_handles(&c, e, b, a), [2]Box{})
	e.nav.timeline.first = 0
	b.w = 18
	testing.expect_value(t, clip_fade_handles(&c, e, b, a), [2]Box{})
}
