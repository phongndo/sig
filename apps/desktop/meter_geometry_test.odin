package main

import "../../src/model"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import s "vendor:sdl3"
import "vendor:sdl3/ttf"

@(test)
meter_step_pages_and_snap :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	p := model.Project {
		tempo_milli = 120000,
		samples     = []model.Sample{{id = "hat"}},
		tracks      = []model.Track{{id = "a"}},
		patterns    = []model.Pattern {
			{id = "p", notes = []model.Note{{sample = "hat"}, {sample = "hat"}}},
		},
		clips       = []model.Clip{{track = "a", pattern = "p", id = "c"}},
	}
	e.current = &e.slots[0]
	e.current.project = &p
	g := &e.grid
	defer delete(g.rows)
	for m in ([8]model.Meter{{}, {3, 4}, {5, 4}, {7, 8}, {6, 8}, {16, 4}, {8, 2}, {1, 16}}) {
		p.meter = m
		bar := model.bar_ticks(m)
		pat := &p.patterns[0]
		pat.length = bar + 1
		pat.notes[0].tick, pat.notes[1].tick = bar - 1, bar
		g.column, g.page = 0, 0
		reindex(g, &p)
		count := bar / STEP
		if m.numerator == 16 {
			e.tick = bar + 15 * STEP
			testing.expect_value(t, block_value(e, .Position, 0).text, "002.04.04")
			e.tick = 2 * bar - 1
			testing.expect_value(t, block_value(e, .Position, 0).text, "002.16.04")
		}
		testing.expect(
			t,
			pages(g) == 2 && page_steps(g) == count && g.rows[0][count - 1].top == &pat.notes[0],
		)
		for span in ([3]int{237, 635, 1009}) {
			for i in 0 ..< count {
				b := cell(LEFT + PAD + span, i, 0, 18, m)
				testing.expect(
					t,
					b.w > 0 &&
					step_at(g, b.x - LEFT, span) == i &&
					step_at(g, b.x + b.w - LEFT - 1, span) == i,
				)
			}
		}
		e.view = .Steps
		dispatch(e, {op = .Column, delta = 200})
		testing.expect_value(t, g.column, count - 1)
		dispatch(e, {op = .Bar, delta = 1})
		testing.expect(t, g.column == 0 && page_steps(g) == 1 && g.rows[0][0].top == &pat.notes[1])
		dispatch(e, {op = .Toggle, col = 1})
		testing.expect(t, g.column == 0 && step_at(g, 800, 800) == 0)
		c := Canvas {
			w = LEFT + PAD + 995,
		}
		c.mx = timeline_x(&c, e, bar)
		d: Drag
		ruler_press(&c, e, &d, {})
		testing.expect(t, d.col == bar && d.initial == bar)
		ruler_press(&c, e, &d, s.KMOD_SHIFT)
		testing.expect(t, d.col == model.beat_ticks(m) && d.initial == bar)
		e.view = .Roll
		set_roll_window(e, {f64(2 * bar), 1})
		testing.expect(t, e.nav.piano.first == f64(bar) && !can_turn_page(e, true))
		e.nav.piano = {}
		for i in 0 ..< 7 {
			e.roll.grid = i
			grid := roll_snap(e)
			testing.expect_value(t, snap_onset(grid, grid.count), bar)
			for slot in 0 ..< 4 * grid.count {
				first, last := snap_onset(grid, slot), snap_onset(grid, slot + 1)
				testing.expect(t, first < last && last - first <= snap_ticks(e))
				testing.expect(
					t,
					snap_slot(grid, first) == slot && snap_slot(grid, last - 1) == slot,
				)
				testing.expect_value(t, nearest_onset(grid, last - 1), last)
				testing.expect_value(t, length_ticks(e, first), last - first)
				testing.expect_value(t, snap_advance(grid, first, last), last)
			}
		}
	}
}

@(test)
meter_regrid_and_quantize :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-meter-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	e.device = false
	id, sample := e.grid.pattern.id, e.current.project.samples[0].id
	edit(
		e,
		fmt.tprint(
			note_cmd("note.insert", "a", id, sample, {1100, 60, 90, 0}),
			note_cmd("note.insert", "b", id, sample, {3670, 64, 98, 0}),
			sep = ",",
		),
	)
	e.grid.column = 15
	edit(e, `{"op":"project.meter","numerator":7,"denominator":8}`)
	if !testing.expect(
		t,
		!e.error && bar_ticks(e) == 3360 && beat_ticks(e) == 480,
		string(e.hint[:e.hint_size]),
	) {return}
	testing.expect(t, e.grid.page == 1 && e.grid.column == 1 && page_steps(&e.grid) == 2)
	testing.expect(t, e.grid.pattern.length == model.BAR && e.grid.pattern.notes[1].tick == 3670)
	dispatch(e, {op = .View, delta = int(View.Roll)})
	e.roll.grid, e.roll.zoom = 6, 1
	limit_page(e)
	// A quarter-note grid has three full cells and a short fourth in
	// 7/8. Both pointer and keyboard use the same fourth cell.
	c := Canvas {
		w = 1060,
		h = 680,
	}
	d := Drag {
		action = {op = .Pitch, col = 3, row = 60, delta = -1},
	}
	begin_note(&c, e, &d, false, {})
	testing.expect(t, d.roll.anchor == 2880 && d.roll.duration == 480)
	cancel_drag(e)
	d.action.col = 4
	begin_note(&c, e, &d, false, {})
	testing.expect(t, d.roll.anchor == 3360 && d.roll.duration == 480)
	cancel_drag(e)
	show_cursor(e, 2880, 60)
	roll_key(e, {key = s.K_RIGHT})
	testing.expect_value(t, e.roll.cursor, 3360)
	roll_key(e, {key = s.K_LEFT})
	testing.expect_value(t, e.roll.cursor, 2880)
	rev := e.current.revision
	dispatch(e, {op = .Quantize, delta = 100})
	testing.expect(
		t,
		e.current.revision == rev + 1 &&
		e.grid.pattern.notes[0].tick == 960 &&
		e.grid.pattern.notes[1].tick == 3360,
	)
	dispatch(e, {op = .Quantize, delta = 100})
	testing.expect_value(t, e.current.revision, rev + 1)
	dispatch(e, {op = .Undo})
	testing.expect(t, e.grid.pattern.notes[0].tick == 1100 && e.grid.pattern.notes[1].tick == 3670)
	// A take ending after a 7/8 downbeat keeps exactly the requested bar.
	take := &e.take
	take.count, take.head, take.tempo, take.last = 2, 2, e.current.project.tempo_milli, 3479
	for &n, i in take.notes[:2] {
		n.size = copy(n.sample[:], e.current.project.samples[0].id)
		n.tick, n.key, n.duration = 3310 + i * 169, 60, 4000
	}
	batch, count, why := take_batch(take, e.current.project, e.current.revision, 1)
	if !testing.expect(t, why == "" && count == 1, why) {return}
	edit(e, batch)
	p := e.current.project
	if !testing.expect(t, !e.error && len(p.clips) == 2 && len(p.patterns) == 2) {return}
	pat := p.patterns[1]
	testing.expect(
		t,
		p.clips[1].tick == 3360 &&
		pat.length == 3360 &&
		pat.notes[0].tick == 119 &&
		pat.notes[0].duration == 3241,
	)
}

@(test)
meter_dense_panel_hits :: proc(t: ^testing.T) {
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO}), string(s.GetError())) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true)) {return}
	e := new(Editor)
	defer free(e)
	p := model.Project {
		meter       = {16, 4},
		tempo_milli = 120000,
		samples     = []model.Sample{{id = "hat", name = "Hat"}},
		tracks      = []model.Track{{id = "a"}},
		patterns    = []model.Pattern {
			{
				id = "p",
				length = 4 * 64 * STEP,
				notes = []model.Note {
					{sample = "hat", tick = 4 * 64 * STEP - 1, key = 60, velocity = 100},
				},
			},
		},
		clips       = []model.Clip{{track = "a", pattern = "p", id = "c"}},
	}
	e.current = &e.slots[0]
	e.current.project = &p
	e.base, e.bars, e.roll.zoom = 56, 8, 2
	reindex(&e.grid, &p)
	defer delete(e.grid.rows)
	stroke: Stroke
	for &v in stroke.values {v = 100}
	testing.expect_value(
		t,
		strings.count(stroke_commands(&e.grid, e.current, stroke), "note.insert"),
		64,
	)
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(&c, 1060, 680, scale)) {return}
		e.view = .Steps
		saved := enter_panel(&c, .Sequencer, {0, 0, 430, 265}, true)
		l := detail_layout(e, c.h, e.view)
		b := cell(c.w, 63, l.pad_top, l.pad_height, p.meter)
		c.mx, c.my = b.x, b.y + 4
		a: Action
		detail(&c, e, l, &a)
		testing.expect(t, a.op == .Toggle && a.col == 63)
		c.my = l.velocity + 15
		detail(&c, e, l, &a)
		testing.expect(t, a.op == .Velocity && a.col == 63)
		c.my = l.pad_top - 15
		detail(&c, e, l, &a)
		testing.expect(t, a.op == .Seek && a.delta == 63 * STEP)
		leave_panel(&c, saved, true)
		e.view = .Roll
		saved = enter_panel(&c, .Roll, {0, 0, 995, 420}, true)
		l = detail_layout(e, c.h, e.view)
		c.mx, c.my = c.w - PAD - 2, l.pad_top + 4
		detail(&c, e, l, &a)
		testing.expect(t, a.op == .Pitch && a.col == 255 && a.delta == -1)
		c.my = l.velocity + 15
		detail(&c, e, l, &a)
		testing.expect(t, a.op == .NoteLevel && a.row == 0)
		// Keep a short last page at the same scale. Nothing in the
		// inactive tail should create notes or start a scrub.
		p.patterns[0].length -= 5 * STEP
		p.patterns[0].notes[0].tick -= 5 * STEP
		a = {}
		for y in ([3]int{l.pad_top - 15, l.pad_top + 4, l.velocity + 15}) {
			c.my = y
			detail(&c, e, l, &a)
			testing.expect(t, a.op == .None)
		}
		p.patterns[0].length += 5 * STEP
		p.patterns[0].notes[0].tick += 5 * STEP
		leave_panel(&c, saved, true)
	}
}
