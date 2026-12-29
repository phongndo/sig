package main

import "../../src/audio"
import "../../src/model"
import "core:math"
import "core:sync"

CLICK_DEFAULT_DB :: -18
CLICK_MIN_DB :: -60

Click_View :: struct {
	enabled: bool,
	db:      int,
}

Click_Anchor :: struct {
	word:  u64,
	frame: int,
}

Click :: struct {
	count:                 Count_In,
	// UI publishes one gain + level word and one take anchor. Zeroed
	// playback starts silent. The recorded map is independent of plan lifetimes.
	settings:              u64,
	anchor:                Click_Anchor,
	// Control thread prepares a private clock before arming. Stop invalidates
	// its epoch; the next arm may reuse the copy only after the reader exits.
	points:                []model.Tempo_Point,
	meters:                []model.Meter_Point,
	map_id, meter_id:      u64,
	reading:               bool,
	// Callback-owned continuation when a take outlasts the arrangement.
	seen:                  u64,
	frame, tempo, rate:    int,
	beat_ticks, bar_ticks: int,
}

click_view :: proc(rt: ^Playback) -> Click_View {
	v := sync.atomic_load(&rt.click.settings)
	if v == 0 {return {false, CLICK_DEFAULT_DB}}
	return {u32(v) != 0, 1 - int(v >> 32)}
}

click_set :: proc(rt: ^Playback, enabled: bool, db: int) {
	level := clamp(db, CLICK_MIN_DB, 0)
	gain := f32(math.pow(10.0, f64(level) / 20)) if enabled else f32(0)
	sync.atomic_store(&rt.click.settings, u64(1 - level) << 32 | u64(transmute(u32)gain))
}

click_toggle :: proc(rt: ^Playback) {
	v := click_view(rt)
	click_set(rt, !v.enabled, v.db)
}

CLICK_EPOCH_SHIFT :: 25

// The first input packet publishes the exact uncorrected frame before its
// timing word. Capture joins the previous device before another arm. Stop
// advances the epoch so even a late first packet cannot re-arm the click.
// The word holds milli-BPM [0,19), numerator - 1 [19,23), denominator
// index [23,25) and generation [25,64).
click_arm :: proc "contextless" (
	anchor: ^Click_Anchor,
	before: u64,
	start_frame, tempo_milli: int,
	signature := model.Meter{},
) {
	if start_frame < 0 ||
	   start_frame > CTRL_MAX_FRAME ||
	   tempo_milli < 20_000 ||
	   tempo_milli > 400_000 {return}
	meter := model.resolved_meter(signature)
	if !model.valid_meter(meter) {return}
	unit: u64
	switch meter.denominator {
	case 4:
		unit = 1
	case 8:
		unit = 2
	case 16:
		unit = 3
	}
	next := (before >> CLICK_EPOCH_SHIFT) + 1
	value :=
		next << CLICK_EPOCH_SHIFT | unit << 23 | u64(meter.numerator - 1) << 19 | u64(tempo_milli)
	sync.atomic_store(&anchor.frame, start_frame)
	sync.atomic_compare_exchange_strong(&anchor.word, before, value)
}

click_record_stop :: proc(rt: ^Playback) {
	epoch := (sync.atomic_load(&rt.click.anchor.word) >> CLICK_EPOCH_SHIFT) + 1
	sync.atomic_store(&rt.click.anchor.word, epoch << CLICK_EPOCH_SHIFT)
}

// A late block must not read a map being prepared for another take.
// Announce before verifying the epoch. Only the output callback reads it.
@(private)
click_acquire :: proc "contextless" (c: ^Click, anchor: u64) -> bool {
	sync.atomic_store(&c.reading, true)
	if sync.atomic_load(&c.anchor.word) == anchor {return true}
	sync.atomic_store(&c.reading, false)
	return false
}

// The lead can reach before frame zero. Extend the base tempo backwards,
// reflecting the rounded grid. Invert it using a strict one-frame cutoff.
@(private)
click_tick :: proc "contextless" (frame: int, c: model.Clock, rate: int) -> int {
	if frame < 0 {return -1 - model.tick_at_frame(-1 - frame, c.base_milli, rate)}
	return model.tick_at_frame(frame, c, rate)
}

@(private)
click_frame :: proc "contextless" (tick: int, c: model.Clock, rate: int) -> int {
	if tick < 0 {return -model.frame(-tick, c.base_milli, rate)}
	return model.frame(tick, c, rate)
}

// Only the count-in reaches before tick zero. Extend the base meter
// backwards so bar zero ends exactly where the first project bar starts.
@(private)
click_bar :: proc "contextless" (grid: model.Meter_Map, tick: int) -> model.Bar {
	if tick >= 0 {return model.bar_at(grid, tick)}
	width := model.bar_ticks(grid.base)
	start := tick - tick %% width
	return {
		number = 1 + start / width,
		start = start,
		end = start + width,
		meter = grid.base,
		beat_ticks = model.beat_ticks(grid.base),
	}
}

// Damped, rounded pulse. Phase and envelope both use the sample index
// within the beat. Partial blocks and seeks reproduce the same waveform.
@(private)
click_span :: proc "contextless" (
	out: [][2]f32,
	frame: int,
	tempo: $T,
	rate: int,
	gain: f32,
	beat := model.PPQ,
	bar := model.BAR,
	meters: []model.Meter_Point = nil,
) {
	if len(out) == 0 || gain <= 0 {return}
	c: model.Clock
	when T == model.Clock {c = tempo} else {c.base_milli = tempo}
	tick := click_tick(frame, c, rate)
	if tick < 0 && frame >= 0 {return}
	if beat <= 0 || bar <= 0 {return}
	grid := model.Meter_Map{{bar / beat, 4 * model.PPQ / beat}, meters}
	measure := click_bar(grid, tick)
	if measure.beat_ticks <= 0 {return}
	at := tick - (tick - measure.start) % measure.beat_ticks
	for at <= model.MAX_TICK {
		start := click_frame(at, c, rate) - frame
		if start >= len(out) {break}
		strong := at == measure.start
		next := min(at + measure.beat_ticks, measure.end)
		length := rate / 50
		// A meter change can truncate even a single beat. Fit the
		// envelope before the new downbeat regardless of block size.
		if next - at < measure.beat_ticks {
			length = min(length, click_frame(next, c, rate) - frame - start)
		}
		at = next
		if at == measure.end && at <= model.MAX_TICK {measure = click_bar(grid, at)}
		lo, hi := max(start, 0), min(start + length, len(out))
		if hi <= lo {continue}
		hz := 1560 if strong else 1040
		peak := gain if strong else gain * f32(0.68)
		for &dst, i in out[lo:hi] {
			k := lo + i - start + 1
			phase := 4 * f32(k * hz % rate) / f32(rate)
			if phase >= 2 {phase -= 4}
			tone := phase * (2 - abs(phase))
			envelope := 1 - f32(k) / f32(length)
			envelope *= envelope
			attack := min(f32(1), f32(k * 3000) / f32(rate))
			v := peak * attack * envelope * envelope * tone
			dst.x += v
			dst.y += v
		}
	}
}

@(private)
click_anchor_grid :: proc "contextless" (anchor: u64) -> (beat, bar: int) {
	meter := model.Meter{int((anchor >> 19) & 15) + 1, 2 << ((anchor >> 23) & 3)}
	return model.beat_ticks(meter), model.bar_ticks(meter)
}

// Match the audible cursor, after latency compensation and crossfade.
// The output-only pulse never enters an insert, bounce or capture buffer.
@(private)
mix_click :: proc "contextless" (
	c: ^Click,
	out: [][2]f32,
	plan: ^audio.Plan,
	start: int,
	window: audio.Region,
) -> bool {
	anchor := sync.atomic_load(&c.anchor.word)
	tempo := int(anchor & 0x7ffff)
	recording := tempo != 0
	if recording {
		phase := sync.atomic_load(&c.count.state).phase
		if phase != .Off && phase != .Started {return false}
	}
	if plan == nil && !recording {return false}
	gain := transmute(f32)u32(sync.atomic_load(&c.settings))
	if gain == 0 && !recording {return false}

	timeline: model.Clock
	meters: []model.Meter_Point
	if plan == nil {
		if !click_acquire(c, anchor) {return false}
	}
	defer if plan == nil {sync.atomic_store(&c.reading, false)}
	if plan != nil {
		timeline = audio.clock(plan)
		meters = plan.meter_points
		c.frame, c.tempo, c.rate = start, plan.tempo_milli, plan.rate
		c.beat_ticks, c.bar_ticks = plan.beat_ticks, plan.bar_ticks
		if c.beat_ticks == 0 && c.bar_ticks == 0 {c.beat_ticks, c.bar_ticks = model.PPQ, model.BAR}
	} else {
		if anchor != c.seen {
			// If a stop or new arm raced this read, defer to the next block.
			frame := sync.atomic_load(&c.anchor.frame)
			if sync.atomic_load(&c.anchor.word) != anchor {return false}
			c.frame = frame
		}
		timeline = {tempo, c.points}
		meters = c.meters
		c.tempo, c.rate = tempo, RATE
		c.beat_ticks, c.bar_ticks = click_anchor_grid(anchor)
	}
	c.seen = anchor
	if window.end > window.start {
		if c.frame < window.start || c.frame >= window.end {c.frame = window.start}
		for pos := 0; pos < len(out); {
			n := min(window.end - c.frame, len(out) - pos)
			click_span(
				out[pos:pos + n],
				c.frame,
				timeline,
				c.rate,
				gain,
				c.beat_ticks,
				c.bar_ticks,
				meters,
			)
			c.frame += n
			if c.frame == window.end {c.frame = window.start}
			pos += n
		}
	} else {
		n := len(out)
		if plan != nil && !recording {n = min(n, max(0, plan.frames - start))}
		click_span(out[:n], c.frame, timeline, c.rate, gain, c.beat_ticks, c.bar_ticks, meters)
		c.frame += n
	}
	return gain > 0
}
