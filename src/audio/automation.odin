package audio

import "../model"
import "core:math"

// Immutable per-plan data. Keys resolve to mixer indices once. Both ordinary
// stems and master feeds can share these slices through the plan's routing.
@(private)
Fader_Point :: struct {
	frame:                   int,
	value, slope, amplitude: f64,
}

@(private)
Fader_Curves :: struct {
	active:              bool,
	gain, pan:           []Fader_Point,
	base_gain, base_pan: f64,
}

@(private)
compile_automation :: proc(p: ^model.Project, rate: int) -> []Fader_Curves {
	rows := make([]Fader_Curves, len(p.tracks))
	for lane in p.automation {
		if lane.bypassed {continue}
		if lane.parameter != "gain_db" && lane.parameter != "pan" {continue}
		row := model.index(p.tracks, lane.track)
		f := &rows[row]
		f.active = true
		f.base_gain, f.base_pan = math.pow(10.0, p.tracks[row].gain_db / 20), p.tracks[row].pan
		gain := lane.parameter == "gain_db"
		points := make([]Fader_Point, len(lane.points))
		for point, i in lane.points {
			frame := model.frame(point.tick, model.clock(p), rate)
			amplitude := math.pow(10.0, point.value / 20) if gain else point.value
			points[i] = {frame, point.value, 0, amplitude}
			// Even at 400 BPM and 8 kHz, adjacent ticks are at least
			// one frame apart. Validation rules out duplicate ticks.
			if i > 0 && lane.points[i - 1].shape == "linear" {
				prev := &points[i - 1]
				prev.slope = (point.value - prev.value) / f64(frame - prev.frame)
			}
		}
		if gain {f.gain = points} else {f.pan = points}
	}
	return rows
}

// Find the outgoing segment at an absolute frame. The static control owns
// the prefix before point zero. Re-entering at a seek needs no replay.
@(private)
segment :: proc "contextless" (
	points: []Fader_Point,
	base: f64,
	frame: int,
	end: ^int,
) -> Fader_Point {
	lo, hi := 0, len(points)
	for lo < hi {
		mid := (lo + hi) / 2
		if points[mid].frame <= frame {lo = mid + 1} else {hi = mid}
	}
	if lo < len(points) {end^ = min(end^, points[lo].frame)}
	if lo == 0 {return {amplitude = base}}
	return points[lo - 1]
}

@(private)
linear_balance :: #force_inline proc "contextless" (gain, pan: f64) -> [2]f32 {
	return {f32(gain * min(1.0, 1 - pan)), f32(gain * min(1.0, 1 + pan))}
}

@(private)
apply_curves :: proc "contextless" (
	f: ^Fader_Curves,
	buf: [][2]f32,
	start: int,
	window: Region,
	limit: int,
	paused: bool,
	preview: ^Mix_Preview,
) {
	at, frame := 0, start
	for at < len(buf) {
		if window.end > window.start && frame >= window.end {
			frame = window.start + (frame - window.start) % (window.end - window.start)
		}
		hold := paused || frame >= limit
		frame = min(frame, limit)
		end := frame + len(buf) - at
		if window.end > window.start {end = min(end, window.end)}
		if !hold {end = min(end, limit)}
		g := segment(f.gain, f.base_gain, frame, &end)
		p := segment(f.pan, f.base_pan, frame, &end)
		n := len(buf) - at if hold else end - frame
		// Evaluate a linear segment from the original endpoint on every
		// frame. No incremental state can drift across block boundaries.
		for &s, j in buf[at:at + n] {
			now := frame if hold else frame + j
			gain, pan := g.amplitude, p.amplitude
			if g.slope != 0 {gain = math.pow(10.0, (g.value + f64(now - g.frame) * g.slope) / 20)}
			if p.slope != 0 {pan = p.value + f64(now - p.frame) * p.slope}
			if preview != nil {
				pos := preview.pos + at + j + 1
				v, w := mix_eval(preview, pos), curve_weight(preview, pos)
				switch preview.axis {
				case .Gain:
					gain = gain * f64(w) + f64(v.x)
				case .Pan:
					pan = pan * f64(w) + f64(v.x)
				case .Stereo:
					s *= linear_balance(gain, pan) * w + v
					continue
				}
			}
			s *= linear_balance(gain, pan)
		}
		at += n
		frame += n
	}
}

@(private)
Fader_Axis :: enum u32 {
	Stereo,
	Gain,
	Pan,
}

@(private)
automated_row :: #force_inline proc "contextless" (plan: ^Plan, track: int) -> bool {
	return(
		plan != nil &&
		plan.routing != nil &&
		track >= 0 &&
		track < len(plan.routing.automation) &&
		plan.routing.automation[track].active \
	)
}

// The routing validator supplies an absolute ceiling for a single fader
// while every other fader is at its worst-case static or automated gain.
preview_max_db :: proc "contextless" (plan: ^Plan, track: int) -> f64 {
	if plan == nil || plan.routing == nil || track < 0 || track >= plan.tracks {return 12}
	return plan.routing.max_db[track]
}

// Pack an entire gesture into the existing atomic target. A static row keeps
// the old stereo balance. An automated row needs an explicit parameter even
// if the gesture happens to land on the static control's original value.
mix_target :: proc(plan: ^Plan, track: int, gain_db, pan: f64, move_pan: bool) -> u64 {
	gain := min(gain_db, preview_max_db(plan, track))
	if !automated_row(plan, track) {return transmute(u64)balance(gain, pan)}
	axis := Fader_Axis.Pan if move_pan else Fader_Axis.Gain
	value := f32(pan) if move_pan else f32(math.pow(10.0, gain / 20))
	return u64(axis) << 32 | u64(transmute(u32)value)
}

preview_target :: proc "contextless" (levels: ^Levels, plan: ^Plan, track: int, word: u64) {
	if !automated_row(plan, track) {
		preview_mix(levels, plan, track, transmute([2]f32)word)
		return
	}
	axis := word >> 32
	if axis != u64(Fader_Axis.Pan) && axis != u64(Fader_Axis.Gain) {
		preview_mix(levels, plan, -1, {})
		return
	}
	set_preview(levels, plan, track, {transmute(f32)u32(word), 0}, Fader_Axis(axis))
}

// Crossfade from the moving curve to a fixed override and back. A second
// drag during release starts from the existing weights, even between points.
@(private)
preview_curves :: proc "contextless" (
	m: ^Mix_Preview,
	track: int,
	target: [2]f32,
	axis: Fader_Axis,
	active: bool,
	ramp: int,
) {
	if active {
		if !m.curved || m.track != track || m.axis != axis {
			m^ = {
				active = true,
				curved = true,
				track  = track,
				axis   = axis,
				weight = 1,
			}
		} else if !m.returning && m.target == target {return}
	} else if m.returning {return}
	m.start, m.weight_start = m.current, m.weight
	m.pos, m.total = 0, ramp
	m.returning = !active
	m.target = target if active else [2]f32{}
}

@(private)
curve_weight :: #force_inline proc "contextless" (m: ^Mix_Preview, pos: int) -> f32 {
	dest := f32(1) if m.returning else f32(0)
	if pos >= m.total {return dest}
	return m.weight_start + (dest - m.weight_start) * (f32(pos) / f32(m.total))
}
