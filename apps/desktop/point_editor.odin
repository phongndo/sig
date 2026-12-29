// Exact editing for overlapping MIDI events. The form owns IDs and numbers
// only. An arriving revision can invalidate it without changing its target.
package main

import "../../src/model"
import "core:fmt"
import s "vendor:sdl3"

Controller_Form :: struct {
	active, typing:       bool,
	target:               Controller_Drag,
	row, position, limit: int,
	field:                Point_Field,
	tick, value:          int,
}

Point_Field :: enum {
	Idle,
	Tick,
	Amount,
	Phase,
	Apply,
	Delete,
	Prev,
	Next,
}

keyboard_digit :: proc(key: s.Keycode) -> int {
	switch key {
	case s.K_0 ..= s.K_9:
		return int(key - s.K_0)
	case s.K_KP_0:
		return 0
	case s.K_KP_1 ..= s.K_KP_9:
		return int(key - s.K_KP_1) + 1
	}
	return -1
}

point_editor_open :: proc(e: ^Editor, d: ^Drag) {
	if edit_busy(e) || !controller_current(e, d) {return}
	end_typing(e)
	index_lane(e)
	f := &e.roll.form
	f^ = {
		active   = true,
		target   = d.control,
		row      = d.row,
		position = -1,
		limit    = e.grid.pattern.length,
		field    = .Amount,
		tick     = d.col,
		value    = d.value,
	}
	for pt, i in e.roll.data.points {
		if pt.index == f.row {f.position = i; break}
	}
}

point_editor_at_cursor :: proc(e: ^Editor) {
	k := e.roll.data.lane
	if k == .Velocity || !active_roll(e) || edit_busy(e) {return}
	index_lane(e)
	g := &e.grid
	first, last := visible_ticks(roll_window(e))
	tick := e.tick - g.clip.tick
	if tick < first || tick >= last {tick = first}
	events := e.roll.data.points[:]
	d := Drag {
		action = {op = .ControlPoint},
		row = -1,
		col = min(g.pattern.length, tick),
		value = model.expression_neutral(lane_info(k).kind),
	}
	d.control = {
		lane     = k,
		pattern  = mix_id(g.pattern.id),
		revision = e.current.revision,
		phase    = 2,
		epoch    = g.epoch,
	}
	if len(events) > 0 {
		nearest := events[0]
		for p in events {if abs(p.tick - tick) < abs(nearest.tick - tick) {nearest = p}}
		d.row, d.col, d.value = nearest.index, nearest.tick, nearest.value
		d.control.id, d.control.phase = mix_id(g.pattern.expression[d.row].id), nearest.phase
	}
	point_editor_open(e, &d)
}

@(private)
point_draft :: proc(f: ^Controller_Form) -> Drag {
	return {
		action = {op = .ControlPoint},
		row = f.row,
		col = f.tick,
		value = f.value,
		control = f.target,
	}
}

@(private)
point_can_step :: proc(e: ^Editor, step: int) -> bool {
	f := &e.roll.form
	d := point_draft(f)
	seq := e.roll.data.points[:]
	if !controller_current(e, &d) || f.position < 0 || f.position >= len(seq) {return false}
	pt := seq[f.position]
	return(
		f.tick == pt.tick &&
		f.value == pt.value &&
		f.target.phase == pt.phase &&
		f.position + step >= 0 &&
		f.position + step < len(seq) \
	)
}

@(private)
point_action :: proc(e: ^Editor, op: Point_Field, value := 0) {
	f := &e.roll.form
	f.typing = false
	switch op {
	case .Idle:
	case .Tick, .Amount:
		f.field = op
	case .Phase:
		f.field = .Phase
		f.target.phase = 2 * clamp(value, 0, 2)
	case .Prev, .Next:
		delta := -1 if op == .Prev else 1
		if !point_can_step(e, delta) {return}
		f.position += delta
		pt := e.roll.data.points[f.position]
		f.tick, f.value, f.row = pt.tick, pt.value, pt.index
		f.target.phase, f.target.id = pt.phase, mix_id(e.grid.pattern.expression[pt.index].id)
	case .Apply, .Delete:
		if op == .Apply && (f.tick > f.limit || f.value > max_controller(f.target.lane)) {return}
		d := point_draft(f)
		f^ = {}
		controller_apply(e, &d, op == .Delete)
	}
}

point_editor_press :: proc(e: ^Editor, a: Action, right: bool) {
	if right || a.op != .PointEditor {e.roll.form = {}; return}
	point_action(e, Point_Field(a.row), a.delta)
}

point_editor_key :: proc(e: ^Editor, event: s.KeyboardEvent) {
	f := &e.roll.form
	if event.key == s.K_ESCAPE {f^ = {}; return}
	if event.mod & (s.KMOD_GUI | s.KMOD_CTRL | s.KMOD_ALT) != {} {return}
	target, max_value := &f.value, max_controller(f.target.lane)
	if f.field == .Tick {target, max_value = &f.tick, f.limit}
	if digit := keyboard_digit(event.key); digit >= 0 {
		if event.repeat {return}
		if f.field == .Phase {
			if digit >= 1 && digit <= 3 {point_action(e, .Phase, digit - 1)}
			return
		}
		if !f.typing {target^ = 0}
		f.typing = true
		// Excess digits must stay visibly invalid. Backspace corrects the value.
		if target^ < model.MAX_TICK {target^ = 10 * target^ + digit}
		return
	}
	switch event.key {
	case s.K_KP_ENTER, s.K_RETURN:
		if !event.repeat {point_action(e, .Apply)}
	case s.K_TAB:
		delta := 2 if event.mod & s.KMOD_SHIFT != {} else 1
		f.field = Point_Field((int(f.field) - 1 + delta) % 3 + 1)
		f.typing = false
	case s.K_LEFTBRACKET, s.K_RIGHTBRACKET:
		point_action(e, .Prev if event.key == s.K_LEFTBRACKET else .Next)
	case s.K_BACKSPACE:
		if f.field != .Phase {target^ /= 10; f.typing = true}
	case s.K_UP, s.K_DOWN, s.K_LEFT, s.K_RIGHT:
		step := 1 if event.key == s.K_UP || event.key == s.K_RIGHT else -1
		if f.field == .Phase {point_action(e, .Phase, f.target.phase / 2 + step); return}
		target^ = clamp(target^ + step, 0, max_value)
		f.typing = false
	}
}

@(private)
point_form_box :: proc(c: ^Canvas) -> Box {
	return {(c.w - 360) / 2, (c.h - 230) / 2, 360, 230}
}

point_editor_draw :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	box, t, f := point_form_box(c), c.theme, &e.roll.form
	x, y := box.x + 16, box.y + 8
	shade(c, {0, 0, c.w, c.h}, t.bg, 65)
	fill(c, box, t.strip)
	outline(c, box, t.rule)
	a^ = {}
	if over(c, box) {a.op = .PointEditor}
	k := f.target.lane
	title := lane_info(k).title
	if f.row < 0 {title = fmt.tprint("New ", title, sep = "")}
	label(c, {x, y, 148, 26}, title, t.fg, .Title)
	if tool(c, {x + 302, y, 26, 26}, .Close) {a^ = {}}
	d := point_draft(f)
	if !controller_current(
		e,
		&d,
	) {label(c, box, "Pattern changed. Reopen the event.", t.warn, .Caption, true); return}
	if f.row >= 0 {
		figures(c, {x + 149, y, 48, 26}, fmt.tprint(f.position + 1), t.dim)
		label(c, {x + 199, y, 9, 26}, "/", t.soft, .Small, true)
		figures(c, {x + 209, y, 30, 26}, fmt.tprint(len(e.roll.data.points)), t.dim)
		for step, i in ([2]int{-1, 1}) {
			if tool(
				c,
				{x + 244 + i * 26, y, 26, 26},
				.Left if i == 0 else .Right,
				false,
				point_can_step(e, step),
			) {
				a.row = int(Point_Field.Prev if i == 0 else Point_Field.Next)
			}
		}
	}
	valid := true
	for v, i in ([2]int{f.tick, f.value}) {
		field := Point_Field.Tick if i == 0 else Point_Field.Amount
		b := Box{x + i * 168, y + 51, 160, 30}
		text := "Pattern tick" if i == 0 else "MIDI value"
		maximum := f.limit if i == 0 else max_controller(k)
		if i == 1 && k == .Bend {text = "MIDI value    ·    8192 center"}
		label(c, {b.x, y + 28, b.w, 23}, text, t.dim, .Small)
		hot := over(c, b)
		fill(c, b, t.hover if hot else t.rule)
		if field == f.field {fill(c, {b.x, b.y + b.h - 2, b.w, 2}, t.accent)}
		if hot {a.row = int(field)}
		figures(
			c,
			{b.x + 10, b.y, b.w - 20, b.h},
			fmt.tprint(v),
			t.fg if v <= maximum else t.warn,
			.Title,
		)
		if v > maximum {valid = false}
	}
	label(c, {x, y + 86, 328, 23}, "At the same tick", t.dim, .Small)
	for text, i in ([3]string{"Before releases", "Before attacks", "After attacks"}) {
		b := Box{x + i * 110, y + 109, 108, 27}
		hot, on := over(c, b), 2 * i == f.target.phase
		fill(c, b, t.accent if on else t.hover if hot else t.rule)
		label(c, b, text, t.ink if on else t.fg, .Small, true)
		if on && f.field == .Phase {outline(c, inset(b, 2), t.ink)}
		if hot {a.row, a.delta = int(Point_Field.Phase), i}
	}
	hint := "Tab   Field      [  ]   Event      Enter   Apply      Esc   Cancel"
	if !valid {hint = fmt.tprintf("Tick 0–%d     ·     MIDI value 0–%d", f.limit, max_controller(k))}
	label(c, {x, y + 140, 328, 26}, hint, t.dim if valid else t.warn, .Small)
	if f.row >= 0 && tool(c, {x, y + 174, 32, 29}, .Trash) {a.row = int(Point_Field.Delete)}
	apply := Box{x + 201, y + 174, 127, 29}
	hot := over(c, apply) && valid
	fill(c, apply, t.hover if hot else t.armed if valid else t.rule)
	label(c, apply, "Apply", t.accent if valid else t.disabled, .Bold, true)
	if hot {a.row = int(Point_Field.Apply)}
}
