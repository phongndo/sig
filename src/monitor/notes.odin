// Live MIDI input for the isolated instrument. Keep hardware
// channels distinct for key ownership and reserve channel 16 for typing.
package monitor

import "core:sync"

MAX_NOTES :: 256

// Ordered keyed events after pedal, retrigger and voice stealing. Offset
// is relative to this block. A release retains the outgoing key's channel.
Note :: struct {
	id, pitch, velocity, offset, channel: int,
}

@(private)
Gate :: struct {
	pitch, channel: int,
	sustained:      bool,
	order:          u64,
}

Keys :: struct {
	wheels: Wheels,
	voices: [MAX_VOICES]Gate,
	pedal:  [17]bool,
	serial: u64,
	epoch:  u32,
	burst:  struct {
		active:   bool,
		stamp_ms: u32,
		elapsed:  int,
	},
}

@(private)
release :: proc(keys: ^Keys, id: int, dst: []Note) -> int {
	g := &keys.voices[id]
	if g.order == 0 {return 0}
	dst[0] = {id, g.pitch, 0, 0, g.channel}
	g^ = {}
	return 1
}

@(private)
release_all :: proc(keys: ^Keys, dst: []Note) -> int {
	n := 0
	for _, i in keys.voices {n += release(keys, i, dst[n:])}
	keys.pedal = {}
	return n
}

@(private)
receive :: proc(keys: ^Keys, msg: u32, laptop: bool, dst: []Note) -> int {
	channel := 16 if laptop else int(msg & 15)
	status := msg & 0xf0
	key := int((msg >> 8) & 127)
	value := int((msg >> 16) & 127)
	if status == 0xb0 {
		// CC121 resets sustain without releasing physically held keys.
		pedal_only := key == 64 || key == 121
		if pedal_only {
			keys.pedal[channel] = key == 64 && value >= 64
			if keys.pedal[channel] {return 0}
		} else if key == 120 || key == 123 {
			keys.pedal[channel] = false
		} else {return 0}
		n := 0
		for voice, i in keys.voices {
			if voice.channel == channel && (!pedal_only || voice.sustained) {
				n += release(keys, i, dst[n:])
			}
		}
		return n
	}
	if status != 0x90 && status != 0x80 {return 0}
	down := status == 0x90 && value != 0
	slot, oldest := -1, 0
	for &v, i in keys.voices {
		if v.order == 0 {
			if slot == -1 {slot = i}
			continue
		}
		if v.pitch == key && v.channel == channel {
			if down {slot = i; break}
			if keys.pedal[channel] {
				v.sustained = true
				return 0
			}
			return release(keys, i, dst)
		}
		if v.order < keys.voices[oldest].order {oldest = i}
	}
	if !down {return 0}
	if slot < 0 {slot = oldest}
	n := release(keys, slot, dst)
	keys.serial += 1
	keys.voices[slot] = {
		pitch   = key,
		channel = channel,
		order   = keys.serial,
	}
	dst[n] = {slot, key, value, 0, channel}
	return n + 1
}

// Preserve a short burst across 128-frame blocks without waiting for
// future input. The device clock has an arbitrary origin and can wrap.
@(private)
offset_in_block :: proc(keys: ^Keys, stamp_ms: u32) -> int {
	b := &keys.burst
	if !b.active {b.active, b.stamp_ms = true, stamp_ms}
	delta := stamp_ms - b.stamp_ms
	if delta > 10 {return 0}
	return int(delta) * (RATE / 1000) - b.elapsed
}

// Snapshot both write heads before the generation. A concurrent panic
// may invalidate older events, never a fresh event behind the snapshot.
notes :: proc(keys: ^Keys, p: ^Page, dst: ^[MAX_NOTES]Note) -> int {
	dropped := sync.atomic_load(&p.dropped)
	queues := [2]^Commands{&p.midi, &p.keyboard}
	r, w: [2]u32
	bad := false
	for q, i in queues {
		r[i], w[i] = sync.atomic_load(&q.read), sync.atomic_load(&q.write)
		if w[i] - r[i] > EVENTS {bad = true}
	}
	epoch := sync.atomic_load(&p.note_epoch)
	count := 0
	keys.wheels.count = 0
	panic_requested := bad || keys.epoch != epoch
	if panic_requested {
		keys.epoch = epoch
		keys.burst = {}
		count = release_all(keys, dst[:])
		keys.wheels.skip = 0
	}
	if !bad && dropped != keys.wheels.dropped {
		// A discarded controller might have been the wheel springing
		// back. Skip expression in the overloaded snapshot, including
		// events still scheduled across later blocks. Keys keep priority.
		keys.wheels.skip = w[0] - r[0]
	}
	if panic_requested || dropped != keys.wheels.dropped {
		for _, ch in keys.wheels.touched {reset_wheels(&keys.wheels, ch, count, 0)}
	}
	keys.wheels.dropped = dropped
	if bad {r = w}

	// Resolve gates in actual sample order. Preserve the historical tie
	// break (physical before typing at zero), then process timed input.
	// Each pass visits only the unread part of its bounded queue.
	for pass in 0 ..< 3 {
		i := 1 if pass == 1 else 0
		offset := 0
		for r[i] != w[i] &&
		    count <= MAX_NOTES - MAX_VOICES &&
		    count + keys.wheels.count <= MAX_LIVE_EVENTS - MAX_VOICES - 3 {
			ev := queues[i].messages[r[i] & (EVENTS - 1)]
			skip := i == 0 && keys.wheels.skip > 0 && controller(ev.msg) >= 0
			if ev.epoch == epoch && !skip {
				if i == 0 {
					offset = max(offset, offset_in_block(keys, ev.stamp_ms))
					if offset >= BLOCK || (pass == 0 && offset > 0) {break}
					gesture(&keys.wheels, ev.msg, count, offset)
				}
				n := receive(keys, ev.msg, i == 1, dst[count:])
				for &note in dst[count:count + n] {note.offset = offset}
				count += n
			}
			if i == 0 && keys.wheels.skip > 0 {keys.wheels.skip -= 1}
			r[i] += 1
		}
	}
	if r[0] == w[0] {
		keys.burst = {}
	} else {
		keys.burst.elapsed = min(RATE / 100, keys.burst.elapsed + BLOCK)
	}
	for q, i in queues {sync.atomic_store(&q.read, r[i])}
	if count > 0 {
		order: u64
		held: u32
		for g in keys.voices {
			if g.order == 0 {continue}
			held += 256
			if g.order > order {
				order = g.order
				held = (held &~ u32(255)) | u32(g.pitch)
			}
		}
		sync.atomic_store(&p.held, held)
	}
	return count
}
