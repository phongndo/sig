package audio

MAX_VOICES :: 128

// Borrowed read-only data. Keep the plan's arena and any asset lease alive.
Sample :: struct {
	frames: [][2]f32, // includes trailing sentinel
	rate:   int,
}

@(private)
Event :: struct {
	start, end:  int, // half-open output frame range
	step:        u64, // 32.32 source frames per output frame
	gain:        [2]f32,
	velocity:    f32, // linear velocity scale so live preview can re-apply balance
	source:      [][2]f32,
	keys:        ^Keys_Voice, // native Keys when source is nil, both nil for silent live MIDI
	track:       int,
	fade:        int, // de-click release taper length in output frames (0 = none)
	loop_start:  int, // source frame loop start (inclusive)
	loop_end:    int, // source frame loop end (exclusive)
	loop_xfade:  int, // source frame loop crossfade width (0 = loop off)
	slide_start: int, // FL-style portamento slide start offset (relative to event.start)
	slide_end:   int, // FL-style portamento slide end offset (0 = no slide)
	slide_step:  u64, // target 32.32 source step reached at slide_end
	window:      ^Clip_Window,
}

// Immutable after compilation. Each lane contains non-overlapping events in
// chronological order. Only leased PCM may outlive the plan arena.
Plan :: struct {
	prints:                                    [METER_TRACKS]Print_Status,
	tempo_points:                              []Tempo_Point,
	tempo_id:                                  u64,
	meter_points:                              []Meter_Point,
	meter_id:                                  u64,
	beat_ticks, bar_ticks:                     int,
	rate, tempo_milli, frames, length, voices: int,
	lead:                                      int, // automatic pre-delay lead frames for negative track/articulation delays
	lanes:                                     [MAX_VOICES][]Event,
	tracks:                                    int,
	balances:                                  [METER_TRACKS][2]f32,
	source_audible:                            [METER_TRACKS]bool, // track can supply its own clips under current routing and solos
	latency:                                   int, // longest active path to Master in frames
	inserts:                                   ^Inserts,
	routing:                                   ^Routing, // nil preserves direct non-routed path
	sources:                                   []Plan_Source, // decoded data for control-thread waveform readers
	recording:                                 bool,
}

// Exclusively owned by the processing thread. Call prepare_cursor for plans with inserts.
Cursor :: struct {
	frame:   int,
	next:    [MAX_VOICES]int,
	inserts: ^Insert_State,
	reset:   bool,
}

// Defer clearing effect memory until the next render, so an outgoing
// crossfade can still consume the old state after a seek is requested.
mark_reset :: proc "contextless" (cursor: ^Cursor) {
	if cursor.inserts != nil {cursor.reset = true}
}

seek :: proc "contextless" (plan: ^Plan, cursor: ^Cursor, frame: int) {
	mark_reset(cursor)
	cursor.frame = clamp(frame, 0, plan.frames)
	for lane, i in plan.lanes[:plan.voices] {
		lo, hi := 0, len(lane)
		for lo < hi {
			mid := (lo + hi) / 2
			if lane[mid].end <= cursor.frame {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		cursor.next[i] = lo
	}
}

@(private)
taper_frames :: proc "contextless" (rate: int) -> int {
	return max(1, rate * 5 / 1000)
}

@(private)
release_gain :: proc "contextless" (rem, fade: int) -> f32 {
	t := f32(rem) / f32(fade + 1)
	return t * t * (3 - 2 * t)
}

// Closed-form 32.32 source phase at event-local frame `off` under linear
// portamento slide from event.step -> event.slide_step over [slide_start, slide_end).
// Block-size invariant and seek-exact with zero per-block state.
@(private = "file")
slide_phase_at :: #force_inline proc "contextless" (event: ^Event, off: int) -> u64 {
	s0 := f64(event.step)
	s1 := f64(event.slide_step)
	ss := event.slide_start
	se := event.slide_end
	if off <= ss {return u64(off) * event.step}
	base := f64(ss) * s0
	dur := f64(se - ss)
	if off < se {
		u := f64(off - ss)
		p := base + u * s0 + 0.5 * (s1 - s0) * u * u / dur
		return u64(max(0.0, p))
	}
	p_end := base + 0.5 * (s0 + s1) * dur
	p := p_end + f64(off - se) * s1
	return u64(max(0.0, p))
}

// Share the ordinary interpolator, envelope and live fader. A span keeps
// its original indices into all three, even when seeking into the return.
@(private)
mix_linear :: proc "contextless" (
	event: ^Event,
	offset: int,
	output: [][2]f32,
	gain: $Gain,
	$tap: bool,
	$overwrite: bool,
	bus: [][2]f32,
	lo, hi: int,
	$blended: bool,
) {
	ramping :: Gain == [][2]f32
	event_len := event.end - event.start
	fade_start := event_len - event.fade
	sliding := event.slide_end > event.slide_start
	max_src := len(event.source) - 2
	phase := u64(offset + lo) * event.step
	if event.window != nil {phase += event.window.phase}
	for j in lo ..< hi {
		off := offset + j
		cur_phase := slide_phase_at(event, off) if sliding else phase
		i := int(cur_phase >> 32)
		if i > max_src {break}
		f := f32(u32(cur_phase)) / 4294967296
		a, b := event.source[i], event.source[i + 1]
		sample_val := a + (b - a) * f
		when ramping {
			value := sample_val * (gain[j] * event.velocity)
		} else {
			value := sample_val * gain
		}
		if event.window != nil {
			value *= clip_gain(event.window, off)
		} else if off >= fade_start {
			value *= release_gain(event_len - off, event.fade)
		}
		when blended {
			span := event.window.blend
			d := clamp(min(off - span.left, span.right - 1 - off), 0, span.ramp - 1)
			t := f32(d) / f32(span.ramp - 1)
			g := t * t * (3 - 2 * t)
			value *= g if span.incoming else 1 - g
		}
		output[j] += value
		when tap {
			when overwrite {bus[j] = value} else {bus[j] += value}
		}
		phase += event.step
	}
}

// The old take owns both rounding slivers outside [left,right). Skip
// its replaced interior entirely. A first meter tap must still overwrite
// the skipped samples because the tile may contain a previous block.
@(private)
mix_blend :: proc "contextless" (
	event: ^Event,
	offset: int,
	output: [][2]f32,
	gain: $Gain,
	$tap: bool,
	$overwrite: bool,
	bus: [][2]f32,
) {
	b := event.window.blend
	n := len(output)
	if b.incoming {
		lo, hi := clamp(b.left - offset, 0, n), clamp(b.right - offset, 0, n)
		when tap && overwrite {
			for &v in bus[:lo] {v = {}}
			for &v in bus[hi:] {v = {}}
		}
		if offset >= b.left + b.ramp && offset + n <= b.right - b.ramp {
			mix_linear(event, offset, output, gain, tap, overwrite, bus, 0, n, false)
		} else {
			mix_linear(event, offset, output, gain, tap, overwrite, bus, lo, hi, true)
		}
	} else {
		lo := clamp(b.left + b.ramp - offset, 0, n)
		hi := clamp(b.right - b.ramp - offset, 0, n)
		when tap && overwrite {
			for &v in bus[lo:hi] {v = {}}
		}
		if lo > 0 {mix_linear(event, offset, output, gain, tap, overwrite, bus, 0, lo, true)}
		if hi < n {mix_linear(event, offset, output, gain, tap, overwrite, bus, hi, n, true)}
	}
}

// Stateless phase at every offset makes both random access and block-size
// independence exact. Sample bounds follow from compile's ceiling division
// and validated loop intervals.
@(private)
mix :: proc "contextless" (
	event: ^Event,
	offset: int,
	output: [][2]f32,
	gain: $Gain,
	$tap: bool,
	$overwrite: bool,
	bus: [][2]f32,
) {
	ramping :: Gain == [][2]f32
	#assert(ramping || Gain == [2]f32)
	if event.source == nil {
		if event.keys != nil {mix_keys(event, offset, output, gain, tap, overwrite, bus)}
		return
	}
	if event.loop_xfade == 0 && event.fade == 0 && event.window == nil {
		phase := u64(offset) * event.step
		for &dst, j in output {
			when !tap && !ramping {_ = j}
			i := int(phase >> 32)
			f := f32(u32(phase)) / 4294967296
			a, b := event.source[i], event.source[i + 1]
			sample_val := a + (b - a) * f
			when ramping {
				value := sample_val * (gain[j] * event.velocity)
			} else {
				value := sample_val * gain
			}
			dst += value
			when tap {
				when overwrite {bus[j] = value} else {bus[j] += value}
			}
			phase += event.step
		}
		return
	}

	if event.loop_xfade == 0 {
		if event.window != nil && event.window.blend != nil {
			mix_blend(event, offset, output, gain, tap, overwrite, bus)
		} else {
			mix_linear(event, offset, output, gain, tap, overwrite, bus, 0, len(output), false)
		}
		return
	}

	event_len := event.end - event.start
	fade_start := event_len - event.fade
	loop_start := event.loop_start
	loop_end := event.loop_end
	xfade := event.loop_xfade
	tail_base := loop_end - xfade
	pivot := u64(tail_base) << 32
	period := u64(tail_base - loop_start) << 32
	xfade_fp := u64(xfade) << 32
	step_mod := event.step % period

	total := u128(u64(offset)) * u128(event.step)
	in_loop := total >= u128(pivot)
	phase: u64
	w: u64
	if in_loop {
		w = u64((total - u128(pivot)) % u128(period))
	} else {
		phase = u64(total)
	}

	has_fade := event.fade > 0
	for &dst, j in output {
		when !tap && !ramping {_ = j}
		sample_val: [2]f32
		if !in_loop {
			i := int(phase >> 32)
			f := f32(u32(phase)) / 4294967296
			a, b := event.source[i], event.source[i + 1]
			sample_val = a + (b - a) * f
			phase += event.step
			if phase >= pivot {
				in_loop = true
				w = (phase - pivot) % period
			}
		} else {
			if w < xfade_fp {
				wf := int(w >> 32)
				f := f32(u32(w)) / 4294967296
				it := tail_base + wf
				jt := it + 1
				if jt >= loop_end {jt = loop_end - 1}
				ta, tb := event.source[it], event.source[jt]
				tail_val := ta + (tb - ta) * f
				ih := loop_start + wf
				ha, hb := event.source[ih], event.source[ih + 1]
				head_val := ha + (hb - ha) * f
				alpha := min(f32(f64(w) / f64(xfade_fp)), 1.0)
				s := alpha * alpha * (3 - 2 * alpha)
				sample_val = tail_val + (head_val - tail_val) * s
			} else {
				i := loop_start + int(w >> 32)
				f := f32(u32(w)) / 4294967296
				a, b := event.source[i], event.source[i + 1]
				sample_val = a + (b - a) * f
			}
			w += step_mod
			if w >= period {w -= period}
		}
		when ramping {
			value := sample_val * (gain[j] * event.velocity)
		} else {
			value := sample_val * gain
		}
		if has_fade {
			off := offset + j
			if off >= fade_start {
				value *= release_gain(event_len - off, event.fade)
			}
		}
		dst += value
		when tap {
			when overwrite {bus[j] = value} else {bus[j] += value}
		}
	}
}

// Overwrite interleaved stereo output. Looping cuts one-shot tails precisely
// at the arrangement end. Nonlooping processes the full decay then holds EOF.
process :: proc "contextless" (plan: ^Plan, cursor: ^Cursor, output: [][2]f32, loop: bool) {
	if plan.inserts != nil {
		run_inserts(plan, cursor, output, Region{0, plan.length if loop else 0}, nil)
		return
	}
	if plan.routing != nil {
		run_routed_unmetered(plan, cursor, output, loop)
		return
	}
	run_plan(plan, cursor, output, loop, false, nil, false)
}

METER_TRACKS :: 256
TILE :: 32

@(private)
Mix_Preview :: struct {
	curved:               bool,
	axis:                 Fader_Axis,
	weight_start, weight: f32,
	active:               bool,
	returning:            bool,
	track:                int,
	start:                [2]f32,
	target:               [2]f32,
	current:              [2]f32,
	pos:                  int,
	total:                int,
}

Levels :: struct {
	peaks:   [METER_TRACKS][2]f32,
	buses:   [METER_TRACKS][TILE][2]f32,
	touched: [METER_TRACKS]bool,
	mix:     Mix_Preview,
}

// Reset live gain/pan preview immediately (call on plan swap).
reset_mix :: proc "contextless" (levels: ^Levels) {
	if levels == nil {return}
	levels.mix = {}
}

// Preview an explicit stereo balance. A negative track ramps back to the
// plan. For a single control that leaves the other curve moving, use
// mix_target and preview_target. Repeating a target keeps its ramp.
preview_mix :: proc "contextless" (levels: ^Levels, plan: ^Plan, track: int, target: [2]f32) {
	set_preview(levels, plan, track, target, .Stereo)
}

@(private)
set_preview :: proc "contextless" (
	levels: ^Levels,
	plan: ^Plan,
	track: int,
	input: [2]f32,
	axis: Fader_Axis,
) {
	if levels == nil {return}
	if plan == nil {
		levels.mix = {}
		return
	}
	m := &levels.mix
	ramp := taper_frames(plan.rate)
	// Reject invalid, non-finite or above +60 dB targets by ramping back.
	ok := track >= 0 && track < plan.tracks
	target := input
	switch axis {
	case .Pan:
		ok = ok && target.x >= -1 && target.x <= 1
	case .Gain, .Stereo:
		ok = ok && target.x >= 0 && target.x <= 1000 && target.y >= 0 && target.y <= 1000
		if ok && plan.routing != nil {
			limit := plan.routing.max_gain[track]
			peak := max(target.x, target.y)
			if peak > limit {target *= limit / peak}
		}
	}
	if (ok && automated_row(plan, track)) || (!ok && m.curved) {
		preview_curves(m, track, target, axis, ok, ramp)
		return
	}
	if !ok {
		if !m.active {return}
		if m.track < 0 || m.track >= plan.tracks {
			m^ = {}
			return
		}
		baked := plan.balances[m.track]
		if m.returning && m.target == baked {return}
		if m.current == baked {
			m^ = {}
			return
		}
		m.returning = true
		m.start = m.current
		m.target = baked
		m.pos = 0
		m.total = ramp
		return
	}

	if m.curved {m^ = {}}
	baked := plan.balances[track]
	if m.active && m.track == track {
		if !m.returning && m.target == target {return}
		if m.returning && target == baked && m.target == baked {return}
		if m.current == target {
			if target == baked {
				m^ = {}
			} else {
				m.returning = false
				m.start = target
				m.target = target
				m.pos = ramp
				m.total = ramp
			}
			return
		}
		m.returning = target == baked
		m.start = m.current
		m.target = target
		m.pos = 0
		m.total = ramp
		return
	}

	if target == baked {
		m^ = {}
		return
	}
	m^ = Mix_Preview {
		active  = true,
		track   = track,
		start   = baked,
		target  = target,
		current = baked,
		pos     = 0,
		total   = ramp,
	}
}

@(private)
mix_eval :: proc "contextless" (m: ^Mix_Preview, p: int) -> [2]f32 {
	if p >= m.total {return m.target}
	return m.start + (m.target - m.start) * (f32(p) / f32(m.total))
}

@(private)
advance_mix :: proc "contextless" (m: ^Mix_Preview, frames: int) {
	if !m.active || frames <= 0 {return}
	if m.pos < m.total {
		m.pos = min(m.total, m.pos + frames)
		m.current = mix_eval(m, m.pos)
		if m.curved {m.weight = curve_weight(m, m.pos)}
	}
	if m.returning && m.pos >= m.total {
		m^ = {}
	}
}

@(private)
accumulate_meter :: #force_inline proc "contextless" (
	levels: ^Levels,
	track: int,
	samples: [][2]f32,
) {
	peak := levels.peaks[track]
	for s in samples {
		peak.x = max(peak.x, abs(s.x))
		peak.y = max(peak.y, abs(s.y))
	}
	levels.peaks[track] = peak
}

@(private)
meter_tile :: #force_inline proc "contextless" (
	plan: ^Plan,
	cursor: ^Cursor,
	levels: ^Levels,
	track: int,
	samples: [][2]f32,
) {
	if plan.latency > 0 {
		state := cursor.inserts
		i := track * plan.latency + state.meter_pos
		copy(state.meter_delay[i:i + len(samples)], samples)
	} else {
		accumulate_meter(levels, track, samples)
	}
}

// Scratch belongs to the caller and survives blocks. The output mix
// always sums voices in the reference order, even when tapping tracks.
process_metered :: proc "contextless" (
	plan: ^Plan,
	cursor: ^Cursor,
	output: [][2]f32,
	loop: bool,
	levels: ^Levels,
) {
	levels.peaks = {}
	if plan.inserts != nil {
		run_inserts(plan, cursor, output, Region{0, plan.length if loop else 0}, levels)
		return
	}
	run_metered(plan, cursor, output, loop, levels)
}

@(private)
reset_cursor :: proc "contextless" (cursor: ^Cursor, voices: int) {
	cursor.frame = 0
	for &next in cursor.next[:voices] {
		next = 0
	}
}

// Specialize the steady mix separately. A short loop can visit every voice
// several times per block, even with the preview fader untouched.
@(private)
run_metered :: proc "contextless" (
	plan: ^Plan,
	cursor: ^Cursor,
	output: [][2]f32,
	loop: bool,
	levels: ^Levels,
) {
	if plan.routing != nil {
		run_routed_metered(plan, cursor, output, loop, levels)
		return
	}
	if levels.mix.active {
		run_plan(plan, cursor, output, loop, true, levels, true)
	} else {
		run_plan(plan, cursor, output, loop, true, levels, false)
	}
}

@(private)
mix_bus :: #force_inline proc "contextless" (
	e: ^Event,
	offset: int,
	dst, bus: [][2]f32,
	first: bool,
	gain: $Gain,
) {
	if first {mix(e, offset, dst, gain, true, true, bus)} else {mix(e, offset, dst, gain, true, false, bus)}
}

@(private)
run_plan :: proc "contextless" (
	plan: ^Plan,
	cursor: ^Cursor,
	output: [][2]f32,
	loop: bool,
	$tap: bool,
	levels: ^Levels,
	$live: bool,
) {
	#assert(!live || tap)
	for &dst in output {
		dst = {}
	}
	if len(output) == 0 {return}
	limit := plan.length if loop else plan.frames
	if limit == 0 {
		when live {advance_mix(&levels.mix, len(output))}
		return
	}
	if plan.voices == 0 {
		if loop {
			if cursor.frame >= limit {cursor.frame = 0}
			cursor.frame = (cursor.frame + len(output)) % limit
		} else if cursor.frame < limit {
			cursor.frame = min(cursor.frame + len(output), limit)
		}
		when live {advance_mix(&levels.mix, len(output))}
		return
	}
	when tap {
		#assert(METER_TRACKS <= 256)
		active: [METER_TRACKS]u8
		active_count := 0
	}
	when live {
		tile_bal: [TILE][2]f32
		preview_track :=
			levels.mix.track if (levels.mix.active && levels.mix.track >= 0 && levels.mix.track < plan.tracks) else -1
	}
	at := 0
	for at < len(output) {
		if cursor.frame >= limit {
			if !loop {break}
			reset_cursor(cursor, plan.voices)
		}
		n := min(len(output) - at, limit - cursor.frame)
		when tap {
			n = min(n, TILE)
			when live {bal_ready := false}
		}
		stop := cursor.frame + n
		for lane, i in plan.lanes[:plan.voices] {
			for cursor.next[i] < len(lane) {
				e := &lane[cursor.next[i]]
				if e.start >= stop {break}
				start := max(e.start, cursor.frame)
				from := at + start - cursor.frame
				to := at + min(e.end, stop) - cursor.frame
				when tap {
					first := !levels.touched[e.track]
					if first {
						levels.touched[e.track] = true
						active[active_count] = u8(e.track)
						active_count += 1
						if from > at {
							for &sample in levels.buses[e.track][:from - at] {sample = {}}
						}
						if to < at + n {
							for &sample in levels.buses[e.track][to - at:n] {sample = {}}
						}
					}
					bus := levels.buses[e.track][from - at:to - at]
					offset := start - e.start
					dst := output[from:to]
					when live {
						if e.track == preview_track && levels.mix.pos < levels.mix.total {
							if !bal_ready {
								for j in 0 ..< n {
									tile_bal[j] = mix_eval(&levels.mix, levels.mix.pos + j + 1)
								}
								bal_ready = true
							}
							mix_bus(e, offset, dst, bus, first, tile_bal[from - at:to - at])
						} else {
							g :=
								levels.mix.target * e.velocity if e.track == preview_track else e.gain
							mix_bus(e, offset, dst, bus, first, g)
						}
					} else {
						mix_bus(e, offset, dst, bus, first, e.gain)
					}
				} else {mix(e, start - e.start, output[from:to], e.gain, false, false, nil)}
				if e.end > stop {break}
				cursor.next[i] += 1
			}
		}
		when tap {
			for k in 0 ..< active_count {
				track := int(active[k])
				levels.touched[track] = false
				meter_tile(plan, cursor, levels, track, levels.buses[track][:n])
			}
			active_count = 0
		}
		when live {
			if preview_track >= 0 {
				advance_mix(&levels.mix, n)
				if !levels.mix.active {preview_track = -1}
			}
		}
		at += n
		cursor.frame = stop
		if loop && cursor.frame == limit {
			reset_cursor(cursor, plan.voices)
		}
	}
	when live {
		if preview_track >= 0 && at < len(output) {
			advance_mix(&levels.mix, len(output) - at)
		}
	}
}

// Add a bounded slice of one live note to the same stereo bus as playback.
play_voice :: proc "contextless" (v: ^Live_Voice, out: [][2]f32) -> bool {
	if v.infinite {
		mix(&v.event, v.offset, out, v.event.gain, false, false, nil)
		v.offset += len(out)
		return true
	}
	if v.offset >= v.event.end {return false}
	n := min(len(out), v.event.end - v.offset)
	mix(&v.event, v.offset, out[:n], v.event.gain, false, false, nil)
	v.offset += n
	return v.offset < v.event.end
}

// Begin a 5 ms de-click release taper on a sounding live voice.
release_voice :: proc "contextless" (v: ^Live_Voice) {
	if v.released {return}
	v.released = true
	taper := taper_frames(v.rate)
	if v.infinite {
		v.infinite = false
		taper = min(taper, max(int) - v.offset)
		v.event.end = v.offset + taper
		v.event.fade = taper
		return
	}
	remaining := v.event.end - v.offset
	if remaining <= 0 {return}
	taper = min(taper, remaining)
	v.event.end = v.offset + taper
	v.event.fade = taper
}
