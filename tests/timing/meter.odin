package timing_test

import "../../src/model"
import "core:testing"

@(test)
signature_boundaries :: proc(t: ^testing.T) {
	for denominator in ([4]int{2, 4, 8, 16}) {
		unit := 3840 / denominator
		for numerator in 1 ..= 16 {
			m := model.Meter{numerator, denominator}
			span := numerator * unit
			if span > 64 * 240 {
				testing.expect(t, !model.valid_meter(m))
				testing.expect_value(t, model.position(1, 1, 0, m), -1)
				continue
			}
			testing.expect(t, model.valid_meter(m))
			testing.expect_value(t, model.bar_ticks(m), span)
			testing.expect_value(t, model.beat_ticks(m), unit)
			for tick in ([6]int{0, unit - 1, span, span * 79 - 1, model.MAX_TICK - 1, model.MAX_TICK}) {
				bar := tick / span + 1
				beat := tick % span / unit + 1
				testing.expect_value(t, model.position(bar, beat, tick % unit, m), tick)
			}
			for pos in ([7][3]int{{0, 1, 0}, {1, 0, 0}, {1, 1, -1}, {1, 1, unit}, {1, numerator + 1, 0}, {max(int), 1, 0}, {model.MAX_TICK / span + 2, 1, 0}}) {
				testing.expect_value(t, model.position(pos.x, pos.y, pos.z, m), -1)
			}
		}
	}
	for m in ([5]model.Meter{{0, 4}, {-1, 4}, {4, 3}, {4, 0}, {4, max(int)}}) {
		testing.expect_value(t, model.position(1, 1, 0, m), -1)
	}
	testing.expect_value(t, model.position(2, 1, 0), 3840)
	testing.expect(t, !model.valid_meter({}))
}
