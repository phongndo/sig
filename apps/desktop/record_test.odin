package main

import "../../src/api"
import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import ma "vendor:miniaudio"

@(private)
record_feed :: proc(j: ^Capture_Job, w: ^files.Writer) -> string {
	d := ma.device {
		pUserData = j,
	}
	d.capture.channels = 2
	input: [8101][2]i16
	input[0] = {16384, -8192}
	input[8100] = {2048, 2048}
	// Deliver a deliberately non-silent lead so a one-frame slip fails
	// the exact file length and impulse comparison in record_device_offset.
	if lead := j.clock.lead; lead.count != nil {
		for n := int(lead.waiting.left); n > 0; n -= len(input) {
			capture_data(&d, nil, &input[0], u32(min(n, len(input))))
		}
	}
	capture_data(&d, nil, &input[0], 65)
	if !capture_drain(j, w) {return "Test recording write failed"}
	capture_data(&d, nil, &input[65], 8101 - 65)
	sync.atomic_store(&j.ready, true)
	start := time.tick_now()
	for !sync.atomic_load(&j.stop) {
		if time.tick_since(start) > 4 * time.Second {return "Test recording timed out"}
		time.sleep(time.Millisecond)
	}
	return ""
}

@(private)
record_synthetic :: proc(e: ^Editor, tick: int, extra := 0) -> bool {
	transport_seek(&e.rt, model.frame(tick, model.clock(e.current.project), RATE) + extra)
	clock, problem := record_prepare(e)
	if problem != "" {return false}
	why := capture_launch(&e.recorder.input, e.root, proc(j: ^Capture_Job) {
			j.problem = capture_save(j, record_feed)
			sync.atomic_store(&j.done, true)
		}, clock = clock)
	if why != "" {return false}
	record_retain(e)
	start := time.tick_now()
	for !e.recorder.view.ready {
		if time.tick_since(start) > 4 * time.Second || !record_busy(e) {return false}
		record_poll(e, 1)
		time.sleep(time.Millisecond)
	}
	if clock.lead.count != nil {
		out: [127][2]f32
		for n := int(clock.lead.waiting.left); n > 0; n -= len(out) {
			device_output(&e.rt, out[:])
		}
		if sync.atomic_load(&clock.lead.count.state).phase != .Started {return false}
	}
	return true
}

@(private)
wait_placement :: proc(e: ^Editor) -> bool {
	start := time.tick_now()
	for record_busy(e) {
		if time.tick_since(start) > 6 * time.Second {return false}
		record_poll(e, 1)
		time.sleep(time.Millisecond)
	}
	return true
}

@(test)
record_latch_and_meter :: proc(t: ^testing.T) {
	// After the first input block the transport rolls over to the loop
	// start. Both the recording and click must retain their original time.
	constant := model.BAR - 2
	original := model.frame(constant, 120_000, RATE) + 17
	frame := original
	rt := new(Playback)
	defer free(rt)
	j := new(Capture_Job)
	defer free(j)
	j.clock = {&frame, &rt.click.anchor, 0, 120_000, {4, 4}, {}}
	d := ma.device {
		pUserData = j,
	}
	d.capture.channels = 2
	pcm: [12000][2]i16
	pcm[0].x = -32768
	capture_data(&d, nil, &pcm[0], 128)
	frame = 0
	testing.expect(t, j.start_frame == original)
	// The first downbeat is 33 frames away, including the sub-tick offset.
	click_set(rt, true, 0)
	out, want: [256][2]f32
	process(rt, out[:])
	click_span(want[:], original, 120_000, RATE, 1)
	testing.expect(t, out == want && out[33].x > 0)
	testing.expect_value(t, j.peak, 32768)
	for at := 128; at < len(pcm); at += 221 {
		capture_data(&d, nil, &pcm[at], u32(min(221, len(pcm) - at)))
	}
	testing.expect_value(t, j.start_frame, original)
	testing.expect(t, j.peak > 12900 && j.peak < 13100)
	previous := j.peak
	j^ = {}
	capture_data(&d, nil, &pcm[0], len(pcm))
	testing.expect_value(t, j.peak, previous)
	// The user can stop while the driver is still delivering a first packet.
	before := rt.click.anchor.word
	j^ = {
		clock = {&frame, &rt.click.anchor, before, 120_000, {4, 4}, {}},
	}
	click_record_stop(rt)
	capture_data(&d, nil, &pcm[0], 128)
	testing.expect(t, rt.click.anchor.word == 2 << CLICK_EPOCH_SHIFT)
}

@(test)
record_to_arrangement :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-input-channels-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	root := fmt.tprintf("%s/Take library.sigproj", dir)
	e := Editor {
		root     = root,
		manifest = fmt.tprintf("%s/project.json", root),
		bars     = 8,
	}
	defer close_editor(&e)
	if !testing.expect(t, request(&e, "new", `{"name":"Session"}`) && refresh(&e, true)) {return}
	n := e.current.revision
	start := model.PPQ / 4
	ruler := Canvas {
		w  = LEFT + PAD + 1024,
		h  = 900,
		mx = LEFT + 8,
	}
	press(&ruler, &e, {op = .Seek}, false)
	release(&e)
	testing.expect_value(
		t,
		display_frame(&e),
		model.frame(start, e.current.project.tempo_milli, RATE),
	)
	if !testing.expect(t, record_synthetic(&e, start)) {return}
	original := strings.clone(e.recorder.input.job.path)
	defer delete(original)
	testing.expect(
		t,
		e.recorder.view.frames == 8101 &&
		e.recorder.view.peak > 0.28 &&
		e.recorder.view.peak < 0.30,
	)
	testing.expect(t, !watch_can_switch(&e, "2") && !os.exists(original))
	testing.expect(
		t,
		menu_checked(&e, {op = .Record}) && command_item(&e, .TransportRecord).enabled,
	)
	testing.expect(t, !command_item(&e, .FileImportAudio).enabled)
	dispatch(&e, {op = .Stop})
	if !testing.expect(t, wait_placement(&e) && !e.error, string(e.hint[:e.hint_size])) {return}
	p := e.current.project
	if !testing.expect(
		t,
		e.current.revision == n + 1 && e.current.plan != nil && len(p.audio_clips) == 1,
	) {return}
	testing.expect(t, !command_item(&e, .FileExportMidi).enabled)
	dispatch(&e, {op = .ExportMidi})
	testing.expect(t, e.error && e.job.worker == nil)
	testing.expect_value(t, string(e.hint[:e.hint_size]), "No MIDI notes to export")
	e.report = {}
	testing.expect(t, p.audio_clips[0].end_frame == 8101 && e.grid.clip.tick == start)
	testing.expect(t, recording_lane(&e) && sync.atomic_load(&e.rt.once))
	testing.expect(t, os.exists(original))
	// Exact onset and stereo polarity in the compiled result, across an
	// arbitrary recording callback split and a silent leading gap.
	buf := make([][2]f32, model.frame(start, p.tempo_milli, RATE) + 8101)
	defer delete(buf)
	cursor := e.current.seed
	audio.process(e.current.plan, &cursor, buf, false)
	offset := len(buf) - 8101
	testing.expect(t, buf[offset - 1] == [2]f32{} && buf[offset] == [2]f32{0.5, -0.25})
	testing.expect_value(t, buf[len(buf) - 1], [2]f32{0.0625, 0.0625})
	dispatch(&e, {op = .Undo})
	testing.expect(t, len(e.current.project.tracks) == 0 && os.exists(original))
	dispatch(&e, {op = .Redo})
	testing.expect(t, len(e.current.project.tracks) == 1)
	// Drag the same recording to a later timeline position. It must add a
	// second track, never repoint the first clip or open a new project.
	e.settings.current.recording_offset_frames = -48000
	c := Canvas {
		w = 1440,
		h = 900,
	}
	arrange_panels(&c, &e)
	b := e.space.geometry.panel_rects[.Arrangement]
	x, y := b.x + GUTTER + (b.w - GUTTER - PAD) / 2, b.y + TABS + 20
	tick := int(time_at(timeline_window(&e), x - b.x - GUTTER, b.w - GUTTER - PAD) + 0.5)
	testing.expect(t, !drop_on_timeline(&e, original, b.x, y))
	testing.expect(t, drop_on_timeline(&e, original, x, y))
	if !testing.expect(t, wait_placement(&e) && !e.error, string(e.hint[:e.hint_size])) {return}
	testing.expect(t, len(e.current.project.tracks) == 2 && e.grid.clip.tick == tick)
}

@(test)
record_conflict_and_quit :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-keep-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	root := fmt.tprintf("%s/Take.sigproj", dir)
	e := Editor {
		root     = root,
		manifest = fmt.tprintf("%s/project.json", root),
		bars     = 8,
	}
	defer close_editor(&e)
	if !testing.expect(t, request(&e, "new", `{"name":"Session"}`) && refresh(&e, true)) {return}
	if !testing.expect(t, record_synthetic(&e, 0)) {return}
	original := strings.clone(e.recorder.input.job.path)
	defer delete(original)
	edit(&e, `{"op":"track.create","id":"another","name":"Another"}`)
	if !testing.expect(t, !e.error, string(e.hint[:e.hint_size])) {return}
	reply := transport_request(&e, {request_id = "stop-take", op = .Stop})
	testing.expect(t, reply.ok && !reply.state.playing)
	if !testing.expect(t, wait_placement(&e) && e.error) {return}
	testing.expect(
		t,
		len(e.current.project.tracks) == 1 &&
		len(e.current.project.samples) == 0 &&
		os.exists(original),
	)
	testing.expect(t, strings.contains(string(e.hint[:e.hint_size]), "recordings/Take-"))
	if !testing.expect(t, record_synthetic(&e, 97)) {return}
	record_close(&e)
	{
		context.allocator = context.temp_allocator
		h, why := api.head(root)
		if !testing.expect(t, why == "", why) {return}
		testing.expect(t, len(h.project.audio_clips) == 1 && h.project.clips[0].tick == 97)
	}
}

click_control_and_record_hit_boxes :: proc(t: ^testing.T, c: ^Canvas) {
	p := model.Project {
		tempo_milli = 120000,
	}
	e := Editor {
		current = &Snapshot{project = &p},
	}
	if !testing.expect(t, configure_snapshot(c, 1060, 680, 1)) {return}
	ops := [6]Operation{.Back, .Play, .Stop, .Record, .Loop, .Click}
	for op, i in ops {
		b := transport_key(i)
		c.mx, c.my = b.x + b.w / 2, b.y + b.h / 2
		a: Action
		header(c, &e, &a)
		testing.expect_value(t, a.op, op)
		if op == .Click {
			press(c, &e, a, false)
			release(&e)
			testing.expect(t, click_view(&e.rt).enabled)
			press(c, &e, a, false)
			c.my += 14
			panel_motion(c, &e)
			testing.expect_value(t, click_view(&e.rt).db, CLICK_DEFAULT_DB - 7)
			cancel_drag(&e)
			testing.expect_value(t, click_view(&e.rt).db, CLICK_DEFAULT_DB)
		}
	}
	capture_settings(&e)
	defer settings_close(&e)
	for scale in ([2]int{2, 1}) {
		if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
		b := settings_area(c)
		positions := [7]int{188, 240, 291, 489, 540, 591, 390}
		for step, i in ([7]int{-480, -48, -1, 1, 48, 480, 0}) {
			c.mx = b.x + positions[i]
			c.my = b.y + 382
			e.settings.draft.recording_offset_frames = 19
			a: Action
			draw_settings(c, &e, &a)
			testing.expect_value(t, e.settings.draft.recording_offset_frames, 19)
			settings_press(c, &e, a, false)
			testing.expect_value(
				t,
				e.settings.draft.recording_offset_frames,
				19 + step if step != 0 else 0,
			)
		}
	}
}
