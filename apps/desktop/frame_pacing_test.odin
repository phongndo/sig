package main

import "core:testing"

@(test)
scroll_frame_deadline :: proc(t: ^testing.T) {
	for hz in ([5]int{60, 90, 120, 144, 240}) {
		period := i64(1_000_000_000 / hz)
		p := Frame_Pace {
			period = period,
		}
		// Ordinary SDL wheel events at the refresh rate never defer submission.
		for i in 0 ..< 8 {
			pace_packet(&p, u64(i + 1) * u64(period))
			pace_present(&p, i64(i) * period, i64(i) * period + 1, i64(i + 1) * period)
			testing.expect_value(t, p.shift, i64(0))
		}
		for i in 0 ..< 4 {pace_packet(&p, u64(period * i64(20 + i) / 2))}
		// The first input wakes immediately. A blocked submission lets the
		// next frame collect more packets, never past the same deadline.
		testing.expect_value(t, pace_wait(p, 0), i32(0))
		pace_present(&p, 0, 500_000, period)
		testing.expect_value(t, p.shift, period / 3)
		wait := pace_wait(p, period)
		testing.expect_value(t, wait, i32(period / 3_000_000))
		testing.expect_value(t, pace_wait(p, period + 1_000_000), wait - 1)
		testing.expect_value(t, pace_wait(p, p.deadline + 1), i32(0))
		// No drawable stalls, even on a heavily loaded renderer.
		for i in 1 ..= 6 {
			end := i64(i + 1) * period
			pace_present(&p, end - period, end - 100_000, end)
		}
		testing.expect_value(t, p.shift, i64(0))
		// A suspension or a slow frame must never build up timing debt.
		pace_present(&p, 0, 1, period)
		pace_present(&p, period, period + 1, 8 * period)
		testing.expect_value(t, p.shift, i64(0))
		testing.expect_value(t, p.deadline, i64(0))
		pace_packet(&p, u64(period * 200))
		testing.expect(t, !pace_dense(p))
	}
}

@(test)
scroll_first_packet_deadline :: proc(t: ^testing.T) {
	for hz in ([5]int{60, 90, 120, 144, 240}) {
		period := i64(1_000_000_000 / hz)
		p := Frame_Pace {
			period = period,
		}
		// AppKit's timestamp is unrelated to SDL's presentation clock.
		boot :: u64(1) << 63
		for i in 0 ..< 4 {
			pace_packet(&p, boot + u64(i) * u64(period), true)
			end := i64(i + 1) * period
			pace_present(&p, end - period, end - period + 500_000, end)
			if i < 3 {testing.expect_value(t, p.shift, i64(0))}
		}
		limit := min(period / 2, 4_500_000)
		testing.expect_value(t, p.shift, limit)
		testing.expect_value(t, p.deadline, period * 4 + limit)
		testing.expect(t, !p.gather) // Never wait again after the first event.
		for i in 4 ..< 8 {
			pace_packet(&p, boot + u64(i) * u64(period), true)
			end := i64(i + 1) * period
			pace_present(&p, end - period, end - 100_000, end)
		}
		testing.expect_value(t, p.shift, i64(0))
		// Slow precise input shouldn't hold frames. Dense input can batch.
		for i in 0 ..< 4 {pace_packet(&p, boot + u64(period) * u64(9 + i * 2), true)}
		pace_present(&p, 0, 1, period)
		testing.expect_value(t, p.shift, i64(0))
		for i in 0 ..< 4 {pace_packet(&p, boot + u64(period) * u64(32 + i) / 2, true)}
		pace_present(&p, 0, 1, period)
		testing.expect(t, p.gather && p.shift == period / 3)
		pace_packet(&p, 1)
		testing.expect(t, !p.gather && p.deadline == 0 && p.period == period)
		pace_packet(&p, boot, true)
		testing.expect_value(t, p.packets[2], u64(0))
		pace_packet(&p, boot - 1, true)
		testing.expect_value(t, p.packets[2], u64(0))
	}
}
