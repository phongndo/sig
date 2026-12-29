package main

import "../../src/analysis"
import "../../src/api"
import "../../src/audio"
import "../../src/model"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:thread"

// UI owns one worker or one result. The immutable request borrows only the
// song, so temporary Listen states and live devices cannot change the meter.
Measurement :: struct {
	worker:                     ^thread.Thread,
	base:                       ^Snapshot,
	root:                       string,
	cut:                        Section,
	revision, start, displayed: int,
	// Only these two fields cross the thread boundary before join.
	stop:                       bool,
	progress:                   int,
	status:                     Report,
	stats:                      audio.Stats,
	report:                     analysis.Loudness_Report,
	db:                         [len(analysis.Loudness_Meter{}.power)]f32,
}

Measure_Action :: enum {
	Inspect,
	Mix,
	Loop,
	Cancel,
	Peak,
}

measure_button :: proc(op: Measure_Action) -> Action {
	return mix_button(.Measure, int(op))
}

measuring :: proc(e: ^Editor) -> bool {
	return e.measurement != nil && e.measurement.worker != nil
}

can_measure :: proc(e: ^Editor) -> bool {
	return(
		!measuring(e) &&
		e.current != nil &&
		e.current.project != nil &&
		len(e.current.project.clips) > 0 &&
		!e.swap.active \
	)
}

@(private)
measurement_worker :: proc(j: ^Measurement) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	m := new(analysis.Loudness_Meter)
	why: string
	j.stats, j.report, why = api.measure_mix(
		m,
		j.base.project,
		j.root,
		RATE,
		j.cut.first,
		j.cut.last,
		stop = &j.stop,
		progress = &j.progress,
	)
	if why != "" {notice(&j.status, why, true); return}
	for power, i in m.power[:j.report.blocks] {
		level, ok := analysis.loudness_lufs(power).(f64)
		j.db[i] = f32(level) if ok else -160
	}
}

measurement_invalidate :: proc(e: ^Editor) {
	j := e.measurement
	if j == nil {return}
	if j.worker != nil {
		sync.atomic_store(&j.stop, true)
	} else {
		free(j)
		e.measurement = nil
	}
}

measurement_poll :: proc(e: ^Editor, wait := false) -> bool {
	j := e.measurement
	if j == nil || j.worker == nil {return false}
	if !wait && !thread.is_done(j.worker) {
		tenths := sync.atomic_load(&j.progress) / (RATE / 10)
		if tenths == j.displayed {return false}
		j.displayed = tenths
		return e.mix.page == .Loudness
	}
	thread.join(j.worker)
	thread.destroy(j.worker)
	delete(j.root)
	j.worker, j.root = nil, ""
	sync.atomic_sub(&j.base.borrows, 1)
	valid := e.current == j.base && !sync.atomic_load(&j.stop)
	j.base = nil
	if !valid {measurement_invalidate(e); return true}
	if j.status.error {notice(e, string(j.status.hint[:j.status.hint_size]), true)}
	return true
}

measurement_close :: proc(e: ^Editor) {
	measurement_invalidate(e)
	measurement_poll(e, true)
}

@(private)
measurement_start :: proc(e: ^Editor, cut: Section) {
	if !can_measure(e) {return}
	measurement_invalidate(e)
	j := new(Measurement)
	j.base, j.root, j.cut = e.current, strings.clone(e.root), cut
	j.revision = e.current.revision
	j.start = model.frame(cut.first, model.clock(j.base.project), RATE)
	sync.atomic_add(&j.base.borrows, 1)
	j.worker = thread.create_and_start_with_poly_data(j, measurement_worker)
	if j.worker == nil {
		sync.atomic_sub(&j.base.borrows, 1)
		delete(j.root)
		free(j)
		notice(e, "Cannot start mix measurement", true)
		return
	}
	e.measurement = j
}

measurement_action :: proc(e: ^Editor, action: Measure_Action) {
	switch action {
	case .Cancel:
		measurement_invalidate(e)
		return
	case .Peak:
		j := e.measurement
		if j == nil ||
		   j.worker != nil ||
		   j.status.error ||
		   j.revision != e.current.revision {return}
		if j.report.peak.peak <= 0 {return}
		pos := j.report.peak.location.frame
		end := last_seek_frame(e)
		if end < 0 || pos < 0 || pos >= j.stats.frames {return}
		at := min(j.start + pos, end)
		set_scrub_loop(e, sync.atomic_load(&e.rt.loop_ticks), at)
		transport_seek(&e.rt, at)
		reveal_measure_position(e, at)
		if at < j.start + pos {notice(e, "Peak in effect tail   ·   Parked at arrangement end")}
		return
	case .Inspect, .Mix, .Loop:
		if e.view != .Mixer || e.space.focus != .Mixer || !e.space.geometry.visible[.Mixer] {
			e.view = .Mixer
			reveal_panel(e, .Mixer)
		}
		mix_focus(e, -1)
		mix_page(&e.mix, .Loudness)
		if action == .Inspect {return}
		cut: Section
		if action == .Loop {
			cut = selection(&e.rt)
			if cut.last <= cut.first {return}
		}
		measurement_start(e, cut)
	}
}

reveal_measure_position :: proc(e: ^Editor, at: int) {
	tick := frame_to_tick(at, model.clock(e.current.project))
	if w := timeline_window(e); f64(tick) < w.first || f64(tick) >= w.first + w.span {
		timeline_to(e, max(0, tick - int(w.span / 6)))
	}
}

measurement_help :: proc(action: Measure_Action) -> string {
	switch action {
	case .Inspect:
		return "Open master loudness and true peak analysis"
	case .Mix:
		return "Measure saved mix and effect tails   ·   Excludes temporary listening changes"
	case .Loop:
		return "Measure saved mix inside the selected loop"
	case .Cancel:
		return "Cancel measurement   ·   Esc"
	case .Peak:
		return "Go to the strongest reconstructed peak"
	}
	unreachable()
}
