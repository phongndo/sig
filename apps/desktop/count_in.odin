package main

import "../../src/model"
import "core:math"
import "core:sync"

Count_Phase :: enum u8 {
	Off,
	Waiting,
	Counting,
	Starting,
	Started,
	Cancelled,
	Failed,
}

Count_State :: bit_field u64 {
	left:            u64         | 24,
	bars:            u64         | 2,
	backing:         bool        | 1,
	phase:           Count_Phase | 3,
	transport_epoch: u64         | 16,
	generation:      u64         | 18,
}

// The output callback only accesses storage owned by playback. Never borrow
// a job, worker arena or input device pointer from the other audio thread.
Count_In :: struct {
	state:  Count_State,
	gain:   u32,
	pickup: int, // parked frame within the starting bar
}

Count_Request :: struct {
	count:   ^Count_In,
	waiting: Count_State,
	frame:   int,
}

count_begin :: proc(
	rt: ^Playback,
	bars, frame, tempo: int,
	meter: model.Meter,
	backing: bool,
) -> Count_Request {
	word := sync.atomic_load(&rt.control)
	if bars < 1 || bars > 2 || word & CTRL_PLAY != 0 {return {}}
	bar := model.bar_ticks(meter)
	tick := model.tick_at_frame(frame, tempo, RATE)
	total := model.frame(bars * bar, tempo, RATE)
	if tick < 0 || total < 1 || total >= 1 << 24 {return {}}
	pickup := frame - model.frame(tick - tick % bar, tempo, RATE)
	gain := f32(math.pow(10.0, f64(click_view(rt).db) / 20))
	c := &rt.click.count
	next := Count_State {
		left            = u64(total),
		bars            = u64(bars),
		phase           = .Waiting,
		backing         = backing,
		generation      = (sync.atomic_load(&c.state).generation + 1) & 0x3ffff,
		transport_epoch = (word & CTRL_EPOCH_MASK) >> CTRL_EPOCH_SHIFT,
	}
	sync.atomic_store(&c.gain, transmute(u32)gain)
	sync.atomic_store(&c.pickup, pickup)
	sync.atomic_store(&c.state, next)
	primer_wake(rt)
	return {c, next, frame}
}

// Only the control or disk thread may retry a cancellation. Winning the
// Counting → Starting transition commits the take boundary on the device.
count_cancel :: proc(request: Count_Request, reason := Count_Phase.Cancelled) {
	if request.count == nil {return}
	for {
		s := sync.atomic_load(&request.count.state)
		if s.generation != request.waiting.generation ||
		   (s.phase != .Waiting && s.phase != .Counting) {return}
		next := s
		next.phase = reason
		if _, ok := sync.atomic_compare_exchange_strong(&request.count.state, s, next); ok {return}
	}
}

// The job has joined, so a stale input packet can no longer activate it.
count_reset :: proc(rt: ^Playback) {
	c := &rt.click.count
	next := Count_State {
		generation = sync.atomic_load(&c.state).generation,
	}
	sync.atomic_store(&c.state, next)
}

// Keep everything below this point allocation-free on both audio threads.
count_activate :: proc "contextless" (request: Count_Request) -> bool {
	active := request.waiting
	active.phase = .Counting
	_, ok := sync.atomic_compare_exchange_strong(&request.count.state, request.waiting, active)
	return ok
}

// The input may already be advancing when output enters its next quantum.
// Sample state once per block and split exactly at the scheduled boundary.
device_output :: proc "contextless" (rt: ^Playback, out: [][2]f32) {
	c := &rt.click.count
	s := sync.atomic_load(&c.state)
	if s.phase != .Counting || len(out) == 0 {process(rt, out); return}

	n := min(len(out), int(s.left))
	process(rt, out[:n])
	anchor := sync.atomic_load(&rt.click.anchor)
	word := sync.atomic_load(&rt.control)
	tempo := int((anchor >> 30) & 0x7ffff)
	next := s
	if tempo == 0 ||
	   word & CTRL_PLAY != 0 ||
	   (word & CTRL_EPOCH_MASK) >> CTRL_EPOCH_SHIFT != s.transport_epoch {
		next.phase = .Failed
	} else {
		if s.backing {preprime(rt, word | CTRL_PLAY)}
		beat, bar := click_anchor_grid(anchor)
		total := model.frame(int(s.bars) * bar, tempo, RATE)
		// A pickup keeps its phase against the project grid.
		phase := sync.atomic_load(&c.pickup)
		gain := transmute(f32)sync.atomic_load(&c.gain)
		click_span(out[:n], phase + total - int(s.left), tempo, RATE, gain, beat, bar)
		next.left -= u64(n)
		if next.left == 0 {next.phase = .Starting}
	}
	_, won := sync.atomic_compare_exchange_strong(&c.state, s, next)
	if won && next.phase == .Starting {
		started := !s.backing || count_start(rt, word)
		final := next
		final.phase = .Started if started else .Failed
		sync.atomic_compare_exchange_strong(&c.state, next, final)
	}
	if n < len(out) {process(rt, out[n:])}
}
