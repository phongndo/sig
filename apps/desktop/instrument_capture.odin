package main

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import bridge "../../src/monitor"
import "core:math"
import "core:sync"
import "core:time"

// Belongs to a single armed snapshot. The disk thread publishes only after
// the WAV is open and withdraws the tap before its last drain. The UI pins
// the slot through capture_close, independent of monitor page retirement.
@(private)
Instrument_Tap :: struct {
	current: ^Capture_Job,
	writing: bool,
	peak:    u32, // pre-fader peak since the previous UI refresh, Q16
}

instrument_capture_begin :: proc(
	c: ^Capture,
	root: string,
	rt: ^Playback,
	slot: ^Snapshot,
	lead := Count_Request{},
) -> string {
	if c == nil || rt == nil || slot == nil || audio.live_track(slot.plan) < 0 {
		return "Start a live instrument first"
	}
	page := sync.atomic_load(&slot.input.current)
	if page == nil || page != sync.atomic_load(&rt.monitor.current) || page.audition {
		return "Start a live instrument first"
	}
	if sync.atomic_load(&slot.tap.current) != nil {return "Finish the current take first"}
	plan := slot.plan
	// record_prepare latched the complete project clock. Refuse a stale
	// instrument graph even if it still has the same starting BPM.
	if plan.tempo_id !=
	   rt.click.map_id {return "Tempo changed before recording. Reopen the instrument."}
	if plan.meter_id != rt.click.meter_id {
		return "Meter changed before recording. Reopen the instrument."
	}
	clock := Capture_Clock {
		lead   = lead,
		anchor = &rt.click.anchor,
		before = sync.atomic_load(&rt.click.anchor.word),
		tempo  = plan.tempo_milli,
	}
	if plan.beat_ticks > 0 {
		clock.meter = {plan.bar_ticks / plan.beat_ticks, 4 * model.PPQ / plan.beat_ticks}
	}
	return capture_launch(c, root, capture_worker, clock = clock, instrument = slot)
}

// On deliberate Stop, call capture_stop first. On unexpected loss, call
// this on the UI thread before detaching the monitor. A late disconnect
// must never turn an already stopped take into an interrupted recording.
instrument_capture_interrupt :: proc(c: ^Capture) {
	j := c.job
	if j == nil ||
	   j.instrument == nil ||
	   sync.atomic_load(&j.stop) ||
	   sync.atomic_load(&j.done) {return}
	sync.atomic_store(&j.interrupted, true)
	sync.atomic_store(&j.stop, true)
}

@(private)
capture_instrument :: proc(j: ^Capture_Job, writer: ^files.Writer) -> string {
	if sync.atomic_load(&j.stop) {return ""}
	tap := &j.instrument.tap
	if _, ok := sync.atomic_compare_exchange_strong(&tap.current, nil, j); !ok {
		return "Finish the current take first"
	}
	defer {
		sync.atomic_store(&tap.current, nil)
		// Wait only on the disk thread. The device may have stopped already,
		// so never require another callback to acknowledge retirement.
		for sync.atomic_load(&tap.writing) {time.sleep(time.Millisecond)}
		bridge.finish_performance(j.transcript, j.start_frame, sync.atomic_load(&j.produced))
	}
	return capture_stream(j, writer)
}

// The disk worker may borrow the transcript once capture_save returns,
// before publishing done. Do not pass the slice beyond capture_close.
instrument_job_performance :: proc(j: ^Capture_Job) -> (bridge.Performance, string) {
	if j == nil {return {}, "No instrument capture"}
	return bridge.performance(j.transcript)
}

// UI reader. Copy notes into independently owned memory before closing
// the capture if any subsequent task must outlive it.
instrument_performance :: proc(c: ^Capture) -> (bridge.Performance, string) {
	if c == nil || c.job == nil {return {}, "No instrument capture"}
	if !sync.atomic_load(&c.job.done) {return {}, "Instrument capture is still active"}
	return instrument_job_performance(c.job)
}

// One callback producer. Announce before the authoritative pointer load.
// If the disk thread has withdrawn the tap, the second load returns nil.
@(private)
instrument_tap_acquire :: proc "contextless" (tap: ^Instrument_Tap) -> ^Capture_Job {
	if sync.atomic_load(&tap.current) == nil {return nil}
	sync.atomic_store(&tap.writing, true)
	j := sync.atomic_load(&tap.current)
	if j == nil {sync.atomic_store(&tap.writing, false)}
	return j
}

// Both playback and the plug-in tap run on the same device clock.
// device_output splits the callback exactly on the downbeat. Continue
// consuming the live ring during count-in, but exclude that prefix from
// both files. A note held at the split is recovered from the next block.
@(private)
instrument_count_ready :: proc "contextless" (j: ^Capture_Job) -> bool {
	clock := j.clock
	lead := clock.lead
	if lead.count == nil {return true}
	s := sync.atomic_load(&lead.count.state)
	if s.generation != lead.waiting.generation {return false}
	if s.phase == .Started {return true}
	if s.phase == .Waiting && !sync.atomic_load(&j.stop) {
		click_arm(clock.anchor, clock.before, lead.frame, clock.tempo, clock.meter)
		_ = count_activate(lead)
	} else if s.phase == .Counting {
		// Let the disk worker distinguish long bars from a stopped device.
		sync.atomic_store(&j.skipped, int(lead.waiting.left - s.left))
	}
	return false
}

// Record only the pre-mixer stereo input, after the bridge's gain and
// ramps. Never insert the synthesized fade that conceals an underrun.
// The first consumed sample anchors one linear take even across song EOF.
@(private)
instrument_capture_write :: proc "contextless" (
	j: ^Capture_Job,
	input: [][2]f32,
	consumed, frame: int,
) {
	if sync.atomic_load(&j.stop) {return}
	start := sync.atomic_load(&j.produced)
	space := CAPTURE_RING - (start - sync.atomic_load(&j.consumed))
	n := min(consumed, space, CAPTURE_LIMIT - start)
	if start == 0 && n > 0 {
		j.start_frame = frame
		clock := j.clock
		if clock.anchor != nil && clock.lead.count == nil {
			click_arm(clock.anchor, clock.before, frame, clock.tempo, clock.meter)
		}
	}
	for v, i in input[:n] {
		offset := ((start + i) & (CAPTURE_RING - 1)) * 2
		// Same signed PCM16 rounding as offline export.
		left := i16(clamp(math.round(v.x * 32768), -32768, 32767))
		right := i16(clamp(math.round(v.y * 32768), -32768, 32767))
		j.pcm[offset], j.pcm[offset + 1] = left, right
		capture_meter(j, max(abs(int(left)), abs(int(right))))
	}
	capture_produced(j, start, n, consumed)
	if consumed < len(input) && !sync.atomic_load(&j.stop) {
		j.underrun = true
		sync.atomic_store(&j.stop, true)
	}
}
