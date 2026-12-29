package main

import bridge "../../src/monitor"

import "core:mem/virtual"
import "core:sync"
import ma "vendor:miniaudio"

import "../../src/api"
import "../../src/audio"
import "../../src/model"

RATE :: 48000
FADE :: 128

// Single packed u64 transport control word (all seq_cst atomics):
//   bit 63      : PLAY      (1 = running, 0 = stopped/paused)
//   bit 62      : KEEP_POS  (1 = pause: hold cursor on playing -> !play)
//   bit 61      : HAS_SEEK  (1 = pending seek target in FRAME)
//   bits 45..60 : EPOCH     (16-bit monotonic producer counter; prevents EOF ABA)
//   bits 0..44  : FRAME     (45-bit clamped seek target, >23 years at 48 kHz)
CTRL_PLAY :: u64(1) << 63
CTRL_KEEP_POS :: u64(1) << 62
CTRL_HAS_SEEK :: u64(1) << 61
CTRL_EPOCH_SHIFT :: u64(45)
CTRL_EPOCH_MASK :: u64(0xFFFF) << CTRL_EPOCH_SHIFT
CTRL_FRAME_MASK :: (u64(1) << CTRL_EPOCH_SHIFT) - 1
CTRL_MAX_FRAME :: int(CTRL_FRAME_MASK)

// Workers can borrow a pair of slots for background compilation. Publication and active playback
// each own one counted borrow. During A/B the same plan can be both active
// and pending. Only the UI reclaims slots. All atomics are seq_cst.
Snapshot :: struct {
	assets:                 audio.Asset_Lease,
	// Each armed slot has a separate consumer. An old mixer can never
	// consume the start of a replacement instrument, even on rapid re-arm.
	input:                  bridge.Port,
	tap:                    Instrument_Tap,
	validated:              api.Validated,
	freezes:                ^Freeze_Cache,
	arena:                  virtual.Arena,
	project:                ^model.Project,
	revision:               int,
	undo_depth, redo_depth: int,
	origin:                 string,
	plan:                   ^audio.Plan,
	// Only the callback touches the pointed-to effect memory after publication.
	// This immutable seed lets resets retain the preallocated stream storage.
	seed:                   audio.Cursor,
	problem:                string,
	borrows:                i32,
	// The UI writes a complete balance then selects its 1-based row.
	// Each plan has its own mailbox. A reordered track can never receive
	// an old drag target, even when a control update races a plan swap.
	mix_row:                i32,
	mix_balance:            [audio.METER_TRACKS]u64,
}

// Independent one-shot audition slot using the same single-writer handoff.
Preview :: struct {
	assets:   audio.Asset_Lease,
	arena:    virtual.Arena,
	plan:     ^audio.Plan,
	borrowed: bool,
}

Playback :: struct {
	primer:                                            ^Primer,
	click:                                             Click,
	monitor:                                           bridge.Port,
	// Device-owned pre-fader tile. During a handoff both graphs read
	// the same frames, and only one port advances the worker's ring.
	instrument:                                        [1024][2]f32,
	audition:                                          bridge.Port, // full-mix worker, never receives MIDI
	controller:                                        ^audio.Controller,
	scope:                                             ^Spectrum_Tap, // owned by editor, fixed until device_uninit
	levels:                                            audio.Levels,
	track_peaks:                                       [audio.METER_TRACKS][2]u32,
	// Single producer, single consumer. New edits can supersede pending edits.
	pending:                                           ^Snapshot,
	keys:                                              Key_Player,
	control:                                           u64,
	loop_ticks:                                        u64,
	once:                                              bool,
	frame:                                             int,
	peak:                                              [2]u32,

	// Independent audition slots and handoff. Arenas freed in release_audition.
	preview_slots:                                     [4]Preview,
	preview_cache:                                     ^audio.Asset_Cache,
	preview_pending:                                   ^Preview,
	preview_frame:                                     int,
	preview_trim:                                      u32, // atomic 1-gain. Zero permits an unconfigured unity preview.
	preview_attenuation, preview_target, preview_step: f32, // audio thread only
	preview_ramp:                                      int,

	// Only the audio thread touches these after device_start.
	active:                                            ^Snapshot,
	cursor:                                            audio.Cursor,
	window:                                            audio.Region,
	playing:                                           bool,
	single:                                            bool,
	preview_active:                                    ^Preview,
	preview_cursor:                                    audio.Cursor,
	preview_playing:                                   bool,
}

// Up to two snapshots can be borrowed in the callback during a crossfade.
// One more can be pending. The editor can also retain A and B independently
// for instant switching. The instrument supervisor may reserve a source
// and a destination while compiling or retiring an armed plan.
// Recording can retain another pair. Priming may hold one queued
// publication and another snapshot for work in flight.
vacant :: proc(
	slots: ^[$N]Snapshot,
	keep_a: ^Snapshot = nil,
	keep_b: ^Snapshot = nil,
) -> ^Snapshot {
	free_slot: ^Snapshot
	for &slot in slots {
		if &slot != keep_a && &slot != keep_b && sync.atomic_load(&slot.borrows) == 0 {
			audio.release_assets(&slot.assets)
			slot.plan = nil
			if free_slot == nil {free_slot = &slot}
		}
	}
	if free_slot == nil {unreachable()}
	if keep_a != nil {free_slot.assets.cache = keep_a.assets.cache}
	return free_slot
}

publish :: proc(rt: ^Playback, slot: ^Snapshot) {
	sync.atomic_add(&slot.borrows, 1)
	if stale := sync.atomic_exchange(&rt.pending, slot); stale != nil {
		// We won the exchange. The consumer never saw this snapshot.
		sync.atomic_sub(&stale.borrows, 1)
	}
	primer_enable(rt, slot)
}

@(private = "file")
ctrl_bump_epoch :: proc "contextless" (word: u64) -> u64 {
	epoch := ((word >> CTRL_EPOCH_SHIFT) + 1) & 0xFFFF
	return (word & ~CTRL_EPOCH_MASK) | (epoch << CTRL_EPOCH_SHIFT)
}

transport_running :: proc(rt: ^Playback) -> bool {
	return (sync.atomic_load(&rt.control) & CTRL_PLAY) != 0
}

transport_position :: proc(rt: ^Playback) -> int {
	// A submitted seek wins until the next buffer acknowledges it.
	control := sync.atomic_load(&rt.control)
	if control & CTRL_HAS_SEEK != 0 {return int(control & CTRL_FRAME_MASK)}
	return sync.atomic_load(&rt.frame)
}

transport_seek :: proc(rt: ^Playback, frame: int) {
	target := clamp(frame, 0, CTRL_MAX_FRAME)
	for {
		old := sync.atomic_load(&rt.control)
		next := ctrl_bump_epoch((old & ~CTRL_FRAME_MASK) | CTRL_HAS_SEEK | u64(target))
		if _, ok := sync.atomic_compare_exchange_strong(&rt.control, old, next); ok {
			if (next & CTRL_PLAY) == 0 {
				sync.atomic_store(&rt.frame, target)
			}
			return
		}
	}
}

transport_pause :: proc(rt: ^Playback) {
	for {
		old := sync.atomic_load(&rt.control)
		if (old & CTRL_PLAY) == 0 {return}
		next := ctrl_bump_epoch((old & ~CTRL_PLAY) | CTRL_KEEP_POS)
		if _, ok := sync.atomic_compare_exchange_strong(&rt.control, old, next); ok {return}
	}
}

transport_stop :: proc(rt: ^Playback) {
	for {
		old := sync.atomic_load(&rt.control)
		next := ctrl_bump_epoch((old & CTRL_EPOCH_MASK) | CTRL_HAS_SEEK)
		if _, ok := sync.atomic_compare_exchange_strong(&rt.control, old, next); ok {
			sync.atomic_store(&rt.frame, 0)
			return
		}
	}
}

transport_play :: proc(rt: ^Playback) {
	for {
		old := sync.atomic_load(&rt.control)
		next := ctrl_bump_epoch((old & ~CTRL_KEEP_POS) | CTRL_PLAY)
		if _, ok := sync.atomic_compare_exchange_strong(&rt.control, old, next); ok {
			primer_wake(rt)
			return
		}
	}
}

// Single-shot consumer CAS helpers (no retry loops in the audio callback).
@(private)
transport_consume :: proc "contextless" (
	rt: ^Playback,
	ctrl, clear_mask: u64,
) -> (
	expected: u64,
	ok: bool,
) {
	if clear_mask == 0 {return ctrl, true}
	next := ctrl & ~clear_mask
	_, ok = sync.atomic_compare_exchange_strong(&rt.control, ctrl, next)
	return next if ok else ctrl, ok
}

@(private)
transport_complete_once :: proc "contextless" (rt: ^Playback, expected: u64) -> bool {
	_, ok := sync.atomic_compare_exchange_strong(&rt.control, expected, expected & ~CTRL_PLAY)
	return ok
}

vacant_preview :: proc(slots: ^[4]Preview) -> ^Preview {
	free_slot: ^Preview
	for &slot in slots {
		if !sync.atomic_load(&slot.borrowed) {
			audio.release_assets(&slot.assets)
			slot.plan = nil
			if free_slot == nil {free_slot = &slot}
		}
	}
	if free_slot == nil {unreachable()}
	return free_slot
}

publish_preview :: proc(rt: ^Playback, slot: ^Preview) {
	sync.atomic_store(&slot.borrowed, true)
	if stale := sync.atomic_exchange(&rt.preview_pending, slot); stale != nil {
		sync.atomic_store(&stale.borrowed, false)
	}
}

audition_sample :: proc(rt: ^Playback, root, id: string, key: int, kind := "") -> string {
	slot := vacant_preview(&rt.preview_slots)
	virtual.arena_free_all(&slot.arena)
	slot.plan = nil
	context.allocator = virtual.arena_allocator(&slot.arena)
	slot.assets.cache = rt.preview_cache
	plan, err := audio.audition(root, id, key, RATE, &slot.assets, kind)
	if err != "" {return err}
	if plan == nil || plan.frames <= 0 {
		audio.release_assets(&slot.assets)
		return "empty audition plan"
	}
	slot.plan = plan
	publish_preview(rt, slot)
	return ""
}

// Must follow device_uninit, which joins the audio callback.
release_audition :: proc(rt: ^Playback) {
	rt.preview_pending = nil
	rt.preview_active = nil
	rt.preview_cursor = {}
	rt.preview_playing = false
	sync.atomic_store(&rt.preview_frame, 0)
	for &slot in rt.preview_slots {
		audio.release_assets(&slot.assets)
		virtual.arena_destroy(&slot.arena)
		slot.plan = nil
		sync.atomic_store(&slot.borrowed, false)
	}
}

@(private)
live_window :: proc "contextless" (
	plan: ^audio.Plan,
	region: audio.Region,
	loop: bool,
) -> audio.Region {
	if region.end == 0 && loop && plan.length > 0 {return {0, plan.length}}
	return region
}

@(private)
instrument_motion :: proc "contextless" (
	slot: ^Snapshot,
	frame: int,
	window: audio.Region,
	play: bool,
) -> bridge.Motion {
	if slot.plan == nil {return {frame = frame}}
	if play && window.end > window.start {
		return {frame = frame, start = window.start, end = window.end, playing = true, loop = true}
	}
	return {frame = frame, end = slot.plan.frames, playing = play}
}

@(private)
read_instrument :: proc "contextless" (
	rt: ^Playback,
	j: ^Capture_Job,
	tile: [][2]f32,
	window: audio.Region,
	play: bool,
) -> int {
	slot := rt.active
	motion := instrument_motion(slot, rt.cursor.frame, window, play)
	for &frame in tile {frame = {}}
	transcript := j.transcript if j != nil && !sync.atomic_load(&j.stop) else nil
	consumed: int
	bridge.mix(&slot.input, tile, audio.CONTROLLER_GAIN, &consumed, transcript, &motion)
	return consumed
}

@(private)
process_armed :: proc "contextless" (
	rt: ^Playback,
	out: [][2]f32,
	play, loop: bool,
	j: ^Capture_Job,
	first: int,
) {
	slot := rt.active
	window := live_window(slot.plan, rt.window, loop)
	// The first tile was read before rendering the outgoing graph.
	scratch := rt.instrument[:]
	peaks: [audio.METER_TRACKS][2]f32
	input_peak: f32
	consumed := first
	for at := 0; at < len(out); at += len(scratch) {
		n := min(len(out) - at, len(scratch))
		if at > 0 {consumed = read_instrument(rt, j, scratch[:n], window, play)}
		for v in scratch[:consumed] {input_peak = max(input_peak, abs(v.x), abs(v.y))}
		if j != nil {
			frame := rt.cursor.frame
			if play && window.end > window.start && (frame < window.start || frame >= window.end) {
				frame = window.start
			}
			instrument_capture_write(j, scratch[:n], consumed, frame)
		}
		audio.process_live(
			slot.plan,
			&rt.cursor,
			out[at:at + n],
			scratch[:n],
			window,
			play,
			&rt.levels,
		)
		if len(out) > len(scratch) {
			for value, i in rt.levels.peaks[:slot.plan.tracks] {
				peaks[i] = {max(peaks[i].x, value.x), max(peaks[i].y, value.y)}
			}
		}
	}
	if n := u32(input_peak * 65536); n > sync.atomic_load(&slot.tap.peak) {
		sync.atomic_store(&slot.tap.peak, n)
	}
	if len(out) > len(scratch) {rt.levels.peaks = peaks}
}

Transport_Block :: struct {
	next:       ^Snapshot,
	ctrl:       u64,
	window:     audio.Region,
	once, hold: bool,
	prime:      ^Primer,
}

@(private)
playback_window :: proc "contextless" (
	rt: ^Playback,
	slot: ^Snapshot,
	once: bool,
) -> audio.Region {
	if !once && slot != nil && slot.plan != nil {
		ticks := selection(rt)
		if ticks.last > 0 {
			window, _ := audio.region(slot.plan, ticks.first, ticks.last)
			return window
		}
	}
	return {}
}

// Preserve musical position within the current tick across plan changes.
@(private)
transfer_frame :: proc "contextless" (
	old: ^Snapshot,
	plan: ^audio.Plan,
	frame: int,
	loop: bool,
) -> int {
	limit := plan.length if loop else plan.frames
	if limit <= 0 {return 0}
	target := frame
	if old != nil {target = audio.retime_frame(old.plan, plan, frame)}
	return target % limit if loop else clamp(target, 0, limit)
}

process :: proc "contextless" (rt: ^Playback, out: [][2]f32) {
	next := sync.atomic_exchange(&rt.pending, nil)
	p := rt.primer
	if p != nil {
		if next != nil {
			if p.queued != nil {sync.atomic_sub(&p.queued.borrows, 1)}
			p.queued = next
		} else {next = p.queued}
	}
	slot := next if next != nil else rt.active
	once := sync.atomic_load(&rt.once)
	change := Transport_Block {
		next   = next,
		ctrl   = sync.atomic_load(&rt.control),
		window = playback_window(rt, slot, once),
		once   = once,
	}
	if p != nil && (p.key.slot != nil || needs_worker(slot)) {
		primed_block(rt, out, change)
	} else {
		if p != nil {p.queued = nil}
		play_block(rt, out, change)
	}
}

@(private)
play_block :: proc "contextless" (rt: ^Playback, out: [][2]f32, change: Transport_Block) {
	old := rt.active
	previous := rt.cursor
	old_window := rt.window
	old_loop := !rt.single
	once := change.once
	loop := !once
	rt.single = once
	next := change.next
	if next != nil && old != next {
		rt.active = next
		rt.cursor = next.seed
		if (rt.playing || previous.frame > 0) && next.plan != nil && change.prime == nil {
			audio.seek(next.plan, &rt.cursor, transfer_frame(old, next.plan, previous.frame, loop))
		}
	}

	active := rt.active
	has_plan := active != nil && active.plan != nil
	armed := has_plan && audio.live_track(active.plan) >= 0
	was_armed := old != nil && audio.live_track(old.plan) >= 0
	rt.window = change.window
	limit := 0
	if has_plan {
		limit = active.plan.length if loop else active.plan.frames
	}
	ctrl := change.ctrl
	want_play := (ctrl & CTRL_PLAY) != 0 && has_plan && limit > 0
	want_seek := (ctrl & CTRL_HAS_SEEK) != 0
	want_keep := (ctrl & CTRL_KEEP_POS) != 0
	clear_mask: u64 = 0
	if has_plan && want_seek {clear_mask |= CTRL_HAS_SEEK | CTRL_FRAME_MASK}
	if !want_play && want_keep {clear_mask |= CTRL_KEEP_POS}
	// Consume pending seek/pause flags with at most one CAS. If a concurrent
	// producer command supersedes ctrl, leave it intact for the next block:
	// stay silent when stopped, or continue/fade without double-seeking.
	eof_expected, consumed := ctrl & ~clear_mask, true
	if change.prime == nil {eof_expected, consumed = transport_consume(rt, ctrl, clear_mask)}

	play := want_play
	if !consumed && !rt.playing {play = false}
	if !play && rt.playing && !want_keep {
		rt.cursor = {}
		if active != nil {rt.cursor = active.seed}
	}

	did_seek := false
	if change.prime != nil {
		rt.cursor = change.prime.cursor
		did_seek = want_seek
	} else if has_plan && limit > 0 {
		if consumed && want_seek {
			audio.seek(active.plan, &rt.cursor, clamp(int(ctrl & CTRL_FRAME_MASK), 0, limit))
			did_seek = true
		} else if armed && play && !rt.playing && rt.cursor.frame >= limit {
			// The monitor retains the end position while it continues ringing.
			audio.seek(active.plan, &rt.cursor, 0)
		}
	} else if want_seek {
		rt.cursor.frame = int(ctrl & CTRL_FRAME_MASK)
		did_seek = true
	}

	// The old side of a crossfade must include the mix the user actually
	// heard. Rendering it with the old baked gain would jump on mouse-up.
	fading :=
		(rt.playing &&
			(old != active || !play || did_seek || old_window != rt.window || old_loop != loop)) ||
		(was_armed && (old != active || did_seek))
	mix_tail: [FADE][2]f32
	nfade := min(FADE, len(out))
	#assert(FADE <= len(Playback{}.instrument))
	shared := false
	job: ^Capture_Job
	first: int
	if armed {
		if fading && was_armed {
			page := sync.atomic_load(&active.input.current)
			shared = page != nil && page == sync.atomic_load(&old.input.current)
			if shared && old != active {
				active.input.warm, active.input.last = old.input.warm, old.input.last
			}
		}
		job = instrument_tap_acquire(&active.tap)
		if job != nil && !instrument_count_ready(job) {
			sync.atomic_store(&active.tap.writing, false)
			job = nil
		}
		first = read_instrument(
			rt,
			job,
			rt.instrument[:min(len(out), len(rt.instrument))],
			live_window(active.plan, rt.window, loop),
			play,
		)
	}
	if fading {
		saved := rt.levels.mix
		if was_armed {
			// Only the incoming side can consume new input. The retiring side
			// still renders its graph tail, even while the song is paused.
			tail_input: [FADE][2]f32
			if shared {
				copy(tail_input[:nfade], rt.instrument[:nfade])
			} else if old != active {
				bridge.fade(&old.input, tail_input[:nfade])
			}
			audio.process_live(
				old.plan,
				&previous,
				mix_tail[:nfade],
				tail_input[:nfade],
				live_window(old.plan, old_window, old_loop),
				rt.playing,
				&rt.levels,
			)
		} else if old_window.end > 0 {
			audio.process_region(old.plan, &previous, mix_tail[:nfade], old_window, &rt.levels)
		} else {
			audio.process_metered(old.plan, &previous, mix_tail[:nfade], old_loop, &rt.levels)
		}
		rt.levels.mix = saved
		// A copied cursor shares the effects state. After fading the previous
		// position on the same plan, prime the new position on next use.
		if old == active && change.prime == nil {audio.mark_reset(&rt.cursor)}
	}
	if old != active {audio.reset_mix(&rt.levels)}
	if change.prime != nil {rt.levels.mix = change.prime.levels.mix}
	entry_frame := rt.cursor.frame
	if play || armed {
		track := int(sync.atomic_load(&active.mix_row)) - 1
		target: u64
		if track >= 0 && track < active.plan.tracks {
			target = sync.atomic_load(&active.mix_balance[track])
		}
		audio.preview_target(&rt.levels, active.plan, track, target)
		if armed {
			process_armed(rt, out, play, loop, job, first)
			if job != nil {sync.atomic_store(&active.tap.writing, false)}
		} else if rt.window.end > 0 {
			audio.process_region(active.plan, &rt.cursor, out, rt.window, &rt.levels)
		} else {
			audio.process_metered(active.plan, &rt.cursor, out, loop, &rt.levels)
		}
		for peak, j in rt.levels.peaks[:active.plan.tracks] {
			for v, i in peak {
				n := u32(min(v, 2) * 65536)
				if n >
				   sync.atomic_load(
					   &rt.track_peaks[j][i],
				   ) {sync.atomic_store(&rt.track_peaks[j][i], n)}
			}
		}
	} else {
		for &dst in out {dst = {}}
	}

	if fading {
		for &dst, i in out[:nfade] {
			dst = mix_tail[i] + (dst - mix_tail[i]) * (f32(i + 1) / f32(nfade))
		}
	}
	if old != nil && next != nil {sync.atomic_sub(&old.borrows, 1)}

	rendered := play
	had_main := play || rt.playing
	if once && play && rt.cursor.frame >= active.plan.frames {
		if !armed {rt.cursor = active.seed}
		play = false
		if !change.hold {transport_complete_once(rt, eof_expected)}
	}
	rt.playing = play
	if rendered ||
	   (consumed && (had_main || did_seek || old != active || (!has_plan && want_seek))) {
		sync.atomic_store(&rt.frame, rt.cursor.frame)
	}

	// Independent one-shot audition mixing in bounded stack chunks.
	old_preview := rt.preview_active
	prev_cursor := rt.preview_cursor
	was_preview := rt.preview_playing
	if next := sync.atomic_exchange(&rt.preview_pending, nil); next != nil {
		rt.preview_active = next
		rt.preview_cursor = {}
	}
	active_preview := rt.preview_active
	preview_on :=
		active_preview != nil &&
		active_preview.plan != nil &&
		active_preview.plan.frames > 0 &&
		rt.preview_cursor.frame < active_preview.plan.frames
	crossfade_preview := was_preview && (old_preview != active_preview || !preview_on)
	if preview_on || crossfade_preview {
		target := transmute(f32)sync.atomic_load(&rt.preview_trim)
		if !was_preview {
			rt.preview_attenuation, rt.preview_target, rt.preview_ramp = target, target, 0
		} else if target != rt.preview_target {
			rt.preview_target = target
			rt.preview_ramp = FADE
			rt.preview_step = (target - rt.preview_attenuation) / f32(FADE)
		}
		scratch: [FADE][2]f32
		for at := 0; at < len(out); {
			n := min(FADE, len(out) - at)
			if preview_on {
				audio.process(active_preview.plan, &rt.preview_cursor, scratch[:n], false)
			} else {
				for &dst in scratch[:n] {dst = {}}
			}
			if at == 0 && crossfade_preview {
				tail: [FADE][2]f32
				audio.process(old_preview.plan, &prev_cursor, tail[:n], false)
				for &dst, i in scratch[:n] {
					dst = tail[i] + (dst - tail[i]) * (f32(i + 1) / f32(n))
				}
			}
			for sample, i in scratch[:n] {
				if rt.preview_ramp > 0 {
					rt.preview_attenuation += rt.preview_step
					rt.preview_ramp -= 1
					if rt.preview_ramp == 0 {rt.preview_attenuation = rt.preview_target}
				}
				out[at + i] += sample * (1 - rt.preview_attenuation)
			}
			at += n
			if !preview_on || rt.preview_cursor.frame >= active_preview.plan.frames {break}
		}
	}
	if old_preview != nil && old_preview != active_preview {
		sync.atomic_store(&old_preview.borrowed, false)
	}
	had_preview := preview_on || was_preview
	if active_preview != nil &&
	   (!preview_on || rt.preview_cursor.frame >= active_preview.plan.frames) {
		rt.preview_active = nil
		rt.preview_cursor = {}
		preview_on = false
		sync.atomic_store(&active_preview.borrowed, false)
	}
	rt.preview_playing = preview_on
	sync.atomic_store(&rt.preview_frame, rt.preview_cursor.frame if preview_on else 0)

	// The audition contains the processed stereo master. Keep it clear
	// of the song and any retiring WAV preview. A fresh transport request
	// takes precedence even if it races the UI detaching the page.
	aud_page := sync.atomic_load(&rt.audition.current)
	editor_live := aud_page != nil && aud_page.window != .None
	if (!had_main || editor_live) && !armed && !was_armed && !had_preview {
		if aud_page != nil || rt.audition.warm > 0 {
			gain := 1 - transmute(f32)sync.atomic_load(&rt.preview_trim)
			had_preview = bridge.mix(&rt.audition, out, gain)
		}
	} else if rt.audition.warm > 0 {
		bridge.fade(&rt.audition, out)
	}

	click_plan: ^audio.Plan
	click_window: audio.Region
	if rendered {
		click_plan = active.plan
		click_window = live_window(active.plan, rt.window, loop)
	}
	click_audio := mix_click(&rt.click, out, click_plan, entry_frame, click_window)
	key_audio := mix_keys(&rt.keys, out)
	midi_audio := audio.controller_mix(
		rt.controller,
		out,
		entry_frame,
		rendered,
		active.plan.tempo_milli if has_plan else 0,
		click_window,
		limit,
		active.plan if has_plan else nil,
	)
	monitor_audio := armed || was_armed
	peak: [2]f32
	if click_audio || key_audio || had_main || had_preview || midi_audio || monitor_audio {
		for sample in out {for v, i in sample {peak[i] = max(peak[i], abs(v))}}
		for v, i in peak {
			// Coalesce block peaks into the next UI refresh.
			n := u32(min(v, 2) * 65536)
			if n > sync.atomic_load(&rt.peak[i]) {sync.atomic_store(&rt.peak[i], n)}
		}
	}
	spectrum_capture(rt.scope, out, peak.x > 0 || peak.y > 0)
}

on_audio :: proc "c" (device: ^ma.device, output, input: rawptr, frames: u32) {
	device_output((^Playback)(device.pUserData), ([^][2]f32)(output)[:frames])
}

@(private)
output_config :: proc(frames: int) -> ma.device_config {
	cfg := ma.device_config_init(.playback)
	cfg.playback.format = .f32
	cfg.playback.channels = 2
	cfg.sampleRate = RATE
	// Fixed blocks belong to miniaudio's application-side adapter. The
	// backend's period at its own sample rate can differ from this value.
	cfg.periodSizeInFrames = u32(frames)
	cfg.noFixedSizedCallback = false
	cfg.coreaudio.allowNominalSampleRateChange = false
	return cfg
}

start_device :: proc(device: ^ma.device, rt: ^Playback, silent_test := false) -> ma.result {
	cfg := output_config(256)
	cfg.dataCallback = on_audio
	cfg.pUserData = rt
	result: ma.result
	if silent_test {
		backend := ma.backend.null
		result = ma.device_init_ex(&backend, 1, nil, &cfg, device)
	} else {
		result = ma.device_init(nil, &cfg, device)
		if result == .SUCCESS &&
		   device.pContext.backend == .null {ma.device_uninit(device); return .NO_DEVICE}
	}
	if result == .SUCCESS {
		result = ma.device_start(device)
		if result != .SUCCESS {ma.device_uninit(device)}
	}
	return result
}
