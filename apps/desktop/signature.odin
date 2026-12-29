package main

import "../../src/model"
import "core:fmt"
import s "vendor:sdl3"

// Keep the pending signature local until Apply. A quick choice is one edit.
Signature_Edit :: struct {
	open, unit, pending_one: bool,
	revision:                int,
	value:                   model.Meter,
}

Signature_Op :: enum {
	Idle,
	Close,
	Preset,
	Beats,
	Unit,
	Apply,
}

SIGNATURES :: [8]model.Meter{{2, 4}, {3, 4}, {4, 4}, {5, 4}, {6, 8}, {7, 8}, {9, 8}, {12, 8}}

signature_box :: proc() -> Box {
	return {SIDE + 374, TITLE_HEIGHT + 3, 44, HEADER - TITLE_HEIGHT - 6}
}

signature_open :: proc(e: ^Editor) {
	if record_busy(e) || e.swap.active || e.current == nil {return}
	e.roll.menu = .Closed
	e.signature = {
		open     = true,
		revision = e.current.revision,
		value    = model.resolved_meter(project_meter(e)),
	}
}

@(private)
signature_apply :: proc(e: ^Editor, m: model.Meter) {
	if !e.signature.open || !model.valid_meter(m) {return}
	initial := e.signature.revision
	e.signature = {}
	if e.current == nil || e.current.revision != initial || record_busy(e) || e.swap.active {
		notice(e, "Project changed. Reopen the time signature to try again.", true)
		return
	}
	if m == model.resolved_meter(project_meter(e)) {return}
	edit(e, encode(struct {
			op:                     string,
			numerator, denominator: int,
		}{"project.meter", m.numerator, m.denominator}))
}

@(private)
signature_step :: proc(m: model.Meter, unit: bool, delta: int) -> model.Meter {
	next := m
	if delta == 0 {return m}
	if unit {
		units := [4]int{2, 4, 8, 16}
		for index in 0 ..< len(units) {
			i := index if delta > 0 else len(units) - 1 - index
			n := units[i]
			if delta > 0 && n > m.denominator || delta < 0 && n < m.denominator {
				next.denominator = n
				if model.valid_meter(next) {break}
			}
		}
	} else {
		next.numerator = clamp(next.numerator + delta, 1, 16)
	}
	return next if model.valid_meter(next) else m
}

signature_press :: proc(e: ^Editor, a: Action, right: bool) {
	st := &e.signature
	if right || a.op != .Signature {st^ = {}; return}
	st.pending_one = false
	mode := Signature_Op(a.row)
	switch mode {
	case .Idle:
	case .Close:
		st^ = {}
	case .Apply:
		signature_apply(e, st.value)
	case .Preset:
		choices := SIGNATURES
		if a.delta >= 0 && a.delta < len(choices) {signature_apply(e, choices[a.delta])}
	case .Beats, .Unit:
		st.unit = mode == .Unit
		st.value = signature_step(st.value, st.unit, a.delta)
	}
}

signature_key :: proc(e: ^Editor, event: s.KeyboardEvent) {
	st := &e.signature
	m := st.value
	if event.key >= s.K_0 && event.key <= s.K_9 {
		if event.repeat {return}
		digit := int(event.key - s.K_0)
		if st.pending_one {digit += 10}
		st.pending_one = digit == 1
		if st.unit {m.denominator = digit} else {m.numerator = digit}
		// Keep incomplete or invalid typing visible. Never submit a different
		// signature from the one just entered, even for a half-typed "16".
		st.value = m
		return
	}
	st.pending_one = false
	switch event.key {
	case s.K_ESCAPE:
		st^ = {}
	case s.K_RETURN, s.K_KP_ENTER:
		if !event.repeat {signature_apply(e, m)}
	case s.K_TAB:
		st.unit = !st.unit
	case s.K_LEFT:
		st.unit = false
	case s.K_RIGHT, s.K_SLASH:
		st.unit = true
	case s.K_UP, s.K_DOWN:
		st.value = signature_step(m, st.unit, 1 if event.key == s.K_UP else -1)
	case s.K_SPACE:
		if !event.repeat {dispatch(e, {op = .Play})}
	}
}

@(private)
signature_field :: proc(c: ^Canvas, st: ^Signature_Edit, b: Box, unit: bool, a: ^Action) {
	kind := Signature_Op.Unit if unit else Signature_Op.Beats
	m := st.value
	title := "Beat unit" if unit else "Beats per bar"
	n := m.denominator if unit else m.numerator
	label(c, {b.x, b.y - 23, b.w, 22}, title, c.theme.dim, .Small)
	fill(c, b, c.theme.line)
	if over(c, b) {a^ = {
			op  = .Signature,
			row = int(kind),
		}}
	if st.unit == unit {fill(c, {b.x, b.y + b.h - 1, b.w, 1}, c.theme.accent)}
	label(c, b, fmt.tprint(n), c.theme.fg, .Title, true)
	for direction, i in ([2]int{-1, 1}) {
		key := Box{b.x + i * (b.w - 28), b.y + 1, 28, b.h - 2}
		enabled := signature_step(m, unit, direction) != m
		if enabled && over(c, key) {
			fill(c, key, c.theme.focus)
			a^ = {
				op    = .Signature,
				row   = int(kind),
				delta = direction,
			}
		}
		icon(c, key, .Minus if i == 0 else .Plus, c.theme.dim if enabled else c.theme.disabled)
	}
}

signature_draw :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	st := &e.signature
	parent := signature_box()
	box := Box{parent.x + parent.w / 2 - 138, HEADER - 1, 276, 226}
	x, y := box.x + 14, box.y + 5
	fill(c, box, c.theme.strip)
	outline(c, box, c.theme.rule)
	fill(c, {parent.x, box.y, parent.w, 1}, c.theme.accent)
	a^ = {
		op  = .Signature,
		row = int(Signature_Op.Idle if over(c, box) else Signature_Op.Close),
	}
	label(c, {x, y, 186, 28}, "Time signature", c.theme.fg, .Bold)
	if tool(c, {x + 223, y, 25, 26}, .Close) {a.row = int(Signature_Op.Close)}
	for m, i in SIGNATURES {
		b := Box{x + 63 * (i % 4), y + 34 + 31 * (i / 4), 59, 27}
		active := m == st.value
		hot := over(c, b)
		fill(c, b, c.theme.focus if hot || active else c.theme.rule)
		label(
			c,
			b,
			fmt.tprintf("%d/%d", m.numerator, m.denominator),
			c.theme.accent if active else c.theme.fg,
			.Body,
			true,
		)
		if hot {a^ = {
				op    = .Signature,
				row   = int(Signature_Op.Preset),
				delta = i,
			}}
	}
	signature_field(c, st, {x, y + 122, 116, 30}, false, a)
	signature_field(c, st, {x + 132, y + 122, 116, 30}, true, a)
	fill(c, {box.x + 1, y + 165, box.w - 2, 1}, c.theme.rule)
	valid := model.valid_meter(st.value)
	info: string
	if valid {
		info = fmt.tprintf("%d ticks per bar", model.bar_ticks(st.value))
	} else if st.value.numerator < 1 || st.value.numerator > 16 {
		info = "Use 1 to 16 beats"
	} else if st.value.denominator == 2 {
		info = "Use 8 beats or fewer"
	} else {
		info = "Unit must be 2, 4, 8 or 16"
	}
	label(c, {x, y + 177, 158, 30}, info, c.theme.dim if valid else c.theme.warn, .Small)
	apply := Box{x + 166, y + 177, 82, 30}
	hot := valid && over(c, apply)
	fill(c, apply, c.theme.fg if hot else c.theme.accent if valid else c.theme.rule)
	label(c, apply, "Apply", c.theme.ink if valid else c.theme.disabled, .Bold, true)
	if hot {a.row = int(Signature_Op.Apply)}
}
