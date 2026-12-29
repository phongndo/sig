package main

import "../../src/api"
import "../../src/audio"
import "../../src/model"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"

// One input or pending placement at a time. The original snapshot remains
// borrowed until the transaction finishes, including while permission is
// pending. A revision number alone cannot identify a replaced bundle.
Recorder :: struct {
	input:      Capture,
	view:       Capture_View,
	base:       ^Snapshot,
	offset:     int,
	next_meter: u64,
	job:        ^Placement,
}

Placement :: struct {
	worker:            ^thread.Thread,
	root, path:        string,
	base, result:      ^Snapshot,
	listen:            Listen_State,
	tick, start_frame: int,
	from_device:       bool,
	receipt:           api.Commit,
	status:            Report,
}

record_busy :: proc(e: ^Editor) -> bool {return e.recorder.base != nil}

record_enabled :: proc(e: ^Editor) -> bool {
	if !record_busy(e) {return !edit_busy(e) && !e.swap.active && !e.starter.active}
	return e.recorder.input.job != nil && capture_poll(&e.recorder.input).active
}

@(private)
record_retain :: proc(e: ^Editor) {
	r := &e.recorder
	assert(r.base == nil && e.current != nil)
	sync.atomic_add(&e.current.borrows, 1)
	r.base = e.current
	r.offset = e.settings.current.recording_offset_frames
	r.view = capture_poll(&r.input)
	notice(e, "")
}

@(private)
record_release :: proc(e: ^Editor) {
	r := &e.recorder
	click_record_stop(&e.rt)
	count_reset(&e.rt)
	if r.base != nil {sync.atomic_sub(&r.base.borrows, 1)}
	r^ = {}
}

record_stop :: proc(e: ^Editor) {
	r := &e.recorder
	if r.input.job == nil {return}
	capture_stop(&r.input)
	click_record_stop(&e.rt)
	r.view = capture_poll(&r.input)
}

@(private)
record_clock :: proc(e: ^Editor) -> Capture_Clock {
	return {
		frame = &e.rt.frame,
		anchor = &e.rt.click.anchor,
		before = sync.atomic_load(&e.rt.click.anchor.word),
		tempo = e.current.project.tempo_milli,
		meter = model.resolved_meter(e.current.project.meter),
	}
}

@(private)
record_prepare :: proc(e: ^Editor) -> (clock: Capture_Clock, why: string) {
	clock = record_clock(e)
	bars := e.settings.current.recording_count_in_bars
	if bars == 0 || transport_running(&e.rt) {return}
	if !e.device {return {}, "Connect an output or turn off count-in in Recording"}
	frame := transport_position(&e.rt)
	w := playback_window(&e.rt, e.current, sync.atomic_load(&e.rt.once))
	outside := w.end > w.start && (frame < w.start || frame >= w.end)
	if outside {frame = w.start}
	plan := e.current.plan
	backing := plan != nil && frame < plan.length
	// A pending tempo edit would normally transfer the previous cursor by
	// musical time. Explicitly park the new graph at the take's sample.
	if outside || backing && sync.atomic_load(&e.rt.pending) != nil {
		transport_seek(&e.rt, frame)
	}
	clock.lead = count_begin(&e.rt, bars, frame, clock.tempo, clock.meter, backing)
	if clock.lead.count == nil {return {}, "Cannot start the count-in at this position"}
	return
}

record_toggle :: proc(e: ^Editor) {
	if record_busy(e) {record_stop(e); return}
	if edit_busy(e) {edit_refuse(e, "Wait for the edit before recording"); return}
	if !record_enabled(e) {return}
	clock, why := record_prepare(e)
	if why != "" {notice(e, why, true); return}
	if problem := capture_begin(&e.recorder.input, e.root, e.settings.capture.choice, clock);
	   problem != "" {
		count_reset(&e.rt)
		notice(e, problem, true)
		return
	}
	record_retain(e)
}

@(private)
placement_worker :: proc(j: ^Placement) {
	s := j.result
	vm.arena_free_all(&s.arena)
	context.allocator = vm.arena_allocator(&s.arena)
	args := make(json.Object)
	args["path"] = j.path
	args["expected_revision"] = i64(j.base.revision)
	if j.from_device {
		args["name"] = fmt.aprintf("Take %d", j.base.revision + 1)
		args["start_frame"] = i64(j.start_frame)
	} else {
		args["start_tick"] = i64(j.tick)
	}
	if !invoke(
		j.root,
		&j.status,
		"audio_import",
		strings.clone(encode(args)),
		&j.receipt,
		&j.base.validated,
	) {return}
	s.validated = j.receipt.validated
	compile_snapshot(j.root, s, j.receipt.state, &j.listen)
}

@(private)
placement_notice :: proc(e: ^Editor, why, path: string) {
	if path == "" {notice(e, why, true); return}
	_, leaf := os.split_path(path)
	notice(e, fmt.tprintf("Saved in recordings/%s   ·   %s", leaf, why), true)
}

// The worker exclusively owns the result arena up to join. No mutable
// editor state is accessed by the worker. Keep all paths in the UI heap.
@(private)
placement_start :: proc(
	e: ^Editor,
	path: string,
	tick := 0,
	from_device := false,
	start_frame := 0,
) {
	r := &e.recorder
	j := new(Placement)
	j.root, j.path = e.root, strings.clone(path)
	j.base, j.tick, j.from_device = r.base, tick, from_device
	if from_device {
		j.start_frame = start_frame
		j.tick = model.tick_at_frame(max(0, start_frame), r.base.project.tempo_milli, RATE)
	}
	j.result = snapshot_slot(e)
	sync.atomic_add(&j.result.borrows, 1)
	j.listen.bus = e.listen.bus
	if len(e.listen.lanes) != 0 {
		j.listen.lanes = make([dynamic]Listen_Row, len(e.listen.lanes))
		copy(j.listen.lanes[:], e.listen.lanes[:])
	}
	r.job = j
	j.worker = thread.create_and_start_with_poly_data(j, placement_worker)
	if j.worker == nil {
		placement_notice(e, "Cannot start audio import", path if from_device else "")
		placement_release(e, false)
	}
}

@(private)
placement_release :: proc(e: ^Editor, published: bool) {
	j := e.recorder.job
	if !published {audio.release_assets(&j.result.assets)}
	sync.atomic_sub(&j.result.borrows, 1)
	delete(j.path)
	delete(j.listen.lanes)
	free(j)
	record_release(e)
}

@(private)
placement_finish :: proc(e: ^Editor, closing: bool) -> bool {
	j := e.recorder.job
	if j == nil {return false}
	if !closing &&
	   (!thread.is_done(j.worker) || e.drag.action.op != .None || e.rename.active) {return false}
	thread.join(j.worker)
	thread.destroy(j.worker)
	published := false
	defer {placement_release(e, published)}
	if closing {return false}
	if s := &j.status; s.error {
		placement_notice(e, string(s.hint[:s.hint_size]), j.path if j.from_device else "")
		return true
	}

	// A different writer can win between the disk commit and plan
	// publication. Never replace a newer display with an older receipt.
	info, why := os.lstat(e.manifest, context.temp_allocator)
	if why != nil ||
	   e.current != j.base ||
	   info.inode != j.receipt.inode ||
	   info.modification_time != j.receipt.modified {
		if refresh(e, true) {notice(e, "Audio added   ·   Project refreshed")}
		return true
	}
	e.modified, e.inode = j.receipt.modified, j.receipt.inode
	present(e, j.result, true)
	published = true
	p := j.result.project
	select_clip(e, len(p.clips) - 1)
	e.first_track = max(0, len(p.tracks) - 1)
	e.first_sound = e.grid.row
	reveal_panel(e, .Arrangement)
	if v := timeline_window(e); f64(j.tick) < v.first || f64(j.tick) >= v.first + v.span {
		timeline_to(e, max(0, j.tick - int(v.span / 8)))
	}
	if len(p.clips) == 1 {fit_timeline(e, false)}
	if j.start_frame < 0 {
		notice(
			e,
			fmt.tprintf(
				"Added %s   ·   Skipped %d frame%s before zero. Full WAV kept.",
				p.tracks[len(p.tracks) - 1].name,
				-j.start_frame,
				"" if j.start_frame == -1 else "s",
			),
		)
		return true
	}
	notice(
		e,
		fmt.tprintf(
			"Added %s   ·   Undo removes the track and keeps the source",
			p.tracks[len(p.tracks) - 1].name,
		),
	)
	return true
}

import_audio :: proc(e: ^Editor, path: string, tick: int) {
	if edit_busy(e) {defer_file(e, path, .AudioTrack, tick); return}
	if record_busy(e) {notice(e, "Finish the current take or audio import first", true); return}
	record_retain(e)
	placement_start(e, path, tick = tick)
}

File_Target :: struct {
	valid, snapped: bool,
	tick:           int,
}

// Both the insertion guide and the final edit resolve the coordinates
// from SDL's DropEvent, independent of the last internal mouse motion.
file_target :: proc(e: ^Editor, x, y: int, snap: bool) -> File_Target {
	g := &e.space.geometry
	if !g.visible[.Arrangement] {return {}}
	b := g.panel_rects[.Arrangement]
	width := b.w - GUTTER - PAD
	if width <= 0 ||
	   x < b.x + GUTTER ||
	   x >= b.x + b.w - PAD ||
	   y < b.y + TABS ||
	   y >= b.y + b.h {return {}}
	view := timeline_window(e)
	raw := time_at(view, x - b.x - GUTTER, width)
	if step := clip_grid(e); snap && step > 1 {
		// Do not cue an off-screen beat at a window edge. A boundary
		// exactly on the right edge is the next visible bar's downbeat.
		first := int(math.ceil(view.first / f64(step)))
		last := min(int(view.first + view.span), model.MAX_TICK) / step
		if first <= last {
			line := clamp(int(raw / f64(step) + 0.5), first, last)
			return {true, true, line * step}
		}
	}
	return {true, false, clamp(int(raw + 0.5), 0, model.MAX_TICK)}
}

// A file over the time axis creates its own lane. Elsewhere keep the
// existing instrument drop and New from recording workflows.
drop_on_timeline :: proc(e: ^Editor, path: string, x, y: int, snap := false) -> bool {
	target := file_target(e, x, y, snap)
	if !target.valid {return false}
	lower := strings.to_lower(path, context.temp_allocator)
	is_score := midi_path(lower)
	if !is_score &&
	   !strings.has_suffix(lower, ".wav") &&
	   !strings.has_suffix(lower, ".mp3") &&
	   !strings.has_suffix(lower, ".flac") {return false}
	tick := target.tick
	if is_score {import_score(e, path, tick)} else {import_audio(e, path, tick)}
	return true
}

record_poll :: proc(e: ^Editor, now: u64, closing := false) -> bool {
	r := &e.recorder
	if r.job != nil {return placement_finish(e, closing)}
	if r.input.job == nil {return false}
	v := capture_poll(&r.input)
	if !e.device && v.active {count_cancel(r.input.job.clock.lead, .Failed)}
	if v.done {
		click_record_stop(&e.rt)
		tempo := r.base.project.tempo_milli
		start := r.input.job.start_frame + r.offset
		problem := v.problem
		if problem == "" && v.path != "" {
			if start <= -v.frames {
				problem = "The offset puts the entire take before zero"
			} else if start > model.frame(model.MAX_TICK, tempo, RATE) - v.frames {
				problem = "The take extends past the timeline"
			}
		}
		if problem != "" || v.path == "" {
			if problem ==
			   "" {notice(e, "Count-in cancelled")} else {placement_notice(e, problem, v.path)}
			capture_close(&r.input)
			record_release(e)
		} else {
			// Start a placement only after capture has published a complete RIFF.
			path := strings.clone(v.path, context.temp_allocator)
			capture_close(&r.input)
			r.view = {}
			placement_start(e, path, from_device = true, start_frame = start)
			if closing && r.job != nil {placement_finish(e, true)}
		}
		return true
	}
	if v.ready == r.view.ready &&
	   v.finishing == r.view.finishing &&
	   now < r.next_meter {return false}
	r.view = v
	r.next_meter = now + 24
	return true
}

record_close :: proc(e: ^Editor) {
	r := &e.recorder
	if r.input.job != nil {
		record_stop(e)
		thread.join(r.input.worker)
		thread.destroy(r.input.worker)
		r.input.worker = nil
	}
	if record_busy(e) {record_poll(e, 0, true)}
}

// Reserve fixed positions so transients never shift the readout.
record_footer :: proc(c: ^Canvas, e: ^Editor) {
	r := &e.recorder
	y := c.h - FOOT
	if r.job != nil {
		icon(c, {6, y, 26, FOOT}, .Clock, c.theme.accent)
		label(c, {36, y, 350, FOOT}, "Adding audio track…", c.theme.fg, .Caption)
		return
	}
	if s := sync.atomic_load(&e.rt.click.count.state); s.phase == .Counting {
		clock := r.input.job.clock
		pulses := clock.meter.numerator
		ticks := model.bar_ticks(clock.meter)
		total := model.frame(int(s.bars) * ticks, clock.tempo, RATE)
		since := total - int(s.left)
		pos := model.tick_at_frame(since, clock.tempo, RATE)
		phase := sync.atomic_load(&e.rt.click.count.pickup)
		beat :=
			model.tick_at_frame(since + phase, clock.tempo, RATE) %
			ticks /
			model.beat_ticks(clock.meter)
		ink := c.theme.accent
		icon(c, {6, y, 24, FOOT}, .Clock, ink)
		label(c, {33, y, 98, FOOT}, "Count-in", ink, .Bold)
		figures(
			c,
			{132, y, 38, FOOT},
			fmt.tprintf("%d/%d", pos / ticks + 1, int(s.bars)),
			c.theme.dim,
			.Body,
		)
		figures(c, {182, y, 38, FOOT}, fmt.tprintf("%02d", beat + 1), c.theme.fg, .Body)
		for i in 0 ..< pulses {
			x := 130 * i / pulses
			w := 130 * (i + 1) / pulses - x - 2
			fill(c, {236 + x, y + FOOT / 2 - 2, w, 5}, ink if i == beat else c.theme.keyline)
		}
		label(c, {384, y, 223, FOOT}, "Stop to cancel", c.theme.dim, .Caption)
		return
	}
	v := r.view
	color := c.theme.warn if v.ready else c.theme.accent
	icon(c, {6, y, 24, FOOT}, .Record, color)
	state := "Recording" if v.ready else "Saving take" if v.finishing else "Opening input"
	if sync.atomic_load(&e.rt.click.count.state).phase == .Cancelled {state = "Cancelling"}
	label(c, {33, y, 98, FOOT}, state, color, .Bold)
	ms := v.frames * 1000 / RATE
	figures(
		c,
		{134, y, 86, FOOT},
		fmt.tprintf("%02d:%02d.%03d", ms / 60000, ms / 1000 % 60, ms % 1000),
		c.theme.fg,
		.Body,
	)
	meter(c, {236, y + FOOT / 2 - 2, 130, 5}, v.peak)
	label(c, {384, y, 223, FOOT}, "Stop to finish the take", c.theme.dim, .Caption)
}
