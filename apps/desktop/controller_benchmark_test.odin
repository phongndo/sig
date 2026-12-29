package main

import "../../src/model"
import ws "../../src/workspace"
import "core:fmt"
import vm "core:mem/virtual"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

// Exercise the complete editor drawing a full controller lane with a
// moving pointer. Synthetic screen data never reaches storage or audio.
benchmark_controller :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.temp_allocator = vm.arena_allocator(&scratch)
	source := e.grid.pattern
	test := source^
	test.expression = make([]model.Expression_Event, model.MAX_EXPRESSION_EVENTS)
	defer delete(test.expression)
	for &v, i in test.expression {
		v = {
			kind  = "bend",
			phase = "attack",
			tick  = (len(test.expression) - 1 - i) * test.length / len(test.expression),
			value = abs(i % 256 - 128) * 125,
		}
	}
	e.grid.pattern = &test
	defer e.grid.pattern = source
	e.grid.epoch += 1
	use_layout(e, ws.preset(.Studio))
	reveal_panel(e, .Roll)
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(c, 1440, 900, scale)) {return}
		for lane in ([2]Data_Lane{.Velocity, .Bend}) {
			e.roll.data.lane = lane
			draw(c, e)
			if lane == .Bend &&
			   !testing.expect_value(t, len(e.roll.data.points), len(test.expression)) {return}
			r := e.space.geometry.panel_rects[.Roll]
			ns: [360]i64
			for i in -20 ..< len(ns) {
				free_all(context.temp_allocator)
				c.mx, c.my =
					r.x +
					GUTTER +
					(i + 20) * 11 % (r.w - GUTTER - PAD),
					r.y +
					r.h -
					12 -
					(i + 20) * 3 % 48
				start := time.tick_now()
				draw(c, e)
				if !s.FlushRenderer(
					c.renderer,
				) {testing.expect(t, false, string(s.GetError())); return}
				if i >= 0 {ns[i] = time.duration_nanoseconds(time.tick_since(start))}
			}
			percentiles(
				fmt.tprintf(
					"Software draw 1440x900 @%dx %v · %d events",
					scale,
					lane,
					len(test.expression),
				),
				ns[:],
			)
		}
	}
}
