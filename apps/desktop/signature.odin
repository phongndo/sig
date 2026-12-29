package main

import "../../src/model"
import "core:fmt"
import s "vendor:sdl3"

// Keep the pending signature local until Apply. A quick choice is one edit.
Signature_Edit :: struct {
	open, unit, pending_one: bool,
	revision, tick:          int,
	value:                   model.Meter,
}

Signature_Op :: enum {
	Idle,
	Close,
	Preset,
	Beats,
	Unit,
	Apply,
	Previous,
	Next,
	Playhead,
	Remove,
	Marker,
}

SIGNATURES :: [8]model.Meter{{2, 4}, {3, 4}, {4, 4}, {5, 4}, {6, 8}, {7, 8}, {9, 8}, {12, 8}}

signature_box :: proc() -> Box {
	return {SIDE + 374, TITLE_HEIGHT + 3, 44, HEADER - TITLE_HEIGHT - 6}
}

signature_start :: proc(e: ^Editor, tick: int) -> int {
	m := arrangement_meters(e)
	i := model.meter_index(m, tick)
	return m.points[i].tick if i >= 0 else 0
}

signature_open :: proc(e: ^Editor) {
	signature_open_at(e, signature_start(e, e.tick))
}

signature_open_at :: proc(e: ^Editor, tick: int) {
	if record_busy(e) || e.swap.active || e.current == nil {return}
	if tick < 0 || tick >= model.MAX_TICK {
		notice(e, "Choose a time inside the timeline", true)
		return
	}
	end_typing(e)
	e.roll.menu = .Closed
	e.signature = {
		open     = true,
		revision = e.current.revision,
		tick     = tick,
		value    = model.meter_at(arrangement_meters(e), tick),
	}
}

@(private)
signature_browse :: proc(e: ^Editor, next: bool) {
	grid := arrangement_meters(e)
	tick := e.signature.tick
	if next {
		i := model.meter_index(grid, tick) + 1
		if i < len(grid.points) {signature_open_at(e, grid.points[i].tick)}
	} else if tick > 0 {signature_open_at(e, signature_start(e, tick - 1))}
}

signature_command :: proc(tick: int, m: model.Meter) -> string {
	if tick == 0 {
		return encode(struct {
			op:                     string,
			numerator, denominator: int,
		}{"project.meter", m.numerator, m.denominator})
	}
	return encode(struct {
		op:                           string,
		tick, numerator, denominator: int,
	}{"meter.set", tick, m.numerator, m.denominator})
}

signature_remove :: proc(tick: int) -> string {
	return encode(struct {
		op:   string,
		tick: int,
	}{"meter.remove", tick})
}

@(private)
signature_apply :: proc(e: ^Editor, m: model.Meter, remove := false) {
	st := e.signature
	if !st.open || !remove && !model.valid_meter(m) {return}
	if e.current == nil || e.current.revision != st.revision || record_busy(e) || e.swap.active {
		e.signature = {}
		notice(e, "Project changed. Reopen the time signature to try again.", true)
		return
	}
	if edit_busy(e) {notice(e, "A save is pending. Try again in a moment.", true); return}
	exists := signature_start(e, st.tick) == st.tick
	if remove {
		if st.tick == 0 || !exists {return}
		e.signature = {}
		edit(e, signature_remove(st.tick))
		return
	}
	grid := arrangement_meters(e)
	if !exists && len(grid.points) >= model.MAX_METER_POINTS {return}
	e.signature = {}
	// An identical signature can intentionally end a pickup bar.
	if exists && model.meter_at(grid, st.tick) == m {return}
	edit(e, signature_command(st.tick, m))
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
	case .Idle, .Marker:
	case .Previous, .Next:
		signature_browse(e, mode == .Next)
	case .Playhead:
		signature_open_at(e, e.tick)
	case .Remove:
		signature_apply(e, st.value, true)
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
	if event.mod & (s.KMOD_CTRL | s.KMOD_GUI) != {} {
		if !event.repeat &&
		   (event.key == s.K_BACKSPACE || event.key == s.K_DELETE) {signature_apply(e, m, true)}
		return
	}
	if digit := keyboard_digit(event.key); digit >= 0 {
		if event.repeat {return}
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
	case s.K_P:
		if !event.repeat {signature_open_at(e, e.tick)}
	case s.K_LEFTBRACKET, s.K_RIGHTBRACKET:
		signature_browse(e, event.key == s.K_RIGHTBRACKET)
	case s.K_TAB:
		st.unit = !st.unit
	case s.K_LEFT:
		st.unit = false
	case s.K_RIGHT, s.K_SLASH, s.K_KP_DIVIDE:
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
	box := Box{clamp(parent.x + parent.w / 2 - 156, 4, max(4, c.w - 316)), HEADER, 312, 272}
	x, y := box.x + 14, box.y + 5
	grid := arrangement_meters(e)
	i := model.meter_index(grid, st.tick)
	base := st.tick == 0
	exists := i >= 0 && grid.points[i].tick == st.tick
	full := !base && !exists && len(grid.points) >= model.MAX_METER_POINTS
	fill(c, box, c.theme.strip)
	outline(c, box, c.theme.rule)
	fill(c, {parent.x, box.y, parent.w, 1}, c.theme.accent)
	a^ = {
		op    = .Signature,
		row   = int(Signature_Op.Idle if over(c, box) else Signature_Op.Close),
		delta = 1,
	}
	label(c, {x, y, 136, 26}, "Time signature", c.theme.fg, .Bold)
	source :=
		"Song start" if base else fmt.tprintf("Change %d / %d", i + 1, len(grid.points)) if exists else "New change"
	label(c, {x + 137, y, 118, 26}, source, c.theme.dim, .Small, true)
	if tool(c, {x + 259, y, 25, 26}, .Close) {a.row = int(Signature_Op.Close)}
	y += 34
	switch conductor_nav(c, e, x, y, st.tick, i + 1 < len(grid.points)) {
	case .Idle:
	case .Previous:
		a.row = int(Signature_Op.Previous)
	case .Next:
		a.row = int(Signature_Op.Next)
	case .Playhead:
		a.row = int(Signature_Op.Playhead)
	}

	y += 39
	for m, j in SIGNATURES {
		b := Box{x + 72 * (j % 4), y + 31 * (j / 4), 68, 27}
		active := m == st.value
		hot := !full && over(c, b)
		fill(c, b, c.theme.focus if hot || active else c.theme.rule)
		label(
			c,
			b,
			fmt.tprintf("%d/%d", m.numerator, m.denominator),
			c.theme.accent if active else c.theme.fg,
			.Body,
			true,
		)
		if hot {a.row = int(Signature_Op.Preset); a.delta = j}
	}
	y += 88
	signature_field(c, st, {x, y, 136, 30}, false, a)
	signature_field(c, st, {x + 148, y, 136, 30}, true, a)
	valid := model.valid_meter(st.value) && !full
	info: string
	if full {info = "Time signature map is full"} else if !valid {
		if st.value.numerator < 1 ||
		   st.value.numerator >
			   16 {info = "Use 1 to 16 beats"} else if st.value.denominator == 2 {info = "Use 8 beats or fewer"} else {info = "Unit must be 2, 4, 8 or 16"}
	} else {
		b := model.bar_at(grid, st.tick)
		if !base && !exists && st.tick != b.start {
			info = fmt.tprintf("Shortens bar %d to %d ticks", b.number, st.tick - b.start)
		} else {
			info = fmt.tprintf(
				"Tick %d   ·   %d ticks per bar",
				st.tick,
				model.bar_ticks(st.value),
			)
		}
	}
	y += 32
	label(c, {x, y, 284, 24}, info, c.theme.dim if valid else c.theme.warn, .Small)
	y += 30
	if exists {
		b := Box{x, y, 96, 30}
		hot := over(c, b)
		if hot {fill(c, b, c.theme.focus); a.row = int(Signature_Op.Remove)}
		icon(c, {x, y, 25, 30}, .Trash, c.theme.warn if hot else c.theme.dim)
		label(c, {x + 29, y, 64, 30}, "Remove", c.theme.warn if hot else c.theme.dim, .Body)
	}
	apply := Box{x + 164, y, 120, 30}
	hot := valid && over(c, apply)
	fill(c, apply, c.theme.fg if hot else c.theme.accent if valid else c.theme.rule)
	label(
		c,
		apply,
		"Apply" if base || exists else "Add change",
		c.theme.ink if valid else c.theme.disabled,
		.Bold,
		true,
	)
	if hot {a.row = int(Signature_Op.Apply)}
}
