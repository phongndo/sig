package main

import "../../src/blocks"
import "../../src/model"
import ws "../../src/workspace"
import "core:os"
import "core:sync"
import "core:testing"
import s "vendor:sdl3"

// Share the software renderer and SDL lifetime of software_canvas.
verify_blocks :: proc(t: ^testing.T, c: ^Canvas) {
	if !testing.expect(t, configure_snapshot(c, 1060, 680, 1)) {return}
	for text in ([]string{"Channel", "Fit selection", "New from recording", "Café – Ü"}) {
		w := caption_width(c, .Body, text)
		testing.expect(t, w > 0 && abs(w - measure_width(c, .Body, text)) <= 1)
		before := c.text_count
		testing.expect_value(t, caption_width(c, .Body, text), w)
		testing.expect_value(t, c.text_count, before)
		fitted_label(c, {0, 0, w / 2, 26}, text, c.theme.fg, .Body)
	}
	fill(c, {0, 0, c.w, c.h}, c.theme.bg)
	p := model.Project {
		name        = "Studio",
		tempo_milli = 122500,
		tracks      = []model.Track{{id = "a", name = "Percussion", gain_db = -3.25, pan = -0.1}},
		patterns    = []model.Pattern {
			{
				id = "p",
				name = "Clap",
				length = model.BAR,
				notes = []model.Note{{id = "n", sample = "s", velocity = 90}},
			},
		},
		clips       = []model.Clip{{track = "a", pattern = "p"}},
		samples     = []model.Sample{{id = "s", name = "Room.wav"}},
	}
	e := new(Editor)
	defer free(e)
	e.current = &Snapshot{project = &p, revision = 13}
	e.tick, e.frame = model.BAR + 4 * STEP, RATE + RATE / 4
	e.meters = {0.05, 0.76}
	e.level_ui.value = 0.76
	e.channels[0] = {0.60, 0.02}
	reindex(&e.grid, &p)
	defer delete(e.grid.rows)
	testing.expect_value(t, block_value(e, .Time, 0).text, "00:00:01.250")
	testing.expect_value(t, block_value(e, .Position, 0).text, "002 . 2 . 01")
	testing.expect_value(t, block_value(e, .Notes, 0).text, "1")
	testing.expect_value(t, block_value(e, .Revision, 0).text, "13")
	testing.expect_value(t, block_value(e, .Project, 0).text, p.name)
	testing.expect_value(t, block_value(e, .TrackGain, -1).control.op, Operation.None)

	panel := blocks.Panel {
		id = "desk",
		title = "Desk",
		padding = 10,
		root = {
			kind = .Column,
			gap = 4,
			children = []blocks.Block {
				{kind = .Heading, text = "Transport"},
				{
					kind = .Row,
					gap = 4,
					children = []blocks.Block {
						{kind = .Button, command = .TransportPlay, weight = 2, tone = .Accent},
						{kind = .Button, command = .TransportStop},
						{kind = .Button, command = .TransportLoop},
					},
				},
				{kind = .Readout, source = .Position},
				{kind = .Readout, source = .Time},
				{kind = .Control, source = .Tempo},
				{kind = .Meter, source = .Master},
				{kind = .Divider},
				{kind = .Heading, text = "Channel"},
				{kind = .Readout, source = .Track},
				{kind = .Control, source = .TrackGain},
				{kind = .Control, source = .TrackPan},
				{kind = .Meter, source = .Track},
				{kind = .Space, height = 7},
				{kind = .Label, text = "Current pattern", tone = .Muted},
				{kind = .Readout, source = .Pattern},
				{kind = .Readout, source = .Sample},
				{
					kind = .Row,
					gap = 6,
					children = []blocks.Block {
						{kind = .Readout, source = .Notes},
						{kind = .Readout, source = .Clips},
					},
				},
				{kind = .Button, command = .ViewRoll},
				{kind = .Button, command = .EditUndo},
			},
		},
	}
	l: Block_Layout
	h := place_block(&l, &panel.root, 10, 10, 386)
	testing.expect_value(t, l.items[1].box, Box{10, 38, 189, 28})
	testing.expect_value(t, l.items[3].box.x + l.items[3].box.w, 396)
	testing.expect_value(t, l.items[l.count - 1].box.y + 28, 10 + h)
	x := 18
	for width in ([3]int{406, 300, 184}) {
		v := enter_panel(c, .Custom1, {x, 16, width, 648}, true)
		offset := -2
		a: Action
		c.mx, c.my = 18, 46
		draw_blocks(c, e, &a, &panel, &offset)
		testing.expect_value(t, offset, 0)
		testing.expect_value(t, a.op, Operation.None)
		e.device = true
		draw_blocks(c, e, &a, &panel, &offset)
		testing.expect_value(t, a.op, Operation.Play)
		e.device = false
		leave_panel(c, v, true)
		x += width + 24
	}
	// A point between left and right peak heights must be lit only
	// on the louder side. Test opposite balances on master and track.
	if surf := s.RenderReadPixels(c.renderer, nil); testing.expect(t, surf != nil) {
		defer s.DestroySurface(surf)
		for item in l.items[:l.count] {
			if item.block.kind != .Meter {continue}
			for i in 0 ..< 2 {
				px := 18 + item.box.x + 244
				y := 16 + item.box.y + 20 + i * 10
				r, g, b := surface_rgb(surf, i32(px), i32(y))
				lit := i == 1 if item.block.source == .Master else i == 0
				testing.expect_value(
					t,
					u32(r) << 16 | u32(g) << 8 | u32(b),
					c.theme.positive if lit else c.theme.bg,
				)
			}
		}
	}
	sheet :: #config(SIG_BLOCK_SHEET, "")
	if sheet != "" {testing.expect(t, screenshot(c, sheet))}
	v := enter_panel(c, .Custom1, {18, 16, 406, 120}, true)
	defer leave_panel(c, v, true)
	offset := 10000
	a: Action
	c.mx, c.my = 20, 120 - 10 - 28 - 4 - 10
	draw_blocks(c, e, &a, &panel, &offset)
	testing.expect_value(t, offset, h + 20 - 120)
	testing.expect(t, a.op == .View && a.delta == int(View.Roll))
	press(c, e, a, false)
	testing.expect_value(t, e.view, View.Roll)
}

@(test)
block_controls :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-blocks-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	c := Canvas {
		w  = 240,
		h  = 340,
		mx = 50,
		my = 120,
	}
	track := block_track(&e)
	if !testing.expect_value(t, track, 0) {return}
	v := block_value(&e, .TrackGain, track)
	rev := e.current.revision
	press(&c, &e, v.control, false)
	testing.expect_value(t, sync.atomic_load(&e.current.mix_row), i32(0))
	c.my += 10
	testing.expect(t, block_motion(&c, &e, &e.drag))
	testing.expect_value(t, block_value(&e, .TrackGain, track).control.delta, v.control.delta - 20)
	testing.expect(t, sync.atomic_load(&e.current.mix_row) == 1 && e.current.revision == rev)
	c.my -= 10
	block_motion(&c, &e, &e.drag)
	testing.expect_value(t, sync.atomic_load(&e.current.mix_row), i32(0))
	c.my += 10
	block_motion(&c, &e, &e.drag)
	cancel_drag(&e)
	testing.expect(t, sync.atomic_load(&e.current.mix_row) == 0 && e.current.revision == rev)
	press(&c, &e, v.control, false)
	release(&e)
	testing.expect_value(t, e.current.revision, rev)

	press(&c, &e, block_value(&e, .TrackPan, track).control, false)
	c.mx += 45
	block_motion(&c, &e, &e.drag)
	release(&e)
	testing.expect(t, e.current.revision == rev + 1 && e.grid.track.pan == 0.45)
	dispatch(&e, {op = .Undo})
	testing.expect_value(t, e.grid.track.pan, f64(0))
	tempo := e.current.project.tempo_milli
	e.space.ready = true
	e.space.tree = ws.single(.Custom1)
	arrange_panels(&c, &e)
	panel_press(&c, &e, block_value(&e, .Tempo, track).control, false, false, {})
	c.my -= 10
	panel_motion(&c, &e)
	testing.expect(t, e.drag.value == tempo + 5000 && e.current.project.tempo_milli == tempo)
	release(&e)
	testing.expect_value(t, e.current.project.tempo_milli, tempo + 5000)
}
