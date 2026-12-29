package main

import s "vendor:sdl3"

// Redistribute part of the previous Metal drawable wait. Waiting for events
// instead lets the same frame include newer packets. Do not hold a drawable
// across an event pump (a resize can invalidate its size).
Frame_Pace :: struct {
	period, shift, deadline: i64,
	packets:                 [4]u64,
}

pace_wait :: proc(p: Frame_Pace, now: i64) -> i32 {
	return i32(clamp((p.deadline - now) / 1_000_000, 0, 16))
}

// A short wait requested by another job (e.g. a pending editor write)
// takes precedence. A fresh key, button or window event always wakes SDL.
pace_poll :: proc(event: ^s.Event, pace: Frame_Pace, wait: i32) -> bool {
	if s.PollEvent(event) {return true}
	if pace.shift <= 0 || wait <= 1 {return false}
	left := pace_wait(pace, i64(s.GetTicksNS()))
	return left > 0 && s.WaitEventTimeout(event, left)
}

pace_display :: proc(p: ^Frame_Pace, window: ^s.Window) {
	if s.GetWindowFlags(window) & {.OCCLUDED, .HIDDEN, .MINIMIZED} != {} {p^ = {}; return}
	if p.period != 0 {return}
	mode := s.GetCurrentDisplayMode(s.GetDisplayForWindow(window))
	if mode != nil && mode.refresh_rate >= 1 {p.period = i64(1e9 / f64(mode.refresh_rate))}
}

// A single detent, equal-rate trackpad, and a stream slower than the
// screen need no gathering time. Use a short rolling window so a single
// burst from the event pump doesn't delay the next input after a pause.
pace_packet :: proc(p: ^Frame_Pace, timestamp: u64) {
	// SDL and private AppKit events may have different time origins.
	if timestamp < p.packets[3] {p.packets = {}}
	p.packets = {p.packets[1], p.packets[2], p.packets[3], timestamp}
}

pace_dense :: proc(p: Frame_Pace) -> bool {
	if p.packets[0] == 0 || p.packets[3] <= p.packets[0] || p.period <= 0 {return false}
	// Multiply the bounded refresh period instead of a potentially huge gap.
	return p.packets[3] - p.packets[0] < u64(p.period * 12 + 4) / 5
}

pace_present :: proc(p: ^Frame_Pace, start, submit, end: i64) {
	period := p.period
	if period <= 0 || end - start > 2 * period || !pace_dense(p^) {
		p.shift, p.deadline = 0, 0
		return
	}
	// Leave time to render and back off on a late frame. Limit the shift
	// to a third of a refresh, even when the display slows or sleeps.
	stall := end - submit
	reserve := min(2_000_000, period / 4)
	p.shift = clamp(p.shift + stall - reserve - max(0, end - start - period), 0, period / 3)
	p.deadline = end + p.shift
}
