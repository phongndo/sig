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
	pickup: int, // first click-grid frame, signed when the lead precedes zero
	total:  int,
	second: int, // UI boundary between two pickups, in frames from the first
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
	if bar <= 0 {return {}}
	timeline := model.Clock{tempo, rt.click.points}
	tick := model.tick_at_frame(frame, timeline, RATE)
	if tick < 0 || tick >= model.MAX_TICK {return {}}
	total := model.frame(bars * bar, tempo, RATE)
	pickup := frame - model.frame(tick - tick % bar, tempo, RATE)
	second := model.frame(bar, tempo, RATE)
	if len(timeline.points) > 0 || len(rt.click.meters) > 0 {
		grid := model.Meter_Map{meter, rt.click.meters}
		measure := click_bar(grid, tick)
		offset := tick - measure.start
		origin := model.frame(tick, timeline, RATE)
		width := model.frame(tick + 1, timeline, RATE) - origin
		// Walk real bars, including a short bar cut off by a change.
		// Always use the punch's original offset, even after a clamp.
		for i in 0 ..< bars {
			measure = click_bar(grid, measure.start - 1)
			first := measure.start + offset
			if first >= measure.end {
				first = measure.end - 1 - (measure.end - 1 - measure.start) % measure.beat_ticks
			}
			begin := click_frame(first, timeline, RATE)
			prior_width := click_frame(first + 1, timeline, RATE) - begin
			fraction := ((frame - origin) * prior_width + width / 2) / width
			pickup = begin + min(prior_width - 1, fraction)
			if i == 0 {second = pickup}
		}
		second -= pickup
		total = frame - pickup
	}
	if total < 1 || total >= 1 << 24 {return {}}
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
	c.second = second
	sync.atomic_store(&c.gain, transmute(u32)gain)
	sync.atomic_store(&c.pickup, pickup)
	sync.atomic_store(&c.total, total)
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

// A publication already in flight at arm time can still move the cursor
// before the first click. Never start a backing graph at a different sample.
@(private)
count_aligned :: proc "contextless" (rt: ^Playback, tempo, beat, bar: int) -> bool {
	if rt.active == nil || rt.active.plan == nil {return false}
	p := rt.active.plan
	frame := sync.atomic_load(&rt.click.anchor.frame)
	w := rt.window
	if rt.cursor.frame != frame ||
	   frame >= p.length ||
	   p.tempo_milli != tempo ||
	   p.tempo_id != rt.click.map_id ||
	   p.meter_id != rt.click.meter_id ||
	   w.end > w.start && (frame < w.start || frame >= w.end) {return false}
	if p.beat_ticks == 0 && p.bar_ticks == 0 {return beat == model.PPQ && bar == model.BAR}
	return p.beat_ticks == beat && p.bar_ticks == bar
}

// The input may already be advancing when output enters its next quantum.
// Sample state once per block and split exactly at the scheduled boundary.
device_output :: proc "contextless" (rt: ^Playback, out: [][2]f32) {
	c := &rt.click.count
	s := sync.atomic_load(&c.state)
	if s.phase != .Counting || len(out) == 0 {process(rt, out); return}

	n := min(len(out), int(s.left))
	process(rt, out[:n])
	anchor := sync.atomic_load(&rt.click.anchor.word)
	word := sync.atomic_load(&rt.control)
	tempo := int(anchor & 0x7ffff)
	beat, bar := click_anchor_grid(anchor)
	next := s
	acquired := tempo != 0 && click_acquire(&rt.click, anchor)
	if !acquired ||
	   sync.atomic_load(&c.state) != s ||
	   word & CTRL_PLAY != 0 ||
	   (word & CTRL_EPOCH_MASK) >> CTRL_EPOCH_SHIFT != s.transport_epoch ||
	   s.backing && !count_aligned(rt, tempo, beat, bar) {
		next.phase = .Failed
	} else {
		if s.backing {preprime(rt, word | CTRL_PLAY)}
		total := sync.atomic_load(&c.total)
		// A pickup keeps its phase against the project grid.
		phase := sync.atomic_load(&c.pickup)
		gain := transmute(f32)sync.atomic_load(&c.gain)
		click_span(
			out[:n],
			phase + total - int(s.left),
			model.Clock{tempo, rt.click.points},
			RATE,
			gain,
			beat,
			bar,
			rt.click.meters,
		)
		next.left -= u64(n)
		if next.left == 0 {next.phase = .Starting}
	}
	if acquired {sync.atomic_store(&rt.click.reading, false)}
	_, won := sync.atomic_compare_exchange_strong(&c.state, s, next)
	if won && next.phase == .Starting {
		started := !s.backing || count_start(rt, word)
		final := next
		final.phase = .Started if started else .Failed
		sync.atomic_compare_exchange_strong(&c.state, next, final)
	}
	if n < len(out) {process(rt, out[n:])}
}
