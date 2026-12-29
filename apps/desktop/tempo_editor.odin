package main

import "../../src/api"
import "../../src/model"
import "core:fmt"
import s "vendor:sdl3"

// The transport keeps playing. The position under edit does not follow it.
// No reference to a session arena survives a revision change.
Tempo_Edit :: struct {
	open:                  bool,
	revision, tick, milli: int,
	input:                 [7]u8,
	n:                     int,
	typing:                bool,
	taps:                  [5]u64,
	count:                 int,
}

Tempo_Op :: enum {
	Idle,
	Outside,
	Marker,
	Previous,
	Next,
	Playhead,
	Decrease,
	Increase,
	Field,
	Tap,
	Remove,
	Apply,
}

@(private)
tempo_start :: proc(clock: model.Clock, tick: int) -> int {
	i := model.tempo_index(clock, tick)
	return clock.points[i].tick if i >= 0 else 0
}

active_tempo :: proc(e: ^Editor) -> model.Tempo_Point {
	p := e.current.project
	i := model.tempo_index(model.clock(p), e.tick)
	if i < 0 {return {tempo_milli = p.tempo_milli}}
	return p.tempo_points[i]
}

tempo_display :: proc(e: ^Editor) -> int {
	if e.drag.action.op == .Tempo {return e.drag.value}
	return active_tempo(e).tempo_milli
}

@(private)
tempo_drop_free :: proc(e: ^Editor, d: ^Drag) -> bool {
	return(
		d.value > 0 &&
		d.value < model.MAX_TICK &&
		(d.initial == d.value || tempo_start(model.clock(e.current.project), d.value) != d.value) \
	)
}

tempo_drop :: proc(e: ^Editor, d: ^Drag) {
	if e.current == nil || e.current.revision != d.row || record_busy(e) || e.swap.active {
		notice(e, "Project changed. Grab the tempo marker again.", true)
		return
	}
	if !d.moved {tempo_open(e, d.initial); return}
	if d.initial == d.value {return}
	if !tempo_drop_free(e, d) {
		notice(e, "Choose a free tick after the song start", true)
		return
	}
	if edit_busy(e) {notice(e, "Save pending. Grab the tempo marker again.", true); return}
	clock := model.clock(e.current.project)
	if tempo_start(clock, d.initial) != d.initial {return}
	// Atomic remove and set. An occupied destination must never silently
	// replace another change, even if both contain the same value.
	edit(
		e,
		fmt.tprint(
			tempo_remove_command(d.initial),
			",",
			tempo_command(d.value, model.tempo_at(clock, d.initial)),
			sep = "",
		),
	)
}

tempo_motion :: proc(d: ^Drag, y: int) {
	d.value = clamp(d.initial + (d.y - y) / 2 * d.col, 20_000, 400_000)
}

// Wheel actions use whole BPM (delta). Fine drags can add a milli-BPM
// remainder (col). Row zero follows the display. Captured gestures use
// tick + 1 for their anchor, including the base.
tempo_adjust :: proc(e: ^Editor, a: Action) {
	if record_busy(e) || e.swap.active {return}
	point := active_tempo(e)
	if a.row != 0 {
		clock := model.clock(e.current.project)
		point.tick = a.row - 1
		if point.tick < 0 || tempo_start(clock, point.tick) != point.tick {return}
		point.tempo_milli = model.tempo_at(clock, point.tick)
	}
	value := clamp(point.tempo_milli + a.delta * 1000 + a.col, 20_000, 400_000)
	if value != point.tempo_milli {edit(e, tempo_command(point.tick, value))}
}

@(private)
tempo_command :: proc(tick, milli: int) -> string {
	if tick == 0 {
		return encode(struct {
			op:          string,
			tempo_milli: int,
		}{"project.tempo", milli})
	} else {
		return encode(struct {
			op:                string,
			tick, tempo_milli: int,
		}{"tempo.set", tick, milli})
	}
}

@(private)
tempo_remove_command :: proc(tick: int) -> string {
	return encode(struct {
		op:   string,
		tick: int,
	}{"tempo.remove", tick})
}

tempo_open :: proc(e: ^Editor, tick: int) {
	if e.current == nil || e.swap.active || record_busy(e) {return}
	if tick < 0 || tick >= model.MAX_TICK {
		notice(e, "Choose a time inside the timeline", true)
		return
	}
	end_typing(e)
	e.roll.menu = .Closed
	e.tempo = {
		open     = true,
		revision = e.current.revision,
		tick     = tick,
		milli    = model.tempo_at(model.clock(e.current.project), tick),
	}
}

@(private)
tempo_move :: proc(e: ^Editor, next: bool) {
	st := &e.tempo
	c := model.clock(e.current.project)
	if next {
		i := model.tempo_index(c, st.tick) + 1
		if i < len(c.points) {tempo_open(e, c.points[i].tick)}
	} else if st.tick > 0 {
		tempo_open(e, tempo_start(c, st.tick - 1))
	}
}

@(private)
tempo_accept :: proc(e: ^Editor, remove: bool) {
	st := e.tempo
	if !st.open {return}
	if e.current == nil || st.revision != e.current.revision || e.swap.active || record_busy(e) {
		e.tempo = {}
		notice(e, "Project changed. Reopen the tempo map to try again.", true)
		return
	}
	if edit_busy(e) {notice(e, "A save is pending. Try again in a moment.", true); return}
	clock := model.clock(e.current.project)
	exists := tempo_start(clock, st.tick) == st.tick
	if remove {
		if !exists || st.tick == 0 {return}
		e.tempo = {}
		edit(e, tempo_remove_command(st.tick))
		return
	}
	if !model.valid_tempo(st.milli) {return}
	e.tempo = {}
	if !exists ||
	   st.milli != model.tempo_at(clock, st.tick) {edit(e, tempo_command(st.tick, st.milli))}
}

@(private)
tempo_increment :: proc(e: ^Editor, amount: int) {
	st := &e.tempo
	if !model.valid_tempo(
		st.milli,
	) {st.milli = model.tempo_at(model.clock(e.current.project), st.tick)}
	st.milli = clamp(st.milli + amount, 20_000, 400_000)
	st.typing = false
	st.n, st.count = 0, 0
}

// Keep the last four inter-beat intervals. Use the hardware event's
// monotonic nanoseconds, including when a late frame drains several taps.
@(private)
tempo_tap :: proc(st: ^Tempo_Edit, when_ns: u64) {
	now := when_ns if when_ns != 0 else s.GetTicksNS()
	if st.count > 0 {
		last := st.taps[st.count - 1]
		if now <= last || now - last < 150_000_000 {return}
		if now - last > 3_000_000_000 {st.count = 0}
	}
	if st.count == len(st.taps) {
		copy(st.taps[:], st.taps[1:])
		st.count -= 1
	}
	st.taps[st.count] = now
	st.count += 1
	if st.count == 1 {return}
	st.typing, st.n = false, 0
	elapsed := now - st.taps[0]
	st.milli = int((u64(st.count - 1) * 60_000_000_000_000 + elapsed / 2) / elapsed)
}

tempo_press :: proc(e: ^Editor, a: Action, right: bool, stamp: u64 = 0) {
	if right || a.op != .TempoMap {e.tempo = {}; return}
	switch Tempo_Op(a.row) {
	case .Marker, .Idle:
	case .Outside:
		e.tempo = {}
	case .Previous, .Next:
		tempo_move(e, Tempo_Op(a.row) == .Next)
	case .Playhead:
		tempo_open(e, e.tick)
	case .Decrease, .Increase:
		tempo_increment(e, 1000 if Tempo_Op(a.row) == .Increase else -1000)
	case .Field:
		e.tempo.n = 0
		e.tempo.typing = false
		if !model.valid_tempo(e.tempo.milli) {
			e.tempo.milli = model.tempo_at(model.clock(e.current.project), e.tempo.tick)
		}
	case .Tap:
		tempo_tap(&e.tempo, stamp)
	case .Remove:
		tempo_accept(e, true)
	case .Apply:
		tempo_accept(e, false)
	}
}

tempo_key :: proc(e: ^Editor, event: s.KeyboardEvent) {
	st := &e.tempo
	if !st.open {return}
	primary := event.mod & (s.KMOD_CTRL | s.KMOD_GUI) != {}
	if primary {
		if !event.repeat &&
		   (event.key == s.K_BACKSPACE || event.key == s.K_DELETE) {tempo_accept(e, true)}
		return
	}
	digit := keyboard_digit(event.key)
	decimal := event.key == s.K_PERIOD || event.key == s.K_COMMA || event.key == s.K_KP_PERIOD
	if digit >= 0 || decimal || event.key == s.K_BACKSPACE || event.key == s.K_DELETE {
		if event.repeat && (digit >= 0 || decimal) {return}
		st.count = 0
		if !st.typing {st.typing = true; st.n = 0}
		if digit < 0 && !decimal {
			st.n = max(0, st.n - 1)
		} else {
			if st.n == len(st.input) {return}
			if decimal {
				for c in st.input[:st.n] {if c == '.' {return}}
				st.input[st.n] = '.'
			} else {
				st.input[st.n] = u8('0' + digit)
			}
			st.n += 1
		}
		st.milli = api.parse_tempo_milli(string(st.input[:st.n]))
		return
	}
	switch event.key {
	case s.K_ESCAPE:
		st^ = {}
	case s.K_RETURN, s.K_KP_ENTER:
		if !event.repeat {tempo_accept(e, false)}
	case s.K_SPACE:
		if !event.repeat {dispatch(e, {op = .Play})}
	case s.K_T:
		if !event.repeat {tempo_tap(st, event.timestamp)}
	case s.K_HOME:
		tempo_open(e, 0)
	case s.K_END:
		tempo_open(e, e.tick)
	case s.K_LEFT, s.K_RIGHT:
		tempo_move(e, event.key == s.K_RIGHT)
	case s.K_UP, s.K_DOWN:
		step := 100 if event.mod & s.KMOD_SHIFT != {} else 1000
		tempo_increment(e, step if event.key == s.K_UP else -step)
	}
}
