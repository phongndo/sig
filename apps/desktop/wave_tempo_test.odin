package main

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:math"
import "core:os"
import "core:testing"

// One column crosses three changes. The transients either side of that
// column's cut must never leak into its peaks, even at overview zoom.
@(test)
wave_tempo_peaks :: proc(t: ^testing.T) {
	clock := model.Clock {
		120000,
		{
			{tick = 960, tempo_milli = 60000},
			{tick = 961, tempo_milli = 240000},
			{tick = 963, tempo_milli = 60000},
		},
	}
	if !testing.expect(t, model.index_tempos(clock)) {return}
	for rate in ([3]int{44100, 48000, 96000}) {
		frames := make([][2]f32, 2 * rate)
		defer delete(frames)
		a := model.Audio_Clip {
			rate         = rate,
			frames       = len(frames),
			origin_tick  = 480,
			origin_frame = -137,
			start_frame  = rate / 4 - 300,
			end_frame    = rate / 4 + 5000,
		}
		frames[a.start_frame - 1] = {1, -1}
		frames[a.end_frame] = {1, -1}
		// The changes at 960 and 963 are at 24000 and 24075 output frames.
		frames[rate / 4 - 137] = {0.5, 0}
		frames[rate / 4 - 137 + rate / 20] = {0, -0.25}
		w := make_clip_wave(frames, rate)
		defer delete(w.storage)
		view := Time_Window{858.375, 512}
		for width in ([4]int{1, 32, 384, 768}) {
			cols := clip_columns(&w, view, 0, clock, width, a, frames)
			hits: [2]int
			for x in 0 ..< width {
				peak, ok := clip_column(cols, x, x + 1)
				if !ok {continue}
				testing.expect(t, peak.high.x <= 0.5 && peak.low.y >= -0.25)
				for frame, i in ([2]int{24000, 26400}) {
					if (i == 0 && peak.high.x == 0) || (i == 1 && peak.low.y == 0) {continue}
					hits[i] += 1
					want := window_head(view, frame, clock, width)
					testing.expect(t, abs(x - want) <= 2)
				}
			}
			testing.expect(t, hits[0] > 0 && hits[1] > 0)
		}
		// A long virtual origin and a one-frame trim keep the same phase.
		a.origin_frame = -model.MAX_AUDIO_PREROLL
		a.end_frame = a.start_frame + 1
		at := 12000 + f64(a.start_frame - a.origin_frame) / clip_source_step(rate)
		axis := clip_source_axis({frame_time(clock, at) - 0.25, 1}, clock, 400, a)
		testing.expect(t, math.abs(clip_x(axis, f64(a.start_frame)) - 100) < 0.001)
		testing.expect(t, math.abs(clip_at_x(axis, 100) - f64(a.start_frame)) < 0.001)
	}
}

@(test)
wave_tempo_project :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-wave-tempo-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e := new(Editor)
	defer free(e)
	e.root = fmt.tprintf("%s/Tempo.sigproj", dir)
	e.manifest = fmt.tprintf("%s/project.json", e.root)
	defer close_editor(e)
	if !testing.expect(t, request(e, "new", `{"name":"Tempo"}`) && refresh(e, true)) {return}
	if !testing.expect(
		t,
		edit(
			e,
			`{"op":"tempo.set","tick":960,"tempo_milli":60000},{"op":"tempo.set","tick":1920,"tempo_milli":240000}`,
		),
	) {return}

	// Both takes run from 1 s (tick 1440) to 2 s (tick 3840).
	for rate, i in ([2]int{44100, 8000}) {
		data := make([]byte, 44 + 2 * rate)
		defer delete(data)
		h := audio.header(rate, 1, rate)
		copy(data, h[:])
		name := "lead" if i == 0 else "close"
		file := fmt.tprintf("%s/%s.wav", dir, name)
		if !testing.expect(t, os.write_entire_file(file, data) == nil) {return}
		args := encode(struct {
			path, id:                      string,
			start_tick, expected_revision: int,
		}{file, name, 1440, e.current.revision})
		if !testing.expect(
			t,
			request(e, "audio_import", args) && refresh(e, true),
			string(e.hint[:e.hint_size]),
		) {return}
		if !testing.expect(t, e.current.plan != nil, e.current.problem) {return}
		// The rounded 32.32 44.1 kHz step falls just short after a second.
		testing.expect_value(t, e.current.plan.length, 2 * RATE + 1)
		if i == 0 {
			initial_timeline(e)
			testing.expect_value(t, timeline_window(e), Time_Window{0, model.BAR})
			select_clip(e, 0)
			wave_tempo_drag(t, e)
		}
	}
	if !testing.expect(t, edit(e, `{"op":"clip.mute","id":"close","value":true}`)) {return}
	select_clip(e, 0)
	toggle_take(e, 1)
	select_clip(e, 1)
	// 12 ticks at 60 BPM fit 12 ms. 40 ticks at 240 BPM do not.
	_, slow := fade_choice(e, {1680, 1692}, .Ready)
	_, fast := fade_choice(e, {2400, 2440}, .Ready)
	testing.expect(t, slow == "" && fast != "")
	cut := Section{1680, 3600}
	if !testing.expect(
		t,
		select_section(e, cut.first, cut.last) && take_status(e, cut) == .Ready,
	) {return}
	use_take(e, true)
	if !testing.expect(t, !e.error && refresh(e, true), string(e.hint[:e.hint_size])) {return}
	b := pair_at(e, 1)
	if !testing.expect(t, b != nil && e.current.plan != nil) {return}
	rise, fall := blend_spans(model.clock(e.current.project), b, 10)
	testing.expect(t, rise == 48 && fall == 192)
	clear_section(&e.rt)
	recall_pair(e, 1)
	testing.expect(t, selection(&e.rt) == cut && take_status(e, cut) == .Blended)
	testing.expect_value(t, display_frame(e), 60_000)
	a := selected_audio(e)
	testing.expect(t, a.rate == 8000 && a.start_frame == 2000 && a.end_frame == 7500)
}

@(private = "file")
wave_tempo_drag :: proc(t: ^testing.T, e: ^Editor) {
	c := Canvas {
		w = LEFT + 960 + PAD,
	}
	a := selected_audio(e)
	x, right := audio_bounds(&c, e, a)
	testing.expect(t, x == LEFT + 360 && right == LEFT + 960)
	first, last, step := clock_marks({960, 960}, model.clock(e.current.project), 960)
	testing.expect(t, first == 500 && last == 1500 && step == 100)
	first, _, _ = clock_marks({961, 960}, model.clock(e.current.project), 960)
	testing.expect_value(t, first, 600)
	b := model.Blend {
		start_tick   = 957,
		end_tick     = 2880,
		milliseconds = 5,
	}
	rise, fall := blend_spans(model.clock(e.current.project), &b, 10)
	// 75 frames at 120 BPM, then 165 at 60 BPM. The other ramp is at 240 BPM.
	testing.expect(t, rise == 63 && fall == 192)
	for edge, i in ([4]Audio_Edge{.TrimStart, .TrimEnd, .FadeIn, .FadeOut}) {
		start := x + 5 if i % 2 == 0 else right - 5
		c.mx = start + (360 if i % 2 == 0 else -240)
		e.drag = {
			x = start,
			moved = true,
			clip = {
				mode = .Resize,
				revision = e.current.revision,
				audio = audio_drag(&c, e, a, edge, false),
			},
		}
		drag_clip(&c, e, {})
		d := e.drag.clip.audio
		testing.expect_value(t, d.value, 11025 if edge == .FadeOut else 33075)
		src := audio_preview(a, d)
		b := Box{x + 2, 10, right - x - 4, 70}
		if i >= 2 {
			target := clip_fade_handles(&c, e, b, src)[i - 2]
			c.mx, c.my = target.x + 5, target.y + 5
			testing.expect(t, c.mx == LEFT + 720 && audio_edge_at(&c, e, b, src) == edge)
		} else {
			left, end := audio_bounds(&c, e, src)
			testing.expect_value(t, left if i == 0 else end, LEFT + 720)
		}
		c.mx = start
		drag_clip(&c, e, {})
		testing.expect_value(t, e.drag.clip.audio.value, d.initial)
	}
	e.drag = {}
	if !testing.expect(t, select_section(e, 1680, 2880)) {return}
	c.w = SIDE + WAVE_LEFT + WAVE_RIGHT + 800
	c.mx = SIDE + WAVE_LEFT + 400
	begin_scrub(&c, e, {op = .Seek, seek = .Waveform})
	testing.expect(t, display_frame(e) == 72000 && selection(&e.rt) == Section{1680, 2880})
	c.mx += 300
	scrub_to(&c, e)
	testing.expect_value(t, selection(&e.rt), Section{})
	finish_scrub(e, true)
	testing.expect(t, selection(&e.rt) == Section{1680, 2880})
	e.frame = 72001
	testing.expect_value(t, split_position(e, a), 22051)
	testing.expect(t, math.abs(wave_head(e, a) - 22050.91875) < 0.0001)
	clear_section(&e.rt)

	// Commit the mapped edge. Reopen and undo without changing the
	// original anchor or introducing a tick of playback drift.
	c.w = LEFT + 960 + PAD
	d := audio_drag(&c, e, a, .TrimStart, false)
	e.drag.clip.revision = e.current.revision
	d.value = d.initial + audio_drag_delta(e, &d, 360)
	e.drag = {}
	apply_audio_drag(e, d)
	if !testing.expect(t, !e.error && refresh(e, true), string(e.hint[:e.hint_size])) {return}
	trimmed := selected_audio(e)
	testing.expect(t, trimmed.start_frame == 33075 && trimmed.origin_tick == 1440)
	testing.expect_value(t, e.grid.clip.tick, 2880)
	if !testing.expect(t, request(e, "undo", "{}") && refresh(e, true)) {return}
	testing.expect(t, selected_audio(e).start_frame == 0 && e.grid.clip.tick == 1440)
}
