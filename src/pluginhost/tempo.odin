package pluginhost

import "../model"

// The instrument worker owns this indexed clock. No references into the
// command page or the editor's current project survive initialization.
Song_Clock :: model.Clock
Song_Meter :: model.Meter_Map

instrument_clock :: proc(base: int, changes: [][2]u32) -> (Song_Clock, bool) {
	c := model.Clock {
		base_milli = base,
	}
	if len(changes) > 0 {
		if len(changes) > model.MAX_TEMPO_POINTS {return {}, false}
		c.points = make([]model.Tempo_Point, len(changes))
		for pair, i in changes {
			c.points[i] = {
				tick        = int(pair[0]),
				tempo_milli = int(pair[1]),
			}
		}
	}
	return c, model.index_tempos(c)
}

instrument_meters :: proc(base: [2]int, changes: [][2]u32) -> (Song_Meter, bool) {
	grid := Song_Meter {
		base = {base[0], base[1]},
	}
	if len(changes) > model.MAX_METER_POINTS || !model.valid_meter(grid.base) {return {}, false}
	if len(changes) == 0 {return grid, true}
	grid.points = make([]model.Meter_Point, len(changes))
	for pair, i in changes {
		grid.points[i] = {
			tick        = int(pair[0]),
			numerator   = int(pair[1] >> 16),
			denominator = int(pair[1] & 0xffff),
		}
	}
	return grid, model.index_meters(grid)
}

// One clock context per native call. A mixed-meter bar can end early,
// even a tick after it starts. Leave boundary events for the next call.
tempo_span :: proc(c: Song_Clock, frame, rate, limit: int, grid: Song_Meter = {}) -> int {
	n := limit
	if len(c.points) > 0 {
		next := model.tempo_index_at_frame(c, frame, rate) + 1
		if next < len(c.points) {n = min(n, model.frame(c.points[next].tick, c, rate) - frame)}
	}
	if len(grid.points) > 0 {
		bar := model.bar_at(grid, model.tick_at_frame(frame, c, rate))
		if bar.end <= model.MAX_TICK {n = min(n, model.frame(bar.end, c, rate) - frame)}
	}
	return n
}

// Read the exact tick at a rounded boundary, including a change on a bar
// line. Between ticks use the fraction of their actual frame interval.
// Beyond the last legal tick let ringing effects use the final tempo.
@(private)
mapped_time :: proc(c: model.Clock, frame, rate: int) -> (beat, bpm: f64, tick: int) {
	tick = model.tick_at_frame(frame, c, rate)
	tempo := model.tempo_at(c, tick)
	start := model.frame(tick, c, rate)
	beat, bpm = f64(tick) / model.PPQ, f64(tempo) / 1000
	if frame > start {
		if tick == model.MAX_TICK {
			beat += f64(frame - start) * f64(tempo) / (60000 * f64(rate))
		} else {
			width := model.frame(tick + 1, c, rate) - start
			beat += f64(frame - start) / f64(width * model.PPQ)
		}
	}
	return
}
