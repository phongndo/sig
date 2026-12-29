package main

import bridge "../../src/monitor"
import "core:sync"

// The note window is local to an explicitly opened instrument. The arm
// button never opens a microphone and does not borrow the hardware offset.
instrument_record_toggle :: proc(e: ^Editor) {
	b, m, r := &e.plugin, &e.monitor, &e.recorder
	if r.instrument {
		record_stop(e)
		return
	}
	if !m.ready || m.job == nil || m.job.audition || m.stopping || !e.device {return}
	if b.job != nil ||
	   !b.active ||
	   b.page != m.source ||
	   !plugin_ready(b) ||
	   b.bank.mode != .Closed ||
	   b.choosing {return}
	if record_busy(e) || !record_enabled(e) || m.retiring != nil {
		notice(&b.status, "Wait for the previous take or edit", true)
		return
	}
	if !plugin_current(e) || e.current != m.job.base || e.root != m.job.root {
		notice(&b.status, "The project changed. Reopen Plug-ins before recording.", true)
		return
	}
	if !plugin_number_done(b) {return}
	clock, why := record_prepare(e)
	if why != "" {
		notice(&b.status, why, true)
		return
	}
	if err := instrument_capture_begin(&r.input, e.root, &e.rt, m.job.armed, clock.lead);
	   err != "" {
		count_reset(&e.rt)
		notice(&b.status, err, true)
		return
	}
	record_retain(e)
	r.instrument, r.offset, r.track = true, 0, mix_id(m.job.track)
	b.status = {}
}

// The recording commit can append a sample, pattern, clip and (only in an
// empty project) a strip. The old IDs still name the same sources. A verified
// receipt lets us keep the live instance and its unsaved settings, without
// reopening third-party code or replacing any other editor's revision.
instrument_resume :: proc(e: ^Editor, j: ^Placement) -> ^Snapshot {
	if !e.recorder.instrument {return nil}
	b, m := &e.plugin, &e.monitor
	if !b.active || !plugin_current(e) || b.job != nil || b.choosing {return nil}
	p := j.result.project
	track := p.clips[len(p.clips) - 1].track
	b.revision, b.inode, b.modified = j.result.revision, j.receipt.inode, j.receipt.modified
	plugin_unstage(b)
	b.track_count = len(p.tracks)
	if b.track.n == 0 {b.track = mix_id(track)}
	if j.armed == nil ||
	   !m.ready ||
	   m.stopping ||
	   m.job == nil ||
	   m.job.base != j.base ||
	   m.source != b.page ||
	   m.job.audition ||
	   m.retiring != nil {return nil}
	if j.armed.plan == nil {
		notice(&b.status, "Take saved. Live playback could not restart.", true)
		return nil
	}
	// Only the UI touches these fields after the worker signals Playing.
	// Keep the previous consumer connected until the device adopts the
	// new plan. Only the active plan consumes input, even during a fade.
	m.retiring = m.job.armed
	m.job.armed, j.armed = j.armed, nil
	sync.atomic_add(&j.result.borrows, 1)
	sync.atomic_sub(&m.job.base.borrows, 1)
	m.job.base, m.job.track = j.result, track
	bridge.connect(&m.job.armed.input, m.job.region.page)
	return m.job.armed
}

// UI thread only. Once there is just our borrow, neither the callback
// nor a queued publication can select the previous input. An explicit
// stop detaches both inputs and waits only for any outstanding read.
instrument_retire :: proc(m: ^Monitor) -> bool {
	old := m.retiring
	if old == nil {return true}
	if !m.stopping && sync.atomic_load(&old.borrows) != 1 {return false}
	bridge.connect(&old.input, nil)
	if !bridge.quiescent(&old.input) {return false}
	sync.atomic_sub(&old.borrows, 1)
	m.retiring = nil
	return true
}
