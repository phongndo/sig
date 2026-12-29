// The drag owner and the navigation owner never share a gesture. Neither
// wheel nor pinch writes the transport, changes focus or starts an edit.
package main

import "../../src/audio"
import "../../src/model"
import ws "../../src/workspace"
import "core:math"
import "core:sync"
import s "vendor:sdl3"

Time_Window :: struct {
	first, span: f64, // project ticks, retaining sub-tick motion until projection
}

Navigation :: struct {
	wave:            Wave_View,
	wave_horizontal: bool,
	timeline, piano: Time_Window,
	pending:         Time_Motion,
	tracks, keys:    Row_Axis,
	pinching:        bool,
	target:          ws.Panel,
	anchor:          f64,
	hold_follow:     u64,
	step_motion:     List_Scroll,
	step_sound:      int,
}

// Wheel and pinch packets can share an event pump with a press. Keep
// the original projections until draw consumes them. A zero span is a
// real state (the editor still follows whole bars or pages).
Time_Motion :: struct {
	wave:                      Time_Window,
	timeline, piano:           Time_Window,
	start, bars, page, column: int,
	changed:                   bit_set[ws.Panel],
}

@(private)
gesture_time :: proc(e: ^Editor, p: ws.Panel, anchor, scale, pan: f64) {
	m := &e.nav.pending
	if p not_in m.changed {
		if p == .Sequencer {m.wave = wave_window(e, selected_audio(e))} else if p == .Arrangement {
			m.timeline, m.start, m.bars = e.nav.timeline, e.start, e.bars
		} else {
			m.piano, m.page, m.column = e.nav.piano, e.grid.page, e.grid.column
		}
		m.changed += {p}
	}
	navigate_time(e, p, anchor, scale, pan)
}

// Restore the displayed grid, including the step hit index if panning
// crossed into another piano page. A short last page can clamp the cursor.
restore_time :: proc(e: ^Editor, p: ws.Panel) {
	m := &e.nav.pending
	if p not_in m.changed {return}
	m.changed -= {p}
	if p == .Sequencer {e.nav.wave.window = m.wave} else if p == .Arrangement {
		e.nav.timeline, e.start, e.bars = m.timeline, m.start, m.bars
	} else {
		e.nav.piano, e.grid.column = m.piano, m.column
		if e.grid.page != m.page {
			e.grid.page = m.page
			reindex(&e.grid, e.current.project)
		}
	}
}

timeline_window :: proc(e: ^Editor) -> Time_Window {
	if e.nav.timeline.span > 0 {return e.nav.timeline}
	bars := e.bars if e.bars > 0 else 8
	m := arrangement_meters(e)
	if len(m.points) == 0 {
		bar := model.bar_ticks(m.base)
		return {f64(e.start * bar), f64(bars * bar)}
	}
	first := model.bar_number(m, e.start + 1).start
	end := model.bar_number(m, e.start + bars + 1)
	last := end.start if end.number > 0 else model.MAX_TICK
	span := max(STEP, last - first)
	return {f64(min(first, model.MAX_TICK - span)), f64(span)}
}

// Panning or pinching across a time change must not change the zoom floor.
// Every written signature is at least a sixteenth long.
timeline_minimum :: proc(e: ^Editor) -> f64 {
	m := arrangement_meters(e)
	return STEP if len(m.points) > 0 else f64(model.bar_ticks(m.base))
}

// Small projects have room for writing beyond the end. Long projects can
// always fit from tick zero through the end of their last clip.
timeline_limit :: proc(e: ^Editor) -> f64 {
	m := arrangement_meters(e)
	bar := model.MAX_BAR_STEPS * STEP if len(m.points) > 0 else model.bar_ticks(m.base)
	return f64(max(64 * bar, e.arranged_ticks))
}

initial_timeline :: proc(e: ^Editor) {
	p := e.current.project
	recording :=
		audio.full_recording(e.current.plan) ||
		p != nil && len(p.tracks) == 1 && len(p.clips) > 0 && len(p.audio_clips) == len(p.clips)
	// Remember the kind of project we opened. A mute, solo or source
	// reload can change the audio plan and must not resize the track.
	e.recording_view = recording
	sync.atomic_store(&e.rt.once, recording)
	if recording {set_timeline(e, {0, f64(e.arranged_ticks)})}
}

recording_lane :: proc(e: ^Editor) -> bool {
	p := e.current.project
	return(
		e.recording_view &&
		len(p.tracks) == 1 &&
		(len(p.clips) == 1 || len(p.clips) > 1 && len(p.audio_clips) == len(p.clips)) \
	)
}

// Keep loop boundaries and playback independent of the viewport. A short
// selection is centered inside a one-bar view where the time domain permits.
fit_timeline :: proc(e: ^Editor, selection_only: bool) -> bool {
	target := Section{0, e.arranged_ticks}
	if selection_only {
		target = selection(&e.rt)
		if target.last == 0 {
			if e.grid.clip == nil || e.grid.pattern == nil {return false}
			start := e.grid.clip.tick
			target = {
				start,
				start + model.clip_length(e.current.project, e.grid.clip^, e.grid.pattern.length),
			}
		}
	}
	if target.last <= target.first {return false}
	length := f64(target.last - target.first)
	b := arrangement_bar(e, target.first)
	span := max(f64(b.end - b.start), length)
	first := f64(target.first) - (span - length) * 0.5
	set_timeline(e, {first, span})
	e.nav.hold_follow = s.GetTicks() + 550
	return true
}

// Space labels by powers of two, anchored to the first bar of each meter run.
ruler_density :: proc(view: Time_Window, width: int, bar := model.BAR) -> (minor, major: int) {
	span := clamp(view.span, 1, model.MAX_TICK)
	pixels := f64(max(width, 1) * bar) / span
	minor = 1
	for f64(minor) * pixels < 10 {minor *= 2}
	major = minor
	label_width := 54 if view.first + view.span >= f64(9999 * bar) else 36
	for f64(major) * pixels < f64(label_width) {major *= 2}
	return
}

roll_window :: proc(e: ^Editor) -> Time_Window {
	if e.nav.piano.span > 0 {return e.nav.piano}
	bars := min(1 << uint(e.roll.zoom), max(1, pages(&e.grid)))
	return {f64(page_tick(&e.grid)), f64(bars * bar_ticks(e))}
}

// Intersect integral onsets with the half-open time window.
visible_ticks :: proc(view: Time_Window) -> (first, last: int) {
	return int(math.ceil(view.first)), int(math.ceil(view.first + view.span))
}

time_x :: proc(view: Time_Window, tick, width: int) -> int {
	return int(math.floor((f64(tick) - view.first) * f64(width) / view.span))
}

time_at :: proc(view: Time_Window, x, width: int) -> f64 {
	return view.first + view.span * f64(clamp(x, 0, width)) / f64(max(1, width))
}

zoomed :: proc(
	view: Time_Window,
	anchor, scale, pan, minimum, maximum, extent: f64,
) -> Time_Window {
	span := stable_tick(clamp(view.span / scale, minimum, maximum))
	first := view.first + anchor * (view.span - span) + pan * span
	return {stable_tick(clamp(first, 0, extent - span)), span}
}

// An inverse pair of wheel deltas can leave a tiny positive error that
// excludes the leftmost onset. Normalize far below one audio sample.
@(private)
stable_tick :: proc(value: f64) -> f64 {
	tick := math.round(value)
	return tick if abs(tick - value) < 0.000001 else value
}

set_timeline :: proc(
	e: ^Editor,
	view: Time_Window,
	anchor: f64 = 0,
	scale: f64 = 1,
	pan: f64 = 0,
) {
	v := zoomed(view, anchor, scale, pan, timeline_minimum(e), timeline_limit(e), model.MAX_TICK)
	e.nav.timeline = v
	// Preserve whole-bar navigation and watch handoff for legacy callers.
	m := arrangement_meters(e)
	if len(m.points) == 0 {
		bar := model.bar_ticks(m.base)
		e.start = int(v.first) / bar
		e.bars = int(math.ceil(v.span / f64(bar)))
		return
	}
	e.start = model.bar_at(m, int(v.first)).number - 1
	last := int(math.ceil(v.first + v.span)) - 1
	e.bars = max(1, model.bar_at(m, last).number - e.start)
}

timeline_to :: proc(e: ^Editor, tick: int) {
	view := timeline_window(e)
	view.first = f64(tick)
	set_timeline(e, view)
}

// A partial page remains aligned with its bar. Zooming into a short
// pattern must not let the visible window slide entirely past its end.
last_roll_origin :: proc(e: ^Editor, span: f64) -> f64 {
	g := &e.grid
	if g.pattern == nil {return 0}
	bar := bar_ticks(e)
	end := pages(g) * bar
	return max(0, min(f64(end) - span, max(f64(end - bar), f64(g.pattern.length) - span)))
}

set_roll_window :: proc(
	e: ^Editor,
	view: Time_Window,
	anchor: f64 = 0,
	scale: f64 = 1,
	pan: f64 = 0,
) {
	g := &e.grid
	bar := bar_ticks(e)
	extent := f64(max(1, pages(g)) * bar)
	e.nav.piano = zoomed(
		view,
		anchor,
		scale,
		pan,
		f64(min(model.PPQ, beat_ticks(e))),
		min(f64(4 * bar), extent),
		extent,
	)
	e.nav.piano.first = min(e.nav.piano.first, last_roll_origin(e, e.nav.piano.span))
	page := int(e.nav.piano.first) / bar
	if page != g.page {g.page = page; reindex(g, e.current.project)}
}

follow_timeline :: proc(e: ^Editor, bar: int) {
	if e.nav.pinching || s.GetTicks() < e.nav.hold_follow {return}
	if e.nav.timeline.span == 0 {
		if bar < e.start || bar >= e.start + e.bars {e.start = bar / e.bars * e.bars}
		return
	}
	v := timeline_window(e)
	// One-shot tails can pass the last tick between two display refreshes.
	// A fitted overview must stay still until playback actually wraps.
	if e.arranged_ticks > 0 &&
	   e.tick >= e.arranged_ticks &&
	   v.first + v.span >= f64(e.arranged_ticks) {return}
	if f64(e.tick) < v.first || f64(e.tick) >= v.first + v.span {
		timeline_reveal(e, e.tick)
	}
}

navigation_cancel :: proc(e: ^Editor) {
	stop_rows(e)
	e.nav.pinching = false
}

@(private)
navigation_blocked :: proc(c: ^Canvas, e: ^Editor) -> bool {
	return c.pressed || e.drag.action.op != .None || e.rename.active || e.current == nil
}

@(private)
navigation_overlay :: proc(e: ^Editor) -> bool {
	return(
		e.starter.active ||
		e.settings.active ||
		e.plugin.active ||
		e.menu ||
		picker_open(e) ||
		e.palette.active ||
		e.space.colors.active ||
		e.space.menu ||
		e.roll.menu != .Closed \
	)
}

@(private)
navigation_target :: proc(c: ^Canvas, e: ^Editor) -> (ws.Panel, int, int, bool) {
	if navigation_overlay(e) {return {}, 0, 0, false}
	l := &e.space.geometry
	i, ok := ws.group_at(l, c.mx, c.my)
	if !ok {return {}, 0, 0, false}
	group := &l.groups[i]
	r, p := group.rect, group.active
	width := r.w - GUTTER - PAD
	if width <= 0 || c.my < r.y + TABS {return {}, 0, 0, false}
	if p == .Sequencer && wave_active(e) {
		width = r.w - WAVE_LEFT - WAVE_RIGHT
		return p, clamp(c.mx - r.x - WAVE_LEFT, 0, width), width, true
	}
	if p != .Arrangement && (p != .Roll || e.grid.pattern == nil) {return {}, 0, 0, false}
	return p, clamp(c.mx - r.x - GUTTER, 0, width), width, true
}

@(private)
navigate_time :: proc(e: ^Editor, p: ws.Panel, anchor, scale, pan: f64) {
	if p == .Sequencer {wave_navigate(e, anchor, scale, pan); return}
	if p == .Arrangement {
		set_timeline(e, timeline_window(e), anchor, scale, pan)
		e.nav.hold_follow = s.GetTicks() + 550
	} else if p == .Roll && e.grid.pattern != nil {
		set_roll_window(e, roll_window(e), anchor, scale, pan)
	}
}

Wheel_Phase :: enum {
	Wheel,
	Contact,
	Momentum,
}

list_wheel :: proc(c: ^Canvas, v: ^List_Scroll, dy: f64, step, limit: int, now: u64) -> bool {
	g := &c.wheel
	if !wheel_claim(g, uintptr(v)) {return false}
	scroll_wheel(
		v,
		dy,
		step,
		limit,
		now,
		g.phase != .Wheel,
		g.device,
		fine_burst = wheel_fine(g, now),
		glide = g.glide,
		age_ms = g.age_ms,
	)
	return true
}

// Accepted means the packet passed the gesture gate. Even a stationary
// begin can stop motion. A discarded tail must not request another frame.
navigation_wheel :: proc(
	c: ^Canvas,
	e: ^Editor,
	event: s.MouseWheelEvent,
	flags: s.Keymod,
	phase := Wheel_Phase.Wheel,
) -> (
	accepted: bool,
) {
	if navigation_blocked(c, e) || e.nav.pinching || e.roll.menu != .Closed {
		c.wheel = {}
		return
	}
	dx, dy := f64(event.x), f64(event.y)
	if math.is_nan(dx) || math.is_nan(dy) || math.is_inf(dx) || math.is_inf(dy) {return}
	received := s.GetTicksNS()
	now := received / 1_000_000
	// Remember who owned the coast before the next touch clears its anchor.
	interrupted := c.wheel.owner if c.wheel.phase == .Momentum else 0
	if !wheel_begin(c, event, phase, flags, now) {return}
	accepted = true
	g := &c.wheel
	g.glide = e.settings.current.wheel_glide
	// SDL wheel timestamps use the same clock as GetTicksNS. Private
	// AppKit timestamps are boot-relative and never compared with it.
	g.age_ms = 0
	if phase == .Wheel && event.timestamp > 0 && event.timestamp < received {
		g.age_ms = f64(received - event.timestamp) / 1e6
	}
	mod := flags
	mx, my := c.mx, c.my
	defer {c.mx, c.my = mx, my}
	if phase != .Wheel {c.mx, c.my, mod = g.x, g.y, g.mod}
	if phase == .Contact && event.integer_y == SCROLL_BEGAN && (dy == 0 || interrupted != 0) {
		grip_wheel(c, e, mod, interrupted)
		if dx == 0 && dy == 0 {return}
	}
	if e.swap.active {
		// The sound picker remains available during A/B. Its scroll must
		// never change the current comparison, loop, or play position.
		browser_scroll(c, e, dy, now)
		return
	}
	if e.palette.active {
		if dy != 0 {palette_wheel_count(e, &e.palette)}
		palette_wheel(c, &e.palette, dy, now)
		return
	}
	p, x, w, ok := navigation_target(c, e)
	if !ok {
		if dy != 0 ||
		   dx != 0 &&
			   !navigation_overlay(e) &&
			   e.space.geometry.visible[.Mixer] &&
			   over(c, e.mix.bank_area) {
			panel_scroll(c, e, 1 if dy > 0 else -1, dy, dx)
		}
		return
	}
	n := &e.nav
	owner := &n.tracks if p == .Arrangement else &n.keys
	id := uintptr(owner)
	if p == .Sequencer {
		if dx == 0 && dy == 0 {return}
		// A diagonal fling must never reverse when its smaller axis overtakes.
		if g.owner == 0 {n.wave_horizontal = abs(dx) > abs(dy)}
		id = uintptr(&n.wave)
	}
	if !wheel_claim(g, id) {return false}
	if mod & (s.KMOD_CTRL | s.KMOD_GUI) != {} {
		if dy != 0 {gesture_time(e, p, f64(x) / f64(w), math.pow(2.0, clamp(dy, -24, 24) / 4), 0)}
		return
	}
	// Use SDL's precise signed values, including the OS natural-scroll
	// preference. A horizontal wheel already remapped by Shift wins.
	if mod & s.KMOD_SHIFT != {} {
		if dx == 0 {dx = -dy}
		dy = 0
	}
	pan_step := 48.0 if phase == .Wheel else 10.0
	if p == .Sequencer {
		xdelta := dx if n.wave_horizontal || mod & s.KMOD_SHIFT != {} else -dy
		if xdelta != 0 {gesture_time(e, p, 0, 1, pan_step * xdelta / f64(w))}
		return
	}
	if dx != 0 {gesture_time(e, p, 0, 1, pan_step * dx / f64(w))}
	wheel_rows(e, p, dy, now, phase != .Wheel, g.device, wheel_fine(g, now), g.age_ms)
	return
}

navigation_pinch :: proc(c: ^Canvas, e: ^Editor, event: s.PinchFingerEvent) {
	n := &e.nav
	if navigation_blocked(c, e) ||
	   e.swap.active ||
	   event.type == .PINCH_END {navigation_cancel(e); return}
	if event.type == .PINCH_BEGIN {
		navigation_cancel(e)
		p, x, w, ok := navigation_target(c, e)
		if !ok {return}
		n.target, n.anchor, n.pinching = p, f64(x) / f64(w), true
		return
	}
	if !n.pinching || event.type != .PINCH_UPDATE {return}
	if !e.space.geometry.visible[n.target] || navigation_overlay(e) {navigation_cancel(e); return}
	if event.scale > 0 && !math.is_inf(event.scale) {
		gesture_time(e, n.target, n.anchor, f64(event.scale), 0)
	}
}


// These two projections are for geometry. Keep all fractional pixels
// until the final draw or seek. Scheduling always uses integer model.frame.
@(private)
tempo_origin :: proc(point: model.Tempo_Point) -> f64 {
	return f64(point.elapsed) * (f64(RATE) / f64(1 << 64))
}

time_frame :: proc(tempo: model.Clock, tick: f64) -> f64 {
	i := model.tempo_index(tempo, int(tick))
	if i < 0 {return tick * (RATE * 60000) / f64(tempo.base_milli * model.PPQ)}
	point := tempo.points[i]
	return(
		tempo_origin(point) +
		(tick - f64(point.tick)) * (RATE * 60000) / f64(point.tempo_milli * model.PPQ) \
	)
}

frame_time :: proc(tempo: model.Clock, frame: f64) -> f64 {
	// A cursor may be on either side of the boundary within a single
	// sample. Search the continuous prefixes here, before rounding.
	lo, hi := 0, len(tempo.points)
	for lo < hi {
		mid := (lo + hi) / 2
		if tempo_origin(tempo.points[mid]) <= frame {lo = mid + 1} else {hi = mid}
	}
	if lo == 0 {return frame * f64(tempo.base_milli * model.PPQ) / (RATE * 60000)}
	point := tempo.points[lo - 1]
	return(
		f64(point.tick) +
		(frame - tempo_origin(point)) * f64(point.tempo_milli * model.PPQ) / (RATE * 60000) \
	)
}

@(private)
sample_at_tick :: proc(tempo: model.Clock, tick: f64) -> int {
	if tick <= 0 {return 0}
	if tick >= model.MAX_TICK {return model.frame(model.MAX_TICK, tempo, RATE)}
	if tick == f64(int(tick)) {return model.frame(int(tick), tempo, RATE)}
	return int(math.round(time_frame(tempo, tick)))
}

window_head :: proc(view: Time_Window, frame: int, tempo: $T, width: int) -> int {
	when T == model.Clock {
		if len(tempo.points) == 0 {return constant_head(view, frame, tempo.base_milli, width)}
		if width <= 0 || view.span <= 0 || frame < sample_at_tick(tempo, view.first) {return -1}
		if frame >= sample_at_tick(tempo, view.first + view.span) {return width}
		x := (frame_time(tempo, f64(frame)) - view.first) * f64(width) / view.span
		return clamp(int(math.round(x)), 0, width - 1)
	} else {
		return constant_head(view, frame, tempo, width)
	}
}

// Keep the original integer path for exact bar windows and
// sample-boundary rounding in projects with one tempo.
@(private)
constant_head :: proc(view: Time_Window, frame, tempo, width: int) -> int {
	if width <= 0 {return -1}
	if view.first == f64(int(view.first)) && view.span == f64(int(view.span)) {
		return playhead_x(frame, tempo, int(view.first), int(view.span), width)
	}
	rate := f64(tempo * model.PPQ) / (RATE * 60000)
	if frame < int(math.round(view.first / rate)) {return -1}
	if frame >= int(math.round((view.first + view.span) / rate)) {return width}
	return clamp(
		int(math.round((f64(frame) * rate - view.first) * f64(width) / view.span)),
		0,
		width - 1,
	)
}

time_delta :: proc(view: Time_Window, dx, width, step: int) -> int {
	return int(math.round(f64(dx) * view.span / f64(max(1, width) * step))) * step
}

// A zoomed window can be shorter than one bar after a signature change.
// Give long bars extra pages without continuously chasing manual scroll.
timeline_page :: proc(e: ^Editor, b: model.Bar, tick: int) -> int {
	span := int(e.nav.timeline.span)
	if span <= 0 || span >= b.end - b.start {return b.start}
	return b.start + (tick - b.start) / span * span
}

timeline_reveal :: proc(e: ^Editor, tick: int) {
	timeline_to(e, timeline_page(e, arrangement_bar(e, tick), tick))
}
