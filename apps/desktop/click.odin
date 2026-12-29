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

Click :: struct {
	count:                 Count_In,
	// UI publishes one gain + level word and one take anchor. Zeroed
	// playback starts silent. No table or plan is shared across threads.
	settings, anchor:      u64,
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

CLICK_EPOCH_SHIFT :: 55
#assert(model.MAX_TICK < 1 << 30)

// Without backing clips, follow the tick containing the uncorrected input
// start. New takes at the same tick need a fresh epoch.
// One coherent word holds tick [0,30), milli-BPM [30,49), numerator - 1
// [49,53), denominator index [53,55) and generation [55,64).
// Capture joins the previous device before another arm, so no late writer
// can survive a complete wrap of the nine-bit generation.
// The capture callback may write once, on its first input frame. Stop advances
// the epoch even before an input has opened. A late packet cannot re-arm it.
click_arm :: proc "contextless" (
	anchor: ^u64,
	before: u64,
	start_tick, tempo_milli: int,
	signature := model.Meter{},
) {
	if start_tick < 0 ||
	   start_tick > model.MAX_TICK ||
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
		next << CLICK_EPOCH_SHIFT |
		unit << 53 |
		u64(meter.numerator - 1) << 49 |
		u64(tempo_milli) << 30 |
		u64(start_tick)
	sync.atomic_compare_exchange_strong(anchor, before, value)
}

click_record_stop :: proc(rt: ^Playback) {
	epoch := (sync.atomic_load(&rt.click.anchor) >> CLICK_EPOCH_SHIFT) + 1
	sync.atomic_store(&rt.click.anchor, epoch << CLICK_EPOCH_SHIFT)
}

// Damped, rounded pulse. Phase and envelope both use the sample index
// within the beat. Partial blocks and seeks reproduce the same waveform.
@(private)
click_span :: proc "contextless" (
	out: [][2]f32,
	frame, tempo, rate: int,
	gain: f32,
	beat := model.PPQ,
	bar := model.BAR,
) {
	if len(out) == 0 || gain <= 0 {return}
	tick := model.tick_at_frame(frame, tempo, rate)
	if tick < 0 {return}
	length := rate / 50
	if beat <= 0 || bar <= 0 {return}
	for at := tick - tick % beat; at <= model.MAX_TICK; at += beat {
		start := model.frame(at, tempo, rate) - frame
		if start >= len(out) {break}
		lo, hi := max(start, 0), min(start + length, len(out))
		if hi <= lo {continue}
		strong := at % bar == 0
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
	meter := model.Meter{int((anchor >> 49) & 15) + 1, 2 << ((anchor >> 53) & 3)}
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
	anchor := sync.atomic_load(&c.anchor)
	tempo := int((anchor >> 30) & 0x7ffff)
	recording := tempo != 0
	if recording {
		phase := sync.atomic_load(&c.count.state).phase
		if phase != .Off && phase != .Started {return false}
	}
	if plan == nil && !recording {return false}
	gain := transmute(f32)u32(sync.atomic_load(&c.settings))
	if gain == 0 && !recording {return false}

	if plan != nil {
		c.frame, c.tempo, c.rate = start, plan.tempo_milli, plan.rate
		c.beat_ticks, c.bar_ticks = plan.beat_ticks, plan.bar_ticks
		if c.beat_ticks == 0 && c.bar_ticks == 0 {c.beat_ticks, c.bar_ticks = model.PPQ, model.BAR}
	} else if anchor != c.seen {
		c.frame = model.frame(int(anchor & 0x3fffffff), tempo, RATE)
		c.tempo, c.rate = tempo, RATE
		c.beat_ticks, c.bar_ticks = click_anchor_grid(anchor)
	}
	c.seen = anchor
	if window.end > window.start {
		if c.frame < window.start || c.frame >= window.end {c.frame = window.start}
		for pos := 0; pos < len(out); {
			n := min(window.end - c.frame, len(out) - pos)
			click_span(out[pos:pos + n], c.frame, c.tempo, c.rate, gain, c.beat_ticks, c.bar_ticks)
			c.frame += n
			if c.frame == window.end {c.frame = window.start}
			pos += n
		}
	} else {
		n := len(out)
		if plan != nil && !recording {n = min(n, max(0, plan.frames - start))}
		click_span(out[:n], c.frame, c.tempo, c.rate, gain, c.beat_ticks, c.bar_ticks)
		c.frame += n
	}
	return gain > 0
}
