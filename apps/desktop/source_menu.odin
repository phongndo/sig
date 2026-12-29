package main

import "../../src/model"
import pref "../../src/preferences"
import s "vendor:sdl3"

// The add menu lives in the Sounds pane. It shares command availability,
// shortcuts and dispatch with the native menu and keyboard palette.
@(private)
SOURCE_CHOICES :: [?]struct {
	id:   pref.Key_Command,
	icon: Icon,
	name: string,
} {
	{.SoundsKeys, .Piano, "Electric keys"},
	{.SoundsMidi, .Arrange, "MIDI only"},
	{.FileImportWav, .Sample, "Import WAV"},
	{.ViewPlugins, .Power, "Plug-ins"},
}

open_source_menu :: proc(e: ^Editor) {
	b := &e.browser
	show := !b.adding
	browser_blur(e)
	if !show {return}
	cancel_lists(e)
	end_typing(e)
	b.adding, b.library, b.choice = true, false, 0
}

source_key :: proc(e: ^Editor, event: s.KeyboardEvent) -> bool {
	b := &e.browser
	choices := SOURCE_CHOICES
	n := len(choices)
	switch event.key {
	case s.K_UP, s.K_DOWN:
		d := 1 if event.key == s.K_DOWN else -1
		for _ in 0 ..< n {
			b.choice = (b.choice + n + d) % n
			if command_item(e, choices[b.choice].id).enabled {break}
		}
	case s.K_RETURN, s.K_KP_ENTER:
		if event.repeat {return true}
		item := command_item(e, choices[b.choice].id)
		if item.enabled {
			browser_blur(e)
			dispatch(e, item.action)
		}
	case s.K_ESCAPE:
		browser_blur(e)
	case:
		return false
	}
	return true
}

@(private)
draw_source_menu :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	b := &e.browser
	h := min(29, c.h / len(SOURCE_CHOICES))
	if h < 14 {return}
	for choice, i in SOURCE_CHOICES {
		row := Box{0, h * i, c.w, h}
		item := command_item(e, choice.id)
		hot := over(c, row) && item.enabled
		active := b.adding && b.choice == i
		fg := c.theme.fg if item.enabled else c.theme.disabled
		if hot || active {
			fill(c, row, c.theme.hover if hot else c.theme.focus)
			if active {fill(c, {0, row.y, 2, h}, c.theme.accent)}
		}
		if hot {a^ = item.action}
		col :=
			c.theme.accent if hot || active else (c.theme.dim if item.enabled else c.theme.disabled)
		icon(c, {5, row.y, 24, h}, choice.icon, col)
		width := c.w - 40
		if width >= 142 && item.shortcut != "" {
			w := min(90, width - 88)
			text_w := min(w, caption_width(c, .Small, item.shortcut))
			fitted_label(
				c,
				{c.w - text_w - 10, row.y, text_w, h},
				item.shortcut,
				c.theme.soft,
				.Small,
			)
			width -= w + 4
		}
		fitted_label(c, {34, row.y, width, h}, choice.name, fg, .Body)
	}
	end := h * len(SOURCE_CHOICES)
	fill(c, {0, end, c.w, 1}, c.theme.line)
	if end + 32 <= c.h {
		footer := Box{0, c.h - 31, c.w, 31}
		if over(c, footer) {
			fill(c, footer, c.theme.focus)
			a^ = {
				op = .OpenLibrary,
			}
		}
		icon(c, {5, footer.y, 24, footer.h}, .Folder, c.theme.dim)
		fitted_label(c, {34, footer.y, c.w - 40, footer.h}, "Sample library", c.theme.dim, .Body)
	}
}

voice_mark :: proc(c: ^Canvas, e: ^Editor, i: int, b: Box, col: u32) {
	switch e.current.project.samples[i].kind {
	case model.SOUND_KEYS:
		icon(c, b, .Piano, col)
	case model.SOUND_MIDI:
		label(c, b, "MIDI", col, .Small, true)
	case:
		wave(c, {b.x, b.y + 3, b.w, b.h - 6}, envelope(e, i), col)
	}
}
