package main

import s "vendor:sdl3"

// Redistribute part of the previous Metal drawable wait. Waiting for events
// instead lets the same frame include newer packets. Do not hold a drawable
// across an event pump (a resize can invalidate its size).
Frame_Pace :: struct {
	period, shift, deadline: i64,
	packets:                 [4]u64,
	precise, gather:         bool,
}

Frame_Input :: enum {
	Other,
	Wheel,
	Precise,
	Discarded,
}

// Only accepted scroll packets contribute to the Metal pacing window.
// A discarded tail must neither start a redraw nor erase one requested
// by a key, button, edit or running transport. Keep the decision identical
// for an event-driven frame without Metal pacing.
pace_event :: proc(p: ^Frame_Pace, redraw: ^bool, input: Frame_Input, timestamp: u64) -> bool {
	if input != .Discarded {redraw^ = true}
	scrolling := input == .Precise || input == .Wheel
	if p != nil {
		if scrolling {pace_packet(p, timestamp, input == .Precise)} else {p^ = {}}
	}
	return scrolling
}

pace_wait :: proc(p: Frame_Pace, now: i64) -> i32 {
	return i32(clamp((p.deadline - now) / 1_000_000, 0, 16))
}

// A short wait requested by another job (e.g. a pending editor write)
// takes precedence. A fresh key, button or window event always wakes SDL.
// The optional benchmark counter includes SDL dispatch time inside the wait.
pace_poll :: proc(event: ^s.Event, pace: Frame_Pace, wait: i32, elapsed: ^i64 = nil) -> bool {
	if s.PollEvent(event) {return true}
	if !pace.gather || pace.shift <= 0 || wait <= 1 {return false}
	start := i64(s.GetTicksNS())
	left := pace_wait(pace, start)
	if left <= 0 {return false}
	ok := s.WaitEventTimeout(event, left)
	if elapsed != nil {elapsed^ += i64(s.GetTicksNS()) - start}
	return ok
}

pace_display :: proc(p: ^Frame_Pace, window: ^s.Window) {
	if s.GetWindowFlags(window) & {.OCCLUDED, .HIDDEN, .MINIMIZED} != {} {p^ = {}; return}
	if p.period != 0 {return}
	mode := s.GetCurrentDisplayMode(s.GetDisplayForWindow(window))
	if mode != nil && mode.refresh_rate >= 1 {p.period = i64(1e9 / f64(mode.refresh_rate))}
}

// SDL and private AppKit events can have different time origins.
// Compare gaps only within one stream. Deadlines use SDL's clock.
pace_packet :: proc(p: ^Frame_Pace, timestamp: u64, precise := false) {
	if p.precise != precise || timestamp < p.packets[3] {
		p^ = {
			period  = p.period,
			precise = precise,
		}
	}
	p.packets = {p.packets[1], p.packets[2], p.packets[3], timestamp}
}

// Three intervals below 80% of a period on average indicate that
// multiple packets may arrive in one frame.
pace_dense :: proc(p: Frame_Pace) -> bool {return pace_within(p, 12)}

@(private)
pace_within :: proc(p: Frame_Pace, fifths: i64) -> bool {
	if p.packets[0] == 0 || p.packets[3] <= p.packets[0] || p.period <= 0 {return false}
	return p.packets[3] - p.packets[0] < u64(p.period * fifths + 4) / 5
}

pace_present :: proc(p: ^Frame_Pace, start, submit, end: i64) {
	period := p.period
	p.gather = pace_dense(p^)
	// When input and display nearly match, the next sample can land
	// just after the event pump. Trade measured drawable stall for a
	// short wait for that first sample. Draw as soon as anything arrives.
	matched := p.precise && pace_within(p^, 18)
	if period <= 0 || end - start > 2 * period || !p.gather && !matched {
		p.shift, p.deadline = 0, 0
		return
	}
	// Leave time to render and back off on a late frame.
	stall := end - submit
	reserve := min(2_000_000, period / 4)
	limit := period / 3 if p.gather else min(period / 2, 4_500_000)
	p.shift = clamp(p.shift + stall - reserve - max(0, end - start - period), 0, limit)
	p.deadline = end + p.shift
}
