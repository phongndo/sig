package main

import "../../src/model"
import "core:math"
import "core:testing"

@(test)
time_window_across_changes :: proc(t: ^testing.T) {
	clock := model.Clock {
		120000,
		{{tick = 960, tempo_milli = 60000}, {tick = 1920, tempo_milli = 240000}},
	}
	if !testing.expect(t, model.index_tempos(clock)) {return}
	for pair in ([][2]f64{{-1, -25}, {0, 0}, {0.5, 12.5}, {959.5, 23987.5}, {960, 24000}, {960.5, 24025}, {1920, 72000}, {1920.25, 72003.125}, {2880, 84000}}) {
		testing.expect_value(t, time_frame(clock, pair[0]), pair[1])
		testing.expect_value(t, frame_time(clock, pair[1]), pair[0])
	}
	view := Time_Window{960, 960}
	testing.expect_value(t, window_head(view, 23999, clock, 800), -1)
	testing.expect_value(t, window_head(view, 24000, clock, 800), 0)
	testing.expect_value(t, window_head(view, 48000, clock, 800), 400)
	testing.expect_value(t, window_head(view, 71999, clock, 800), 799)
	testing.expect_value(t, window_head(view, 72000, clock, 800), 800)
}

@(test)
mapped_scrub_has_no_pixel_jump :: proc(t: ^testing.T) {
	clock := model.Clock {
		107531,
		{
			{tick = 751, tempo_milli = 210007},
			{tick = 752, tempo_milli = 400000},
			{tick = 2341, tempo_milli = 20241},
			{tick = 999999875, tempo_milli = 318721},
		},
	}
	if !testing.expect(t, model.index_tempos(clock)) {return}
	for view in ([]Time_Window{{0, 3840}, {228.375, 3077.25}, {700.25, 783.5}, {999998000, 2000}}) {
		for width in ([3]int{396, 1073, 3437}) {
			last := -1
			for x in 0 ..< width {
				tick := time_at(view, x, width)
				frame := sample_at_tick(clock, tick)
				testing.expect(t, frame > last)
				testing.expect_value(t, window_head(view, frame, clock, width), x)
				testing.expect(
					t,
					math.abs(frame_time(clock, time_frame(clock, tick)) - tick) < 1e-5,
				)
				last = frame
			}
		}
	}
}
