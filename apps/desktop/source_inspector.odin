package main

import "../../src/model"

hold_switch :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	if c.h < 56 || c.w < 98 {return}
	hold := hold_notes(e)
	hit := Box{9, c.h - 34, 84, 26}
	fill(c, hit, c.theme.armed if hold else (c.theme.hover if over(c, hit) else c.theme.rule))
	label(
		c,
		hit,
		"Hold keys" if hold else "One-shot",
		c.theme.accent if hold else c.theme.fg,
		.Caption,
		true,
	)
	if over(c, hit) {a^ = {
			op = .Hold,
		}}
}

@(private)
Source_Key :: struct {
	box:   Box,
	pitch: int,
	dark:  bool,
}

// Two octaves and the upper tonic. Black keys paint last and have priority
// for input, including when a white-key boundary falls on a fractional point.
@(private)
source_keys :: proc(keys: ^[25]Source_Key, b: Box, octave: int) -> int {
	first := 12 * (clamp(octave, KEY_OCTAVE_MIN, KEY_OCTAVE_MAX) + 1)
	end := min(first + 24, KEY_MIDI_MAX)
	if b.w < 45 || b.h < 10 {return 0}
	dark :: bit_set[0 ..= 11]{1, 3, 6, 8, 10}
	count := 0
	for pitch in first ..= end {
		if pitch % 12 not_in dark {count += 1}
	}
	i, j := 0, count
	for pitch in first ..= end {
		x := b.x + b.w * i / count
		if pitch % 12 in dark {
			w := max(2, b.w * 3 / (count * 5))
			keys[j] = {{x - w / 2, b.y, w, b.h * 3 / 5}, pitch, true}
			j += 1
		} else {
			i += 1
			keys[i - 1] = {{x, b.y, b.x + b.w * i / count - x, b.h}, pitch, false}
		}
	}
	return j
}

@(private)
source_hit :: proc(keys: []Source_Key, x, y: int) -> int {
	#reverse for k in keys {if inside(k.box, x, y) {return k.pitch}}
	return -1
}

@(private)
inspector_keys :: proc(c: ^Canvas, e: ^Editor, keys: ^[25]Source_Key) -> int {
	return source_keys(keys, {9, 31, c.w - 18, min(88, c.h - 74)}, e.octave)
}

// The editor owns this bounded capture ring. Using the pitch at note-on
// keeps a held key stable across octave changes, for MIDI and typing alike.
@(private)
pressed_pitches :: proc(e: ^Editor) -> (pressed: bit_set[0 ..= 127;u128]) {
	// Pointer auditions are visible even when take capture is off.
	if e.drag.action.op == .Key && e.drag.row == e.grid.row && e.drag.value >= 0 {
		pressed += {e.drag.value}
	}
	selected := keyboard_source(e)
	source := model.sound_class(selected.kind)
	for held in e.take.held {
		if !held.active {continue}
		h := &e.take.notes[held.index]
		if h.seq == held.seq &&
		   h.gated &&
		   h.source == source &&
		   string(h.sample[:h.size]) == selected.id &&
		   h.key >= 0 &&
		   h.key <= 127 {
			pressed += {h.key}
		}
	}
	return
}

instrument_inspector :: proc(c: ^Canvas, e: ^Editor, a: ^Action, kind: string) {
	hold_switch(c, e, a)
	if c.h < 75 {return}
	if kind == model.SOUND_MIDI {
		b := Box{8, 31, c.w - 16, c.h - 72}
		fill(c, b, c.theme.bg)
		label(c, b, "Silent MIDI lane", c.theme.dim, .Caption, true)
		if c.w > 170 &&
		   sound_button(c, {99, c.h - 34, c.w - 108, 26}, .Swap, "Assign", can_swap(e)) {
			a^ = {
				op = .Swap,
			}
		}
		return
	}
	notes: [25]Source_Key
	n := inspector_keys(c, e, &notes)
	if n == 0 {return}
	hot := source_hit(notes[:n], c.mx, c.my)
	if hot >= 0 {a^ = {
			op    = .Key,
			grip  = true,
			delta = hot,
			row   = e.grid.row,
		}}
	pressed := pressed_pitches(e)
	for k in notes[:n] {
		b := k.box
		col := c.theme.bg if k.dark else tint(c.theme.rule, c.theme.dim, 72)
		if !k.dark {b.w -= 1}
		if k.pitch == hot {col = c.theme.dim if k.dark else c.theme.fg}
		if k.pitch in pressed {col = c.theme.accent}
		fill(c, b, col)
		if k.dark && b.w >= 4 && k.pitch in pressed {outline(c, b, c.theme.bg)}
	}
	if c.w >= 162 {
		if hot >= 0 {
			label(c, {99, c.h - 34, c.w - 108, 26}, key_name(hot), c.theme.accent, .Caption, true)
		} else {
			label(c, {99, c.h - 34, c.w - 108, 26}, "Stereo", c.theme.dim, .Small, true)
		}
	}
}
