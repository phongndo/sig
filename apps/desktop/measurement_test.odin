package main

import "../../src/model"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

@(test)
measurement_workflow :: proc(t: ^testing.T) {
	dir, why := os.mkdir_temp("", "sig-measure-*", context.allocator)
	if !testing.expect(t, why == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	dispatch(e, {op = .Toggle, row = 0, col = 4})
	base := e.current
	refs := sync.atomic_load(&base.borrows)
	rev := base.revision
	tempo := base.project.tempo_milli
	mix := command_item(e, .MeasureMix)
	testing.expect(t, mix.enabled && !command_item(e, .MeasureLoop).enabled)
	dispatch(e, mix.action)
	e.space.focus = .Mixer
	if !testing.expect(t, measuring(e) && e.mix.page == .Loudness && e.view == .Mixer) {return}
	testing.expect_value(t, sync.atomic_load(&base.borrows), refs + 1)
	testing.expect(t, !command_item(e, .MeasureMix).enabled)
	testing.expect(t, measurement_poll(e, true))
	j := e.measurement
	if !testing.expect(
		t,
		j != nil && !e.error && j.report.peak.peak > 0,
		string(e.hint[:e.hint_size]),
	) {return}
	testing.expect_value(t, sync.atomic_load(&base.borrows), refs)
	testing.expect_value(t, sync.atomic_load(&j.progress), j.stats.frames)
	testing.expect(t, j.report.blocks > 0 && j.report.integrated_lufs != nil)
	// A full-mix result survives a time selection. Scrub outside, then
	// cancel and recover both the position and the exact original loop.
	first, last := model.PPQ, 2 * model.PPQ
	if !testing.expect(t, select_section(e, first, last)) {return}
	original := selection(&e.rt)
	at := display_frame(e)
	c := Canvas {
		w  = 1440,
		h  = 900,
		mx = 120,
		my = 640,
	}
	press(&c, e, {op = .Seek, seek = .Loudness, col = 120, row = 101}, false)
	testing.expect(t, display_frame(e) == 0 && selection(&e.rt).last == 0)
	c.mx = 170
	motion(&c, e)
	testing.expect_value(t, display_frame(e), j.stats.frames / 2)
	c.mx = 980
	motion(&c, e)
	testing.expect_value(t, display_frame(e), min(last_seek_frame(e), j.stats.frames - 1))
	cancel_drag(e)
	testing.expect(t, display_frame(e) == at && selection(&e.rt) == original)
	measurement_action(e, .Peak)
	testing.expect_value(t, display_frame(e), j.report.peak.location.frame)
	testing.expect(t, selection(&e.rt) == original)
	loop := command_item(e, .MeasureLoop)
	if !testing.expect(t, loop.enabled) {return}
	dispatch(e, loop.action)
	testing.expect(t, measurement_poll(e, true))
	j = e.measurement
	if !testing.expect(
		t,
		j != nil && !j.status.error && j.cut == original && j.report.peak.peak > 0,
	) {return}
	testing.expect_value(t, j.start, model.frame(first, tempo, RATE))
	testing.expect_value(t, j.stats.frames, model.frame(last, tempo, RATE) - j.start)
	measurement_action(e, .Peak)
	testing.expect_value(t, display_frame(e), j.start + j.report.peak.location.frame)
	testing.expect_value(t, e.current.revision, rev)
	// Escape must discard even a result which finished before the next
	// event poll. No borrowed asset or root string may outlive a join.
	testing.expect(t, mixer_key(e, {key = s.K_RETURN}))
	testing.expect(t, measuring(e))
	testing.expect(t, mixer_key(e, {key = s.K_ESCAPE}))
	testing.expect(t, measurement_poll(e, true) && e.measurement == nil)
	testing.expect_value(t, sync.atomic_load(&base.borrows), refs)
	dispatch(e, mix.action)
	dispatch(e, {op = .Toggle, row = 0, col = 5})
	testing.expect(t, measurement_poll(e, true) && e.measurement == nil)
	testing.expect_value(t, e.current.revision, rev + 1)
	// With no callback running, publishing the edit also released the
	// pending plan. The superseded slot is now immediately reusable.
	testing.expect_value(t, sync.atomic_load(&base.borrows), i32(0))
	dispatch(e, mix.action)
	testing.expect(t, measuring(e)) // close_editor joins on shutdown too
}

verify_measurement :: proc(t: ^testing.T, c: ^Canvas) {
	before := [2]int{c.mx, c.my}
	defer c.mx, c.my = before[0], before[1]
	e := new(Editor)
	defer free(e)
	dir, why := os.mkdir_temp("", "sig-meter-draw-*", context.allocator)
	if !testing.expect(t, why == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	dispatch(e, {op = .Toggle, row = 0, col = 4})
	arrange_panels(c, e)
	dispatch(e, command_item(e, .MeasureMix).action)
	if !testing.expect(
		t,
		measurement_poll(e, true) && e.measurement != nil && !e.measurement.status.error,
	) {return}
	j := e.measurement
	// The panel can move between workspaces. The hit result uses the
	// panel origin, while mouse packets are in window coordinates.
	c.mx, c.my = c.w - 120, c.h - 110
	hit := draw(c, e)
	if !testing.expect(t, hit.op == .Seek && hit.seek == .Loudness) {return}
	panel_press(c, e, hit, false, false, {})
	if !testing.expect(t, e.drag.action.op == .Seek) {return}
	c.mx = c.w
	panel_motion(c, e)
	testing.expect_value(t, display_frame(e), min(last_seek_frame(e), j.stats.frames - 1))
	c.mx = 0
	panel_motion(c, e)
	testing.expect_value(t, display_frame(e), 0)
	cancel_drag(e)
	when #config(SIG_FRAME_BENCH, false) {benchmark_measurement(t, c, e, hit)}
	j.stats.frames = RATE
	j.report.blocks = 7
	j.report.peak.peak = 0.9
	for i in 0 ..< j.report.blocks {j.db[i] = f32(-6 - i)}
	bar := Box{100, 100, 320, 30}
	b := Box{100, 134, 320, 300}
	a: Action
	c.mx, c.my = 351, 115
	measurement_panel(c, e, bar, b, &a)
	testing.expect(t, a == measure_button(.Mix))
	c.mx = 390
	a = {}
	measurement_panel(c, e, bar, b, &a)
	testing.expect(t, a.op == .None)
	c.mx, c.my = 200, 320
	measurement_panel(c, e, bar, b, &a)
	testing.expect(t, a.op == .Seek && a.seek == .Loudness)
	testing.expect_value(t, measure_frame(a.col, a.col, a.row, RATE), 0)
	testing.expect_value(t, measure_frame(a.col + a.row - 1, a.col, a.row, RATE), RATE - 1)
	testing.expect_value(t, measure_index(RATE / 5, 7), 0)
	testing.expect_value(t, measure_index(3 * RATE / 10, 7), 1)
	testing.expect_value(t, measure_index(RATE - 1, 7), 6)
	c.my = 420
	measurement_panel(c, e, bar, b, &a)
	testing.expect(t, a == measure_button(.Peak))
	a = {}
	j.report.peak.peak = 0
	measurement_panel(c, e, bar, b, &a)
	testing.expect(t, a.op == .None)
}

@(private)
benchmark_measurement :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor, hit: Action) {
	// Stress the densest graph and moving readout without spending ten
	// minutes playing it. Include the entire software-rendered workspace.
	if !testing.expect(
		t,
		c.w == 1440 && c.h == 900 && s.GetRenderTarget(c.renderer) == nil,
	) {return}
	j := e.measurement
	j.stats.frames = 600 * RATE
	j.report.blocks = 5997
	for &db, i in j.db[:j.report.blocks] {db = -12 - f32(i % 13) - f32(i % 37) / 4}
	m := e.space.geometry.panel_rects[.Mixer]
	samples: [360]i64
	for i in -20 ..< len(samples) {
		free_all(context.temp_allocator)
		c.mx = m.x - SIDE + hit.col + (i + 20) % hit.row
		start := time.tick_now()
		if !resize_canvas(c) {testing.expect(t, false, "missing benchmark viewport"); return}
		a := draw(c, e)
		if !s.RenderPresent(c.renderer) {testing.expect(t, false, string(s.GetError())); return}
		if i >= 0 {samples[i] = time.duration_nanoseconds(time.tick_since(start))}
		if !testing.expect(t, a.op == .Seek && a.seek == .Loudness) {return}
	}
	slice.sort(samples[:])
	fmt.printfln(
		"software 1440x900, 600 s loudness hover, %d frames (ns) p50 %d p95 %d p99 %d max %d",
		len(samples),
		samples[179],
		samples[341],
		samples[356],
		samples[359],
	)
}
