// Two cursor arenas, one worker, one request at a time. The audio thread
// alone selects the destination arena and retains the underlying snapshot.
// Busy publishes a cancellable job. Once Claimed, only the worker can
// retire it. Ready hands the result back, including on failure.
package main

import "../../src/audio"
import vm "core:mem/virtual"
import "core:sync"
import "core:thread"
import "core:time"

Prime_Status :: enum u32 {
	Idle,
	Busy,
	Claimed,
	Ready,
}

Prime_Key :: struct {
	slot:          ^Snapshot,
	ctrl:          u64,
	window:        audio.Region,
	once, rolling: bool,
	track:         int,
	balance:       u64,
}

Primer :: struct {
	thread:                        ^thread.Thread,
	transport:                     ^Playback, // worker reads only control and count atomics
	wake:                          sync.Sema,
	enabled, stop, failed, posted: bool,
	status:                        Prime_Status,
	key:                           Prime_Key,
	frame, destination:            int,
	arena:                         [2]vm.Arena,
	levels:                        audio.Levels,
	cursor:                        audio.Cursor,
	ok:                            bool,

	// Audio thread only. The queued publication can change while the worker
	// has a distinct borrow on an obsolete plan.
	queued:                        ^Snapshot,
	obsolete, counting:            bool,
	generation:                    u64,
	remaining, lead:               int,
}

// Leave single-stage lookahead on the direct path. Multiple serial
// limiters can exceed even a full device period on a cold seek.
needs_worker :: proc "contextless" (slot: ^Snapshot) -> bool {
	max_single :: RATE * 5 / 1000 + 24
	return slot != nil && slot.plan != nil && slot.plan.latency > max_single
}

// Producer only. Publish the reason to wake before posting, so a play or
// count-in racing the worker's decision to park cannot be lost. Coalesce
// surplus signals from fast stop/play and A/B comparisons.
primer_wake :: proc(rt: ^Playback) {
	p := rt.primer
	if p != nil && sync.atomic_load(&p.enabled) && !sync.atomic_exchange(&p.posted, true) {
		sync.sema_post(&p.wake)
	}
}

primer_enable :: proc(rt: ^Playback, slot: ^Snapshot) {
	p := rt.primer
	if p == nil {return}
	enable := needs_worker(slot)
	if !sync.atomic_exchange(&p.enabled, enable) && enable {
		primer_wake(rt)
	}
}

start_primer :: proc(rt: ^Playback) -> bool {
	p := new(Primer)
	if p == nil {return false}
	slot := rt.pending if rt.pending != nil else rt.active
	p.enabled = needs_worker(slot)
	p.transport = rt
	p.thread = thread.create_and_start_with_poly_data(p, primer_worker)
	if p.thread == nil {free(p); return false}
	rt.primer = p
	return true
}

primer_worker :: proc(p: ^Primer) {
	for !sync.atomic_load(&p.stop) {
		if _, ok := sync.atomic_compare_exchange_strong(
			&p.status,
			Prime_Status.Busy,
			Prime_Status.Claimed,
		); ok {
			prepare_request(p)
			continue
		}
		if sync.atomic_load(&p.enabled) {
			count := sync.atomic_load(&p.transport.click.count.state)
			if sync.atomic_load(&p.transport.control) & CTRL_PLAY != 0 ||
			   count.phase == .Waiting ||
			   count.phase == .Counting ||
			   count.phase == .Starting {
				time.sleep(time.Millisecond)
				continue
			}
		}
		sync.sema_wait(&p.wake)
		sync.atomic_store(&p.posted, false)
	}
}

prepare_request :: proc(p: ^Primer) {
	defer sync.atomic_store(&p.status, Prime_Status.Ready)
	arena := &p.arena[p.destination]
	p.ok = false
	// At 48 kHz the full delay history and sixteen limiters fit in
	// 5 MiB. Each of the two stereo convolution states adds <8 MiB.
	if arena.curr_block == nil {
		if vm.arena_init_static(arena, 24 << 20, 0) != nil {
			arena^ = {}
			return
		}
	} else {
		vm.arena_free_all(arena)
	}
	plan := p.key.slot.plan
	c, why := audio.prepare_cursor(plan, vm.arena_allocator(arena))
	p.ok = why == ""
	if p.ok {
		audio.seek(plan, &c, p.frame)
		audio.preview_mix(&p.levels, plan, p.key.track, transmute([2]f32)p.key.balance)
		p.ok = audio.prime_cursor(plan, &c, p.key.window, &p.levels)
		p.cursor = c
	}
}

// Called only after device_uninit has joined the callback. Keep the latest
// publication and the audible frame valid across device changes.
stop_primer :: proc(rt: ^Playback) {
	p := rt.primer
	if p == nil {return}
	sync.atomic_store(&p.stop, true)
	sync.sema_post(&p.wake)
	thread.join(p.thread)
	thread.destroy(p.thread)
	if p.key.slot != nil {sync.atomic_sub(&p.key.slot.borrows, 1)}
	if p.queued != nil {
		if rt.pending == nil {rt.pending = p.queued} else {sync.atomic_sub(&p.queued.borrows, 1)}
	}
	if rt.active != nil && rt.active.plan != nil {
		frame := rt.cursor.frame
		rt.cursor = rt.active.seed
		audio.seek(rt.active.plan, &rt.cursor, frame)
	}
	rt.playing = false
	for &arena in p.arena {vm.arena_destroy(&arena)}
	rt.primer = nil
	free(p)
}

// A rolling edit targets a precise future boundary in the old plan.
// Otherwise an explicit seek can take effect as soon as its cursor is ready.
@(private)
prime_frame :: proc "contextless" (rt: ^Playback, k: Prime_Key, lead: int) -> int {
	plan := k.slot.plan
	limit := plan.frames if k.once else plan.length
	if k.ctrl & CTRL_HAS_SEEK != 0 {return min(int(k.ctrl & CTRL_FRAME_MASK), limit)}
	frame := rt.cursor.frame
	if k.rolling {
		old := rt.active.plan
		w := live_window(old, rt.window, !rt.single)
		frame += lead
		if w.end > w.start {
			frame = w.start + (frame - w.start) % (w.end - w.start)
		} else {frame = min(frame, old.frames)}
	}
	if k.slot != rt.active {
		frame = transfer_frame(rt.active, plan, frame, !k.once)
	} else if audio.live_track(plan) >= 0 && !rt.playing && frame >= limit {
		frame = 0
	}
	return frame
}

@(private)
prime_key :: proc "contextless" (
	rt: ^Playback,
	slot: ^Snapshot,
	change: Transport_Block,
) -> Prime_Key {
	key := Prime_Key {
		slot    = slot,
		ctrl    = change.ctrl,
		once    = change.once,
		window  = live_window(slot.plan, change.window, !change.once),
		rolling = rt.playing && change.ctrl & CTRL_HAS_SEEK == 0,
		track   = int(sync.atomic_load(&slot.mix_row)) - 1,
	}
	if key.track >= 0 && key.track < slot.plan.tracks {
		key.balance = sync.atomic_load(&slot.mix_balance[key.track])
	}
	return key
}

@(private)
release_request :: proc "contextless" (p: ^Primer) {
	sync.atomic_sub(&p.key.slot.borrows, 1)
	p.key = {}
	p.obsolete = false
	p.counting = false
	sync.atomic_store(&p.status, Prime_Status.Idle)
}

@(private)
render_current :: proc "contextless" (rt: ^Playback, out: [][2]f32) {
	if len(out) == 0 {return}
	running := rt.playing
	play_block(
		rt,
		out,
		Transport_Block {
			hold = true,
			window = rt.window,
			once = rt.single,
			ctrl = CTRL_PLAY if rt.playing else 0,
		},
	)
	// A rolling edit cannot restart single-pass playback after natural EOF.
	// Explicit seeks and newer commands still win.
	key := rt.primer.key
	if running && !rt.playing && key.once && key.rolling {
		transport_complete_once(rt, key.ctrl)
	}
}

@(private)
primed_block :: proc "contextless" (rt: ^Playback, out: [][2]f32, change: Transport_Block) {
	p := rt.primer
	slot := p.queued if p.queued != nil else rt.active
	required :=
		needs_worker(slot) &&
		change.ctrl & CTRL_PLAY != 0 &&
		(slot.plan.frames if change.once else slot.plan.length) > 0 &&
		(slot != rt.active ||
				change.ctrl & CTRL_HAS_SEEK != 0 ||
				!rt.playing ||
				rt.cursor.reset ||
				rt.single != change.once ||
				rt.window != change.window)

	key: Prime_Key
	if required {key = prime_key(rt, slot, change)}
	if p.counting {
		count := sync.atomic_load(&rt.click.count.state)
		if count.phase != .Counting || count.generation != p.generation {
			p.counting = false
			p.obsolete = true
		}
	}
	// Between count-in clicks the paused transport still renders monitors.
	// Preserve a matching job, without starting or replacing that graph.
	if !required && p.counting && p.key.slot == slot && change.ctrl | CTRL_PLAY == p.key.ctrl {
		start := change
		start.ctrl |= CTRL_PLAY
		key = prime_key(rt, slot, start)
	}
	status := sync.atomic_load(&p.status)
	if status != .Idle && (p.obsolete || p.key != key) {
		p.obsolete = true
		cancelled := false
		if status == .Busy {
			_, cancelled = sync.atomic_compare_exchange_strong(
				&p.status,
				Prime_Status.Busy,
				Prime_Status.Idle,
			)
		}
		if status == .Ready || cancelled {
			release_request(p)
			status = .Idle
		}
	}
	if !required {
		p.queued = nil
		p.lead = 0
		play_block(rt, out, change)
		return
	}
	if p.obsolete {render_current(rt, out); return}
	if status == .Idle {
		p.remaining = max(512, len(out), p.lead) if key.rolling else 0
		p.key = key
		p.frame = prime_frame(rt, key, p.remaining)
		p.levels.mix = {}
		if slot == rt.active {p.levels.mix = rt.levels.mix}
		sync.atomic_add(&slot.borrows, 1)
		sync.atomic_store(&p.status, Prime_Status.Busy)
		status = .Busy
	}
	if p.remaining >= len(out) {
		p.remaining -= len(out)
		render_current(rt, out)
		return
	}
	if status != .Ready {
		// Never catch up a late worker in the callback. Keep playing the
		// previous graph and give the next rolling request a longer lead.
		if key.rolling {
			p.obsolete = true
			p.lead = min(RATE / 4, 2 * max(512, p.lead, len(out)))
		}
		render_current(rt, out)
		return
	}
	if !p.ok {
		release_request(p)
		if _, ok := sync.atomic_compare_exchange_strong(
			&rt.control,
			key.ctrl,
			key.ctrl & ~CTRL_PLAY | CTRL_KEEP_POS,
		); ok {
			sync.atomic_store(&p.failed, true)
		}
		render_current(rt, out)
		return
	}

	// Split at most once even for variable device periods. An edit or
	// control arriving during the prefix leaves the worker result stale.
	render_current(rt, out[:p.remaining])
	suffix := out[p.remaining:]
	valid :=
		sync.atomic_load(&rt.pending) == nil &&
		sync.atomic_load(&rt.once) == key.once &&
		sync.atomic_load(&rt.control) == key.ctrl &&
		key == prime_key(rt, slot, change) &&
		change.window == playback_window(rt, slot, key.once)
	if valid && key.ctrl & CTRL_HAS_SEEK != 0 {
		_, valid = transport_consume(rt, key.ctrl, CTRL_HAS_SEEK | CTRL_FRAME_MASK)
	}
	if !valid {
		release_request(p)
		render_current(rt, suffix)
		return
	}

	ready := change
	ready.prime = p
	play_block(rt, suffix, ready)
	p.destination = 1 - p.destination
	p.queued = nil
	p.lead = 0
	release_request(p)
}

// After a paused count-in prefix, submit the exact future play command.
// No device output or live input is consumed in this step.
preprime :: proc "contextless" (rt: ^Playback, next: u64) {
	p := rt.primer
	if p == nil ||
	   rt.playing ||
	   !needs_worker(rt.active) ||
	   rt.active.plan.length <= 0 ||
	   p.queued != nil ||
	   next != sync.atomic_load(&rt.control) | CTRL_PLAY ||
	   next & CTRL_HAS_SEEK != 0 {return}
	count := sync.atomic_load(&rt.click.count.state)
	if count.phase != .Counting {return}
	primed_block(rt, nil, Transport_Block{ctrl = next, window = rt.window, once = rt.single})
	p.counting = p.key.slot == rt.active && p.key.ctrl == next && !p.obsolete
	p.generation = count.generation
}

// The count-in must either land on the promised sample or decline to start.
// Commit the cursor with the transport so an edit on the next block can
// only supersede an already-playing graph.
count_start :: proc "contextless" (rt: ^Playback, word: u64) -> bool {
	if rt.playing ||
	   rt.active == nil ||
	   rt.active.plan == nil ||
	   rt.active.plan.length == 0 ||
	   word & (CTRL_PLAY | CTRL_HAS_SEEK) != 0 ||
	   sync.atomic_load(&rt.pending) != nil ||
	   sync.atomic_load(&rt.once) != rt.single ||
	   playback_window(rt, rt.active, rt.single) != rt.window {return false}
	next := word | CTRL_PLAY
	p := rt.primer
	prepared := p != nil && needs_worker(rt.active)
	if prepared {
		count := sync.atomic_load(&rt.click.count.state)
		if count.phase != .Starting || count.generation != p.generation {return false}
		start := Transport_Block {
			ctrl   = next,
			window = rt.window,
			once   = rt.single,
		}
		if !p.counting ||
		   p.obsolete ||
		   sync.atomic_load(&p.status) != .Ready ||
		   !p.ok ||
		   p.key != prime_key(rt, rt.active, start) {return false}
	}
	if _, ok := sync.atomic_compare_exchange_strong(&rt.control, word, next); !ok {return false}
	if prepared {
		rt.cursor, rt.levels.mix = p.cursor, p.levels.mix
		rt.playing = true
		p.destination = 1 - p.destination
		release_request(p)
	}
	return true
}
