// Block-boundary MIDI input for the isolated instrument. Keep hardware
// channels distinct for key ownership and reserve channel 16 for typing.
package monitor

import "core:sync"

MAX_NOTES :: 256

Note :: struct {
	id, pitch, velocity: int,
}

@(private)
Gate :: struct {
	pitch, channel: int,
	sustained:      bool,
	order:          u64,
}

Keys :: struct {
	voices: [MAX_VOICES]Gate,
	pedal:  [17]bool,
	serial: u64,
}

@(private)
release :: proc(keys: ^Keys, id: int, dst: []Note) -> int {
	g := &keys.voices[id]
	if g.order == 0 {return 0}
	dst[0] = {id, g.pitch, 0}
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
	dst[n] = {slot, key, value}
	return n + 1
}

// Snapshot both write heads once. At most two queue capacities are visited
// per block, even if new input arrives while a plug-in is being serviced.
// Panic on overflow instead of losing a release or leaving the pedal down.
notes :: proc(keys: ^Keys, p: ^Page, dst: ^[MAX_NOTES]Note) -> int {
	count := 0
	queues := [2]^Commands{&p.midi, &p.keyboard}
	panic := sync.atomic_exchange(&p.panic, false)
	for q, i in queues {
		r := sync.atomic_load(&q.read)
		w := sync.atomic_load(&q.write)
		if w - r > EVENTS || panic {
			r = w
			panic = true
		}
		for r != w && count <= MAX_NOTES - MAX_VOICES {
			count += receive(keys, q.messages[r & (EVENTS - 1)], i == 1, dst[count:])
			r += 1
		}
		sync.atomic_store(&q.read, r)
	}
	if panic {
		// A corrupt producer index must not be able to overrun this block.
		if count > MAX_NOTES - MAX_VOICES {count = 0}
		count += release_all(keys, dst[count:])
	}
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
