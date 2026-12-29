package monitor

import "core:sync"

// Stable for the lifetime of the device. UI detaches the page before retiring
// its owner. A single consumer of each kind announces itself before loading
// the pointer. A reader that begins after detach cannot acquire the old page.
Port :: struct {
	current:          ^Page,
	reading, writing: bool,
	// Device callback only. Short ramps soften starvation and re-entry.
	last:             [2]f32,
	warm:             int,
}

connect :: proc(port: ^Port, page: ^Page) {
	sync.atomic_store(&port.current, page)
}

quiescent :: proc(port: ^Port) -> bool {
	return !sync.atomic_load(&port.reading) && !sync.atomic_load(&port.writing)
}

// Both producers can request a panic. Events queued afterwards belong
// to the new generation even if the worker has not run since the request.
request_panic :: proc "contextless" (p: ^Page) {
	sync.atomic_add(&p.note_epoch, 1)
}

push :: proc "contextless" (p: ^Page, queue: ^Commands, msg: u32, stamp_ms := u32(0)) -> bool {
	if msg == 0 {
		request_panic(p)
		return true
	}
	epoch := sync.atomic_load(&p.note_epoch)
	w := sync.atomic_load(&queue.write)
	depth := w - sync.atomic_load(&queue.read)
	// Reserve room for all voice releases and pedal-up behind a flood.
	// The worker neutralizes touched controllers on this overrun. It
	// needs no extra slot and never releases a key for a lost gesture.
	if depth >= MIDI_WHEEL_SLOTS && queue == &p.midi && controller(msg) >= 0 {
		sync.atomic_add(&p.dropped, 1)
		return false
	}
	if depth >= EVENTS {
		sync.atomic_add(&p.dropped, 1)
		request_panic(p)
		return false
	}
	queue.messages[w & (EVENTS - 1)] = {msg, stamp_ms, epoch}
	sync.atomic_store(&queue.write, w + 1)
	return true
}

// Return true even on overflow so a lost note-on cannot trigger the sampler.
midi :: proc "contextless" (port: ^Port, msg: u32, stamp_ms := u32(0)) -> bool {
	if sync.atomic_load(&port.current) == nil {return false}
	sync.atomic_store(&port.writing, true)
	p := sync.atomic_load(&port.current)
	if p != nil {_ = push(p, &p.midi, msg, stamp_ms)}
	sync.atomic_store(&port.writing, false)
	return p != nil
}

// Treat the entire output from a native module as untrusted. Bad values must
// never enter the master meters or survive as release state.
@(private)
safe :: proc "contextless" (x: f32) -> f32 {
	bits := transmute(u32)x & 0x7fffffff
	if bits >= 0x7f800000 || bits < 0x00800000 {return 0}
	return clamp(x, -1, 1)
}

RAMP :: 32

// Add to the device mix without waiting for, waking or calling the producer.
// The only variable amount of work is proportional to the requested frames.
// consumed reports only frames from the producer, excluding a synthetic
// fade on starvation or detach. The caller never needs to borrow the page.
mix :: proc "contextless" (
	port: ^Port,
	out: [][2]f32,
	gain: f32,
	consumed: ^int = nil,
	transcript: ^Transcript = nil,
	motion: ^Motion = nil,
) -> bool {
	if consumed != nil {consumed^ = 0}
	if sync.atomic_load(&port.current) == nil && port.warm == 0 {return false}
	sync.atomic_store(&port.reading, true)
	p := sync.atomic_load(&port.current)
	n := 0
	if p != nil {
		r := sync.atomic_load(&p.read)
		depth := sync.atomic_load(&p.write) - r
		if depth <= CAPACITY {n = min(len(out), int(depth))}
		for &dst, i in out[:n] {
			src := p.samples[(r + u32(i)) & (CAPACITY - 1)]
			port.warm = min(port.warm + 1, RAMP)
			port.last = [2]f32{safe(src[0]), safe(src[1])} * gain
			dst += port.last * (f32(port.warm) / RAMP)
		}
		if motion != nil {
			publish_motion(p, r + u32(n), advance(motion^, len(out)))
		}
		if n > 0 {
			// Consume the corresponding note metadata while these blocks
			// are still protected by both port.reading and the audio ring.
			if transcript != nil {consume_played(transcript, p, r, n)}
			sync.atomic_store(&p.read, r + u32(n))
		}
		// A partial final callback is normal on a finite audition. The
		// last sample still decays through fade, including after detach.
		if n < len(out) && (!p.audition || r + u32(n) < sync.atomic_load(&p.total)) {
			sync.atomic_add(&p.underruns, 1)
		}
	}
	sync.atomic_store(&port.reading, false)
	if consumed != nil {consumed^ = n}
	fade(port, out[n:])
	return true
}

// A retiring mixer may drain only its last finite sample, never the ring.
fade :: proc "contextless" (port: ^Port, out: [][2]f32) {
	for &dst in out {
		if port.warm == 0 {break}
		port.warm -= 1
		dst += port.last * (f32(port.warm) / RAMP)
	}
}
