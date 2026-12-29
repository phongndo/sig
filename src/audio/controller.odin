package audio

import "../model"
import vm "core:mem/virtual"
import "core:strings"
import "core:sync"

CONTROLLER_VOICES :: 32
CONTROLLER_BANKS :: 8
CONTROLLER_EVENT_CAP :: 256
CONTROLLER_CAPTURE_CAP :: 512
CONTROLLER_BANK_BUSY :: "all controller sample banks are still sounding"
CONTROLLER_GAIN :: f32(0.3162)

// Audio-to-UI capture record for sounded live MIDI controller events.
// Wheel records have moved set. Keys attacks include their initial
// wheel offset (-8192..8191). Otherwise velocity 0 releases a key and
// key -1 indicates global panic.
Performance :: struct {
	source:                                     model.Sound_Class,
	wheel:                                      i16,
	moved:                                      bool,
	sample:                                     [64]byte,
	size, key, channel, velocity, frame, clock: int,
	playing, dropped, mapped:                   bool,
	tempo_milli:                                int,
	// Capture the tick in the sounding clock. The document may change
	// before the UI drains this queue. No snapshot is retained.
	tick:                                       int,
	tempo_id:                                   u64,
}

@(private = "file")
Controller_Bank :: struct {
	arena:                vm.Arena,
	keys:                 ^Keyboard,
	root, id:             string,
	source:               model.Sound_Class,
	rate:                 int,
	loop_start, loop_end: int,
	sample:               [64]byte,
	sample_len:           int,
	borrows:              i32,
}

@(private = "file")
Controller_Voice :: struct {
	active:           bool,
	held:             bool,
	sustained:        bool,
	capture_released: bool,
	channel:          int,
	key:              int,
	wheel:            i16,
	phase:            u64,
	order:            u64,
	bank:             ^Controller_Bank,
	voice:            Live_Voice,
}

// Read-only sentinel published to clear the active controller sample binding.
@(private = "file")
empty_controller_bank: Controller_Bank

// Zero-value real-time MIDI controller player.
// Thread ownership:
//   - MIDI hardware thread (single writer): controller_route, controller_push_at or controller_push
//   - Control/UI thread: bind_controller, controller_handoff, controller_panic, next_performance, destroy_controller
//   - Audio thread (single consumer/mixer): controller_mix
Controller :: struct {
	// Control-thread-owned sample banks (reused only when borrows == 0).
	banks:          [CONTROLLER_BANKS]Controller_Bank,
	bound_bank:     ^Controller_Bank,
	wheel_arena:    vm.Arena,
	speeds:         ^[16384]u64,

	// Control -> Audio atomic handoff.
	pending:        ^Controller_Bank,
	panic_flag:     bool,
	route_epoch:    u32,
	accept_wheel:   bool,

	// MIDI hardware thread -> Audio SPSC event ring (power-of-two capacity).
	events:         [CONTROLLER_EVENT_CAP]struct {
		msg, epoch, stamp_ms: u32,
	},
	event_write:    u32,
	event_read:     u32,
	overflow:       u64, // epoch + 1, zero when clear
	wheel_overflow: u64,

	// Audio -> UI SPSC capture ring (power-of-two capacity).
	perf:           [CONTROLLER_CAPTURE_CAP]Performance,
	perf_write:     u32,
	perf_read:      u32,

	// Audio-thread-only playback state.
	active:         ^Controller_Bank,
	active_epoch:   u32,
	burst:          Controller_Burst,
	voices:         [CONTROLLER_VOICES]Controller_Voice,
	active_voices:  int,
	sustain:        [16]bool,
	wheel:          [16]i16,
	skip_wheels:    u32,
	capture_gap:    bool,
	next_order:     u64,
	tempo_milli:    int,
	timeline:       ^Plan, // borrowed only during controller_mix
	clock:          int, // audio frame counter, published to UI at each block end
}

// Load and publish a prepared Keyboard on the control thread, or clear the
// binding when id and kind are both empty. A temporary Keys bank has no
// project ID and publishes zero-length IDs for retrospective capture.
bind_controller :: proc(
	p: ^Controller,
	root, id: string,
	rate, loop_start, loop_end: int,
	kind := "",
) -> string {
	if p == nil {return "missing controller"}
	if id == "" && kind == "" {
		if p.bound_bank == nil {return ""}
		publish_controller_bank(p, &empty_controller_bank)
		p.bound_bank = nil
		return ""
	}
	source := model.sound_class(kind)
	if b := p.bound_bank;
	   b != nil &&
	   b.id == id &&
	   b.root == root &&
	   b.source == source &&
	   b.rate == rate &&
	   b.loop_start == loop_start &&
	   b.loop_end == loop_end {
		return ""
	}

	slot: ^Controller_Bank
	for &b in p.banks {
		if sync.atomic_load(&b.borrows) == 0 {
			slot = &b
			break
		}
	}
	if slot == nil {
		return CONTROLLER_BANK_BUSY
	}

	vm.arena_free_all(&slot.arena)
	slot.keys = nil
	slot.root = ""
	slot.id = ""
	slot.source = .Wave
	slot.rate = 0
	slot.loop_start = 0
	slot.loop_end = 0
	slot.sample = {}
	slot.sample_len = 0

	alloc := vm.arena_allocator(&slot.arena)
	keys: ^Keyboard
	err: string
	{
		context.allocator = alloc
		keys, err = prepare_keyboard(root, id, rate, loop_start, loop_end, kind)
	}
	if err != "" {
		vm.arena_free_all(&slot.arena)
		return err
	}
	slot.keys = keys
	slot.root = strings.clone(root, alloc)
	slot.id = strings.clone(id, alloc)
	slot.source = source
	slot.rate = rate
	slot.loop_start = loop_start
	slot.loop_end = loop_end
	slot.sample_len = copy(slot.sample[:], id)
	// Initialize once on the control thread. The first Keys bank's
	// publication makes the table visible to the audio consumer.
	if source == .Keys && p.speeds == nil {
		p.speeds = new([16384]u64, vm.arena_allocator(&p.wheel_arena))
		for &speed, value in p.speeds {speed = bend_speed(value)}
	}

	publish_controller_bank(p, slot)
	p.bound_bank = slot
	return ""
}

@(private = "file")
publish_controller_bank :: proc(p: ^Controller, bank: ^Controller_Bank) {
	if bank != nil && bank != &empty_controller_bank {
		sync.atomic_add(&bank.borrows, 1)
	}
	if stale := sync.atomic_exchange(&p.pending, bank);
	   stale != nil && stale != &empty_controller_bank {
		sync.atomic_sub(&stale.borrows, 1)
	}
	sync.atomic_store(&p.accept_wheel, bank != nil && bank.source == .Keys)
}

// Single-writer MIDI hardware thread entry point. PortMidi short message layout:
// status in low byte, data1 << 8, data2/velocity << 16; msg == 0 triggers global panic.
controller_push :: proc "contextless" (p: ^Controller, msg: u32) {
	controller_push_at(p, msg, controller_route(p))
}

// The producer may be interrupted after choosing the sampler but before
// publishing a note. Its release could then go to another instrument.
controller_route :: proc "contextless" (p: ^Controller) -> u32 {
	if p == nil {return 0}
	return sync.atomic_load(&p.route_epoch)
}

// UI thread, once the other instrument owns MIDI. Release sampler voices
// at the next block without flushing notes played after routing back.
controller_handoff :: proc(p: ^Controller) {
	if p != nil {sync.atomic_add(&p.route_epoch, 1)}
}

controller_push_at :: proc "contextless" (p: ^Controller, msg, epoch: u32, stamp_ms := u32(0)) {
	if p == nil {return}
	w := sync.atomic_load(&p.event_write)
	r := sync.atomic_load(&p.event_read)
	if msg & 0xf0 == 0xe0 {
		if !sync.atomic_load(&p.accept_wheel) || msg & 0x808000 != 0 {return}
		// Keep room for a full release and attack set plus pedal messages.
		if w - r >= CONTROLLER_EVENT_CAP - 2 * CONTROLLER_VOICES - 2 {
			sync.atomic_store(&p.wheel_overflow, u64(epoch) + 1)
			return
		}
	}
	if w - r >= CONTROLLER_EVENT_CAP {
		sync.atomic_store(&p.overflow, u64(epoch) + 1)
		return
	}
	p.events[w & (CONTROLLER_EVENT_CAP - 1)] = {msg, epoch, stamp_ms}
	sync.atomic_store(&p.event_write, w + 1)
}

// Control-thread atomic panic request (processed at the next audio block boundary).
controller_panic :: proc "contextless" (p: ^Controller) {
	if p == nil {return}
	sync.atomic_store(&p.panic_flag, true)
}

// Release all bank arenas after the audio callback and MIDI input have stopped.
destroy_controller :: proc(p: ^Controller) {
	if p == nil {return}
	for &b in p.banks {
		vm.arena_destroy(&b.arena)
	}
	vm.arena_destroy(&p.wheel_arena)
	p^ = {}
}

// UI-thread consumer for bounded audio-to-UI sounded performance capture.
next_performance :: proc "contextless" (p: ^Controller) -> (Performance, bool) {
	if p == nil {return {}, false}
	r := sync.atomic_load(&p.perf_read)
	w := sync.atomic_load(&p.perf_write)
	if r == w {return {}, false}
	ev := p.perf[r & (CONTROLLER_CAPTURE_CAP - 1)]
	sync.atomic_store(&p.perf_read, r + 1)
	return ev, true
}

@(private = "file")
Controller_Burst :: struct {
	active:        bool,
	end, stamp_ms: u32,
	clock:         int,
}

@(private = "file")
Controller_Position :: struct {
	frame, limit: int,
	playing:      bool,
	window:       Region,
}

// The first message in each fresh burst is immediate. Preserve only
// short relative intervals. Never synchronize the callback to a device clock.
// Returns true when at least one voice mixed into out.
controller_mix :: proc "contextless" (
	p: ^Controller,
	out: [][2]f32,
	frame: int,
	playing: bool,
	tempo_milli := 0,
	window := Region{},
	limit := 0,
	plan: ^Plan = nil,
) -> bool {
	if p == nil {return false}
	clock := sync.atomic_load(&p.clock)
	p.tempo_milli = tempo_milli
	p.timeline = plan
	defer p.timeline = nil
	pos := Controller_Position{frame, limit, playing, window}
	start, running := controller_position(pos, 0)
	at := 0
	heard := false

	// 1. Apply pending sample binding (release prior sample's voices smoothly).
	if sync.atomic_load(&p.pending) != nil {
		if next := sync.atomic_exchange(&p.pending, nil); next != nil {
			// A deferred note belongs to the old sample. Discard only its
			// frozen suffix. Leave subsequent arrivals for the new binding.
			if p.burst.active {
				sync.atomic_store(&p.event_read, p.burst.end)
				p.burst = {}
				p.sustain = {}
				p.wheel = {}
				p.skip_wheels = 0
			}
			controller_release_all_voices(p, start, clock, running, true)
			if p.active != nil {
				sync.atomic_sub(&p.active.borrows, 1)
				p.active = nil
			}
			if next != &empty_controller_bank {
				p.active = next
			}
			if p.active == nil || p.active.source != .Keys {p.wheel = {}}
		}
	}

	// 2. Check overflow or control-thread panic before draining stale bursts.
	wheel_gap := sync.atomic_load(&p.wheel_overflow)
	if wheel_gap != 0 {wheel_gap = sync.atomic_exchange(&p.wheel_overflow, 0)}
	overflow := sync.atomic_load(&p.overflow)
	if overflow != 0 {overflow = sync.atomic_exchange(&p.overflow, 0)}
	panicked := sync.atomic_load(&p.panic_flag) && sync.atomic_exchange(&p.panic_flag, false)
	// Read head first. A newer route's events must never be drained against
	// an older epoch. Only the single producer writes the stamped messages.
	w := sync.atomic_load(&p.event_write)
	epoch := sync.atomic_load(&p.route_epoch)
	changed := epoch != p.active_epoch
	p.active_epoch = epoch
	overflowed := overflow == u64(epoch) + 1
	if overflowed || panicked {
		sync.atomic_store(&p.event_read, w)
		controller_panic_all(p, start, clock, running, overflowed)
	} else {
		if changed {controller_panic_all(p, start, clock, running, overflow != 0)}
		// Bounded drain of at most CONTROLLER_EVENT_CAP messages.
		r := sync.atomic_load(&p.event_read)
		avail := w - r
		if avail > CONTROLLER_EVENT_CAP {
			sync.atomic_store(&p.event_read, w)
			controller_panic_all(p, start, clock, running, true)
		} else {
			// Like the monitor, discard the overloaded wheel batch and
			// center pitch. Keep notes and pedals in their original order.
			if wheel_gap == u64(epoch) + 1 {
				p.skip_wheels = avail
				p.wheel = {}
			}
			if avail > 0 {at, heard = controller_events(p, out, pos, clock, r, w, epoch)}
		}
	}

	if controller_span(p, out[at:], pos, clock, at) {heard = true}
	sync.atomic_store(&p.clock, clock + len(out))
	return heard
}

// Keep the original anchor until the deferred suffix is consumed.
// Later arrivals cannot jump the queue or start a second delay behind it.
@(private = "file")
controller_events :: proc "contextless" (
	p: ^Controller,
	out: [][2]f32,
	pos: Controller_Position,
	clock: int,
	read, write, epoch: u32,
) -> (
	at: int,
	heard: bool,
) {
	r := read
	// A disconnect cannot wait behind a deferred note. Only a panic
	// for this route supersedes older messages in the snapshot.
	for j := write; j != read; {
		j -= 1
		ev := p.events[j & (CONTROLLER_EVENT_CAP - 1)]
		if ev.msg == 0 && ev.epoch == epoch {
			p.burst = {}
			r = j
			break
		}
	}
	for r != write {
		ev := p.events[r & (CONTROLLER_EVENT_CAP - 1)]
		if ev.epoch == epoch && !(p.skip_wheels > 0 && ev.msg & 0xf0 == 0xe0) {
			if !p.burst.active {p.burst = {true, write, ev.stamp_ms, clock}}
			// Unsigned subtraction preserves normal timestamp wrap.
			// Backwards or implausible stamps run at the last offset.
			delta := ev.stamp_ms - p.burst.stamp_ms
			if delta > 0 && delta <= 10 && p.active != nil {
				due := p.burst.clock + (int(delta) * p.active.rate + 500) / 1000 - clock
				if due > 0 && due >= len(out) {
					p.burst.end = write
					break
				}
				if due > at {
					if controller_span(p, out[at:due], pos, clock, at) {heard = true}
					at = due
				}
			}
			frame, playing := controller_position(pos, at)
			controller_handle_msg(p, ev.msg, frame, clock + at, playing)
		}
		if p.skip_wheels > 0 {p.skip_wheels -= 1}
		r += 1
	}
	if r == write {p.burst = {}}
	sync.atomic_store(&p.event_read, r)
	return
}

// Match the audible frame, including a loop wrap or a one-shot ending
// between two messages. The elapsed capture clock always advances.
@(private = "file")
controller_position :: proc "contextless" (pos: Controller_Position, at: int) -> (int, bool) {
	if !pos.playing {return pos.frame, false}
	f := pos.frame
	w := pos.window
	if w.end > w.start {
		if f < w.start || f >= w.end {f = w.start}
		f += at
		if f >= w.end {f = w.start + (f - w.start) % (w.end - w.start)}
		return f, true
	}
	f += at
	if pos.limit > 0 && f >= pos.limit {return 0, false}
	return f, true
}

@(private = "file")
controller_span :: proc "contextless" (
	p: ^Controller,
	out: [][2]f32,
	pos: Controller_Position,
	clock, at: int,
) -> bool {
	if len(out) == 0 || p.active_voices == 0 {return false}
	sent: [16]bool
	for &v in p.voices {
		if !v.active {continue}
		start := v.voice.offset
		alive: bool
		if v.voice.event.keys != nil {
			// Emit at most one sounded value per channel and sample.
			// Releasing voices finish at their last pitch.
			ch := v.channel
			if !v.capture_released && v.wheel != p.wheel[ch] {
				v.wheel = p.wheel[ch]
				if !sent[ch] {
					sent[ch] = true
					frame, playing := controller_position(pos, at)
					controller_push_perf(
						p,
						Performance {
							moved = true,
							wheel = v.wheel,
							channel = ch,
							frame = frame,
							clock = clock + at,
							playing = playing,
							source = .Keys,
						},
					)
				}
			}
			alive = play_bent_key(&v.voice, out, p.speeds[int(v.wheel) + 8192], &v.phase)
		} else {
			alive = play_voice(&v.voice, out)
		}
		if !alive {
			if !v.capture_released {
				end := at + max(0, v.voice.offset - start)
				frame, playing := controller_position(pos, end)
				controller_emit_release(p, &v, frame, clock + end, playing)
			}
			controller_retire_voice(p, &v)
		}
	}
	return true
}

@(private = "file")
controller_push_perf :: proc "contextless" (p: ^Controller, ev: Performance) {
	w := sync.atomic_load(&p.perf_write)
	r := sync.atomic_load(&p.perf_read)
	if w - r >= CONTROLLER_CAPTURE_CAP {return}
	gap := ev.moved && w - r >= CONTROLLER_CAPTURE_CAP - 3 * CONTROLLER_VOICES - 2
	if gap {
		if p.capture_gap {return}
		p.capture_gap = true
	} else if ev.moved || ev.velocity > 0 {
		p.capture_gap = false
	}
	// Reserve the last slot for a capture reset. If the UI stalls, no
	// unpaired note-on can survive a dropped release. Audio keeps playing.
	slot := &p.perf[w & (CONTROLLER_CAPTURE_CAP - 1)]
	slot^ = ev
	if gap {slot.dropped = true}
	slot.tempo_milli = p.tempo_milli
	if plan := p.timeline; plan != nil && len(plan.tempo_points) > 0 {
		slot.mapped, slot.tempo_id = true, plan.tempo_id
		slot.tick = model.tick_at_frame(ev.frame, clock(plan), plan.rate)
	}
	if w - r == CONTROLLER_CAPTURE_CAP - 1 {
		slot.key, slot.channel, slot.velocity, slot.dropped, slot.moved = -1, -1, 0, true, false
	}
	sync.atomic_store(&p.perf_write, w + 1)
}

@(private = "file")
controller_emit_release :: proc "contextless" (
	p: ^Controller,
	v: ^Controller_Voice,
	frame, clock: int,
	playing: bool,
) {
	v.capture_released = true
	ev := Performance {
		key      = v.key,
		channel  = v.channel,
		velocity = 0,
		frame    = frame,
		clock    = clock,
		playing  = playing,
	}
	if v.bank != nil {
		ev.sample = v.bank.sample
		ev.size = v.bank.sample_len
	}
	controller_push_perf(p, ev)
}

@(private = "file")
controller_retire_voice :: proc "contextless" (p: ^Controller, v: ^Controller_Voice) {
	if !v.active {return}
	if v.bank != nil {
		sync.atomic_sub(&v.bank.borrows, 1)
	}
	v^ = {}
	p.active_voices -= 1
}

@(private = "file")
controller_release_all_voices :: proc "contextless" (
	p: ^Controller,
	frame, clock: int,
	playing: bool,
	emit_releases: bool,
) {
	if p.active_voices == 0 {return}
	for &v in p.voices {
		if !v.active {continue}
		v.held = false
		v.sustained = false
		release_voice(&v.voice)
		if !v.capture_released {
			if emit_releases {
				controller_emit_release(p, &v, frame, clock, playing)
			} else {
				v.capture_released = true
			}
		}
	}
}

@(private = "file")
controller_panic_all :: proc "contextless" (
	p: ^Controller,
	frame, clock: int,
	playing: bool,
	dropped := false,
) {
	p.sustain = {}
	p.wheel = {}
	p.skip_wheels = 0
	p.burst = {}
	controller_release_all_voices(p, frame, clock, playing, false)
	ev := Performance {
		key      = -1,
		dropped  = dropped,
		channel  = -1,
		velocity = 0,
		frame    = frame,
		clock    = clock,
		playing  = playing,
	}
	if p.active != nil {
		ev.sample = p.active.sample
		ev.size = p.active.sample_len
	}
	controller_push_perf(p, ev)
}

@(private = "file")
controller_handle_msg :: proc "contextless" (
	p: ^Controller,
	msg: u32,
	frame, clock: int,
	playing: bool,
) {
	if msg == 0 {
		controller_panic_all(p, frame, clock, playing)
		return
	}
	status := u8(msg & 0xFF)
	kind := status & 0xF0
	ch := int(status & 0x0F)
	data1 := int((msg >> 8) & 0xFF)
	data2 := int((msg >> 16) & 0xFF)

	switch kind {
	case 0x90:
		if data1 > 127 || data2 > 127 {return}
		if data2 == 0 {
			controller_note_off(p, ch, data1, frame, clock, playing)
		} else {
			controller_note_on(p, ch, data1, data2, frame, clock, playing)
		}
	case 0x80:
		if data1 > 127 {return}
		controller_note_off(p, ch, data1, frame, clock, playing)
	case 0xE0:
		if data1 <= 127 && data2 <= 127 && p.active != nil && p.active.source == .Keys {
			p.wheel[ch] = i16((data1 | data2 << 7) - 8192)
		}
	case 0xB0:
		if data1 > 127 || data2 > 127 {return}
		switch data1 {
		case 64:
			if data2 >= 64 {
				p.sustain[ch] = true
			} else {
				p.sustain[ch] = false
				controller_release_sustained(p, ch, frame, clock, playing)
			}
		case 120, 123:
			p.sustain[ch] = false
			controller_release_channel(p, ch, frame, clock, playing)
		case 121:
			p.wheel[ch] = 0
			p.sustain[ch] = false
			controller_release_sustained(p, ch, frame, clock, playing)
		}
	}
}

@(private = "file")
controller_note_on :: proc "contextless" (
	p: ^Controller,
	ch, key, vel, frame, clock: int,
	playing: bool,
) {
	bank := p.active
	if bank == nil || bank.keys == nil {return}

	// Re-triggering the same (channel, key) smoothly releases any prior held or
	// sustained voice on that channel/key so capture pairs stay well-nested and
	// repeated keys cannot hang or exhaust polyphony.
	if p.active_voices > 0 {
		for &v in p.voices {
			if v.active && v.channel == ch && v.key == key && (v.held || v.sustained) {
				v.held = false
				v.sustained = false
				release_voice(&v.voice)
				if !v.capture_released {
					controller_emit_release(p, &v, frame, clock, playing)
				}
			}
		}
	}

	slot := controller_alloc_voice(p, frame, clock, playing)
	sync.atomic_add(&bank.borrows, 1)
	p.next_order += 1
	strength := f32(vel) / 127
	gain := strength
	if bank.source == .Wave {gain = CONTROLLER_GAIN * f32(vel) / 127.0}
	slot^ = Controller_Voice {
		active  = true,
		held    = true,
		channel = ch,
		key     = key,
		order   = p.next_order,
		bank    = bank,
		voice   = trigger(bank.keys, key, gain, true, strength),
		wheel   = p.wheel[ch],
	}
	p.active_voices += 1

	controller_push_perf(
		p,
		Performance {
			sample = bank.sample,
			source = bank.source,
			wheel = slot.wheel,
			size = bank.sample_len,
			key = key,
			channel = ch,
			velocity = vel,
			frame = frame,
			clock = clock,
			playing = playing,
		},
	)
}

@(private = "file")
controller_alloc_voice :: proc "contextless" (
	p: ^Controller,
	frame, clock: int,
	playing: bool,
) -> ^Controller_Voice {
	for &v in p.voices {
		if !v.active {return &v}
	}
	// Steal priority: oldest releasing > oldest sustained > oldest held.
	victim: ^Controller_Voice
	victim_rank := 3
	for &v in p.voices {
		rank := 2 if v.held else (1 if v.sustained else 0)
		if victim == nil || rank < victim_rank || (rank == victim_rank && v.order < victim.order) {
			victim = &v
			victim_rank = rank
		}
	}
	if !victim.capture_released {
		controller_emit_release(p, victim, frame, clock, playing)
	}
	controller_retire_voice(p, victim)
	return victim
}

@(private = "file")
controller_note_off :: proc "contextless" (
	p: ^Controller,
	ch, key, frame, clock: int,
	playing: bool,
) {
	if p.active_voices == 0 {return}
	for &v in p.voices {
		if !v.active || v.channel != ch || v.key != key || !v.held {continue}
		v.held = false
		if p.sustain[ch] {
			v.sustained = true
		} else {
			release_voice(&v.voice)
			if !v.capture_released {
				controller_emit_release(p, &v, frame, clock, playing)
			}
		}
	}
}

@(private = "file")
controller_release_sustained :: proc "contextless" (
	p: ^Controller,
	ch, frame, clock: int,
	playing: bool,
) {
	if p.active_voices == 0 {return}
	for &v in p.voices {
		if !v.active || v.channel != ch || v.held || !v.sustained {continue}
		v.sustained = false
		release_voice(&v.voice)
		if !v.capture_released {
			controller_emit_release(p, &v, frame, clock, playing)
		}
	}
}

@(private = "file")
controller_release_channel :: proc "contextless" (
	p: ^Controller,
	ch, frame, clock: int,
	playing: bool,
) {
	if p.active_voices == 0 {return}
	for &v in p.voices {
		if !v.active || v.channel != ch {continue}
		v.held = false
		v.sustained = false
		release_voice(&v.voice)
		if !v.capture_released {
			controller_emit_release(p, &v, frame, clock, playing)
		}
	}
}
