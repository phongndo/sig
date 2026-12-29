package main

import pref "../../src/preferences"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"
import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

PALETTE_MAX_ITEMS :: 128
PALETTE_QUERY_MAX :: 96
PALETTE_VISIBLE_MAX :: 10
PALETTE_WIDTH :: 490
PALETTE_INPUT_H :: 34
PALETTE_ROW_H :: 28
PALETTE_FOOTER_H :: 24

Palette_Item :: struct {
	group, title, shortcut, keywords: string,
	action:                           Action,
	enabled:                          bool,
}

Palette :: struct {
	active:         bool,
	binding:        bool,
	target:         int,
	feedback:       [104]byte,
	feedback_n:     int,
	problem:        bool,
	query:          [PALETTE_QUERY_MAX]byte,
	query_len:      int,
	selected:       int,
	scroll:         int,
	viewport:       List_Scroll,
	browsing:       bool,
	count_pending:  bool,
	visible, count: int,
	drawn_y:        int,
	drawn_px:       int,
	last_mx:        int,
	last_my:        int,
	mouse_primed:   bool,
}

@(private)
Palette_Match :: struct {
	index: int,
	score: int,
}

@(private)
Palette_Layout :: struct {
	panel, input, list, footer: Box,
	visible:                    int,
}

palette_open :: proc(p: ^Palette) {
	if p == nil {return}
	p^ = {
		active        = true,
		count_pending = true,
	}
}

palette_query :: proc(p: ^Palette) -> string {
	if p == nil || !p.active {return ""}
	return string(p.query[:clamp(p.query_len, 0, len(p.query))])
}

palette_input :: proc(p: ^Palette, text: string) {
	if p == nil || !p.active || len(text) == 0 {return}
	next := clamp(p.query_len, 0, len(p.query))
	for rest := text; len(rest) > 0; {
		r, size := utf8.decode_rune_in_string(rest)
		if size <= 0 {break}
		chunk := rest[:size]
		rest = rest[size:]
		if (r == utf8.RUNE_ERROR && size == 1) || r < 32 || r == 127 {continue}
		if next + size > len(p.query) {break}
		copy(p.query[next:], chunk)
		next += size
	}
	if next != p.query_len {
		p.query_len = next
		palette_reset_list(p)
	}
}

palette_backspace :: proc(p: ^Palette) {
	if p == nil || !p.active {return}
	p.query_len = clamp(p.query_len, 0, len(p.query))
	if p.query_len == 0 {return}
	_, size := utf8.decode_last_rune_in_bytes(p.query[:p.query_len])
	p.query_len = 0 if size <= 0 || size > p.query_len else p.query_len - size
	palette_reset_list(p)
}

@(private)
palette_reset_list :: proc(p: ^Palette) {
	p.selected, p.scroll, p.drawn_y, p.drawn_px = 0, 0, 0, 0
	p.browsing, p.viewport, p.count = false, {}, 0
	p.count_pending = true
}

// A wheel packet can share the event batch with Cmd/Ctrl-K or a query
// change. Claim that gesture before paint, even for a one-packet flick.
// The shortcut panel searches command IDs as well as display text.
@(private)
palette_wheel_count :: proc(e: ^Editor, p: ^Palette) {
	if !p.count_pending || p.binding {return}
	if p.query_len == 0 {
		p.count = min(len(pref.Key_Command), PALETTE_MAX_ITEMS)
	} else if p == &e.shortcuts.panel {
		_, p.count = shortcut_matches(e)
	} else {
		_, p.count = palette_search(p, command_items(e))
	}
	p.count_pending = false
}

palette_move :: proc(p: ^Palette, items: []Palette_Item, delta: int) {
	if p == nil || !p.active || delta == 0 {return}
	matches, count := palette_search(p, items)
	visible := min(count, p.visible if p.visible > 0 else PALETTE_VISIBLE_MAX)
	dir := 1 if delta > 0 else -1
	if p.browsing && p.selected < 0 {
		// Start on a full row of the last painted page. Revealing a
		// clipped top row would scroll backwards on Down.
		start := (p.drawn_y + int(p.drawn_px != 0) + PALETTE_ROW_H - 1) / PALETTE_ROW_H
		if dir < 0 {start = p.scroll + visible - 1}
		palette_jump(p, items, matches[:count], start, dir, visible)
		return
	}
	p.browsing = false
	if !sync_selection(p, items, matches[:count], visible, reveal = false) {return}
	for _ in 0 ..< abs(delta) {
		idx := p.selected
		for _ in 0 ..< count {
			idx = (idx + dir + count) % count
			if items[matches[idx].index].enabled {
				p.selected = idx
				break
			}
		}
	}
	clamp_scroll(p, count, visible)
}

palette_choose :: proc(p: ^Palette, items: []Palette_Item) -> (Action, bool) {
	if p == nil || !p.active {return {}, false}
	matches, count := palette_search(p, items)
	if p.browsing &&
	   (p.selected < 0 ||
			   p.selected >= count ||
			   !items[matches[p.selected].index].enabled) {return {}, false}
	if !sync_selection(p, items, matches[:count], min(count, PALETTE_VISIBLE_MAX)) {
		return {}, false
	}
	item := items[matches[p.selected].index]
	return item.action, item.enabled
}

@(private)
palette_layout :: proc(c: ^Canvas, match_count: int) -> Palette_Layout {
	cw := c.w if c != nil && c.w > 0 else 1440
	ch := c.h if c != nil && c.h > 0 else 900
	w := min(PALETTE_WIDTH, max(280, cw - 32))
	x := max(0, (cw - w) / 2)
	y := clamp(ch / 7, 56, 128)
	max_rows := clamp(
		(ch - y - PALETTE_INPUT_H - PALETTE_FOOTER_H - 36) / PALETTE_ROW_H,
		1,
		PALETTE_VISIBLE_MAX,
	)
	visible := min(match_count, max_rows)
	rows_h := max_rows * PALETTE_ROW_H
	total_h := 1 + PALETTE_INPUT_H + 1 + rows_h + 1 + PALETTE_FOOTER_H + 1
	input := Box{x + 1, y + 1, w - 2, PALETTE_INPUT_H}
	list := Box{x + 1, input.y + input.h + 1, w - 2, rows_h}
	footer := Box{x + 1, list.y + list.h + 1, w - 2, PALETTE_FOOTER_H}
	return {{x, y, w, total_h}, input, list, footer, visible}
}

palette_draw :: proc(c: ^Canvas, p: ^Palette, items: []Palette_Item, a: ^Action) {
	if p == nil || !p.active {return}
	if a != nil {a^ = {}}
	if c == nil {return}

	matches, count := palette_search(p, items)
	lay := palette_layout(c, count)
	p.visible, p.count = lay.visible, count
	if !p.browsing {sync_selection(p, items, matches[:count], lay.visible)}
	// Hit-test the frame the user saw, even if a wheel animation would
	// otherwise advance under the pointer before this press is dispatched.
	if c.pressed && p.browsing && !p.viewport.dragging && over(c, lay.list) {
		scroll_direct(&p.viewport, p.viewport.painted, count * PALETTE_ROW_H - lay.list.h)
	}
	p.viewport.paint_scale = c.scale
	bar := palette_position(p, lay, count, s.GetTicks())
	y, extra_px := scroll_pixels(p.viewport.offset, c.scale)
	partial := y % PALETTE_ROW_H
	clipped := partial != 0 || extra_px != 0
	changed := y != p.drawn_y || extra_px != p.drawn_px
	p.drawn_y, p.drawn_px, p.scroll = y, extra_px, y / PALETTE_ROW_H
	has_enabled := sync_selection(p, items, matches[:count], lay.visible, reveal = false)
	p.count_pending = false
	pointer := p.mouse_primed && (c.mx != p.last_mx || c.my != p.last_my)
	p.last_mx, p.last_my, p.mouse_primed = c.mx, c.my, true
	// Wheel motion is a viewport gesture. A stationary pointer must not
	// steal the keyboard's selection after an arrow, search or page jump.
	if !p.binding && !p.viewport.dragging && over(c, lay.list) && !over(c, bar.track) {
		rank := (c.my - lay.list.y + y) / PALETTE_ROW_H
		if rank >= 0 && rank < count {
			item := items[matches[rank].index]
			if item.enabled && a != nil {a^ = item.action}
			if pointer || p.browsing && changed {
				// Hover can target the exposed edge of a row. Never treat
				// that as a keyboard request to reveal the entire row.
				if pointer && clipped {p.browsing = true}
				if item.enabled {
					p.selected, has_enabled = rank, true
				} else if p.browsing {
					p.selected, has_enabled = -1, false
				}
			}
		}
	}
	if c.renderer == nil {return}

	shade(c, {0, HEADER, c.w, c.h - HEADER - FOOT}, c.theme.line, 112)
	fill(c, lay.panel, c.theme.bg)
	outline(c, lay.panel, c.theme.rule)

	// Search input with left focus bar, caret, and match count.
	fill(c, lay.input, c.theme.strip)
	fill(c, {lay.input.x, lay.input.y, 2, lay.input.h}, c.theme.accent)
	right_edge := lay.input.x + lay.input.w - 16
	count_x := right_edge - 74
	label(c, {count_x, lay.input.y, 49, lay.input.h}, "Matches", c.theme.soft, .Small)
	figures(
		c,
		{right_edge - 21, lay.input.y, 21, lay.input.h},
		fmt.tprintf("%d", count),
		c.theme.dim,
	)

	icon(
		c,
		{lay.input.x + 7, lay.input.y, 24, lay.input.h},
		.Command when ODIN_OS == .Darwin else .Search,
		c.theme.accent,
	)
	qx := lay.input.x + 37
	q_max := max(0, count_x - 10 - qx)
	query := palette_query(p)
	if p.binding && p.target >= 0 && p.target < len(items) {
		label(
			c,
			{qx, lay.input.y, q_max, lay.input.h},
			fmt.tprintf("Press shortcut for %s", items[p.target].title),
			c.theme.accent,
			.Bold,
		)
	} else if query == "" {
		fill(c, {qx, lay.input.y + 7, 2, lay.input.h - 14}, c.theme.accent)
		label(
			c,
			{qx + 6, lay.input.y, max(0, q_max - 6), lay.input.h},
			"Search commands and shortcuts",
			c.theme.soft,
			.Body,
		)
	} else {
		label(c, {qx, lay.input.y, q_max, lay.input.h}, query, c.theme.fg, .Body)
		qw := min(measure_width(c, .Body, query), max(0, q_max - 2))
		fill(c, {qx + qw + 1, lay.input.y + 7, 2, lay.input.h - 14}, c.theme.accent)
	}

	// Result rows or empty state.
	has_scroll := count > lay.visible && lay.visible > 0
	symbols := palette_symbols(c)
	if count == 0 {
		label(
			c,
			{lay.list.x + 12, lay.list.y, lay.list.w - 24, PALETTE_ROW_H},
			"No matching commands",
			c.theme.dim,
			.Caption,
		)
	} else {
		clip := list_clip(c, lay.list, clipped, y, extra_px)
		for i in 0 ..< lay.visible + int(clipped) {
			rank_idx := p.scroll + i
			if rank_idx >= count {break}
			item := items[matches[rank_idx].index]
			row := Box {
				lay.list.x,
				lay.list.y + i * PALETTE_ROW_H - partial,
				lay.list.w,
				PALETTE_ROW_H,
			}
			selected := has_enabled && rank_idx == p.selected && item.enabled
			if selected {
				fill(c, row, c.theme.focus)
				fill(c, {row.x, row.y, 2, row.h}, c.theme.accent)
			}
			label(
				c,
				{row.x + 12, row.y, 74, row.h},
				item.group,
				c.theme.dim if selected else c.theme.soft,
				.Small,
			)
			key_w := 0
			if item.shortcut != "" {
				key_col: u32 =
					c.theme.fg if selected else (c.theme.dim if item.enabled else c.theme.soft)
				key_w = palette_shortcut(c, row, right_edge, item.shortcut, key_col, symbols)
			}
			title_x := row.x + 94
			title_end := right_edge - key_w - 10 if key_w > 0 else right_edge
			label(
				c,
				{title_x, row.y, max(0, title_end - title_x), row.h},
				item.title,
				c.theme.fg if item.enabled else c.theme.soft,
				.Body,
			)
		}
		restore_rows(c, clip)
		if has_scroll {draw_scroll_bar(c, bar, p.viewport.dragging)}
	}

	fill(c, {lay.input.x, lay.input.y + lay.input.h, lay.input.w, 1}, c.theme.rule)
	palette_footer(c, p, lay.footer, symbols)
}

// SIG_FONT may override the bundled Inter collection. Preserve the plain
// shortcut spelling when that font lacks the macOS modifier glyphs.
@(private)
palette_symbols :: proc(c: ^Canvas) -> bool {
	if ODIN_OS != .Darwin {return false}
	for ch in "⌥⇧⌘↩" {
		if !ttf.FontHasGlyph(c.fonts[.Body], u32(ch)) {return false}
	}
	return true
}

// Change only the displayed label. Search still matches the words used by
// the command catalog and profiles, including "Cmd Shift" and "Alt".
@(private)
palette_key_parts :: proc(shortcut: string) -> (mods, key: string) {
	space := strings.last_index_byte(shortcut, ' ')
	if space < 0 {return "", shortcut}
	chord, ok := pref.parse_chord(shortcut)
	if !ok {return "", shortcut}
	// Same modifier mask as the shortcut lookup, in macOS display order.
	symbols := [8]string{"", "⌘", "⇧", "⇧⌘", "⌥", "⌥⌘", "⌥⇧", "⌥⇧⌘"}
	return symbols[transmute(u8)chord.mod], shortcut[space + 1:]
}

@(private)
palette_shortcut :: proc(
	c: ^Canvas,
	row: Box,
	right: int,
	shortcut: string,
	ink: u32,
	symbols: bool,
) -> int {
	if !symbols {
		w := min(caption_width(c, .Small, shortcut), 132)
		label(c, {right - w, row.y, w, row.h}, shortcut, ink, .Small)
		return w
	}
	mods, key := palette_key_parts(shortcut)
	// A single-letter key gets the same column regardless of its advance.
	w := 12 if len(key) == 1 else min(caption_width(c, .Body, key), 80)
	label(c, {right - w, row.y, w, row.h}, key, ink, .Body, true)
	if mods == "" {return w}
	mw := caption_width(c, .Body, mods)
	label(c, {right - w - mw - 2, row.y, mw, row.h}, mods, ink, .Body)
	return mw + w + 2
}

@(private)
palette_footer :: proc(c: ^Canvas, p: ^Palette, b: Box, symbols: bool) {
	fill(c, {b.x, b.y - 1, b.w, 1}, c.theme.rule)
	fill(c, b, c.theme.strip)
	if p.feedback_n > 0 {
		fitted_label(
			c,
			{b.x + 12, b.y, b.w - 24, b.h},
			string(p.feedback[:p.feedback_n]),
			c.theme.warn if p.problem else c.theme.positive,
			.Small,
		)
		return
	}
	hint :: proc(c: ^Canvas, b: Box, x: int, key, action: string) {
		w := caption_width(c, .Body, key)
		label(c, {b.x + x, b.y, w, b.h}, key, c.theme.fg, .Body)
		label(c, {b.x + x + w + 6, b.y, b.w - x - w - 12, b.h}, action, c.theme.dim, .Small)
	}
	enter := "↩" if symbols else "Enter"
	if p.binding {
		hint(c, b, 12, "Delete", "Clear")
		hint(c, b, 156, enter, "Restore default")
		hint(c, b, b.w - 80, "Esc", "Cancel")
	} else {
		hint(c, b, 12, "↑ ↓", "Move")
		hint(c, b, 130, enter, "Run")
		hint(c, b, 238, "⌘↩" if symbols else PRIMARY + "Enter", "Set shortcut")
		hint(c, b, b.w - 80, "Esc", "Close")
	}
}

@(private)
clamp_scroll :: proc(p: ^Palette, count, visible: int) {
	if count <= 0 || visible <= 0 {
		p.scroll, p.viewport = 0, {}
		return
	}
	rows_reveal(
		{{h = visible * PALETTE_ROW_H}, PALETTE_ROW_H, count, &p.scroll, &p.viewport},
		p.selected,
	)
}

@(private)
sync_selection :: proc(
	p: ^Palette,
	items: []Palette_Item,
	matches: []Palette_Match,
	visible: int,
	reveal := true,
) -> bool {
	count := len(matches)
	if count == 0 {
		palette_reset_list(p)
		return false
	}
	if p.browsing {
		if p.selected < p.scroll ||
		   p.selected >= count ||
		   p.selected * PALETTE_ROW_H >=
			   p.drawn_y + int(p.drawn_px != 0) + visible * PALETTE_ROW_H ||
		   !items[matches[p.selected].index].enabled {
			p.selected = -1
			return false
		}
		return true
	}
	p.selected = clamp(p.selected, 0, count - 1)
	// Typing a disabled command's exact name must never run a fuzzy match.
	first := items[matches[0].index]
	if !first.enabled && strings.equal_fold(strings.trim_space(palette_query(p)), first.title) {
		p.selected, p.scroll, p.viewport = 0, 0, {}
		return false
	}
	if !items[matches[p.selected].index].enabled {
		found := -1
		for step in 1 ..< count {
			cand := (p.selected + step) % count
			if items[matches[cand].index].enabled {
				found = cand
				break
			}
		}
		if found < 0 {
			p.selected = 0
			p.scroll, p.viewport = 0, {}
			return false
		}
		p.selected = found
	}
	if reveal {clamp_scroll(p, count, visible)}
	return true
}

@(private = "file")
fold_rune :: proc(r: rune) -> rune {
	if r >= 'A' && r <= 'Z' {return r + ('a' - 'A')}
	if (r >= 0xC0 && r <= 0xD6) || (r >= 0xD8 && r <= 0xDE) {return r + 32}
	return r
}

@(private = "file")
is_sep :: proc(r: rune) -> bool {
	switch r {
	case ' ', '\t', '-', '_', '/', '.', ':', ',', '(', ')', '+', '·':
		return true
	}
	return false
}

@(private = "file")
fold_runes :: proc(src: string, out: []rune) -> int {
	n := 0
	for rest := src; len(rest) > 0 && n < len(out); {
		r, size := utf8.decode_rune_in_string(rest)
		if size <= 0 {break}
		rest = rest[size:]
		if r == utf8.RUNE_ERROR && size == 1 {continue}
		out[n] = fold_rune(r)
		n += 1
	}
	return n
}

@(private = "file")
is_word_start :: proc(text: []rune, i: int) -> bool {
	return i <= 0 || (is_sep(text[i - 1]) && !is_sep(text[i]))
}

@(private = "file")
is_word_end :: proc(text: []rune, i: int) -> bool {
	return i + 1 >= len(text) || is_sep(text[i + 1])
}

// Score one needle against one folded field. Higher is better:
// exact (6000) > prefix word (5000) > prefix (4400) > whole word (4000) >
// exact initials (3600) > word-prefix (3200) > substring (2000) > fuzzy (500+).
@(private = "file")
score_text :: proc(hay, needle: []rune) -> (score: int, pos: int, ok: bool) {
	nl, hl := len(needle), len(hay)
	if nl == 0 || nl > hl {return 0, 0, false}

	// Best contiguous match.
	best_s, best_p := -1, 0
	for i in 0 ..= hl - nl {
		eq := true
		for j in 0 ..< nl {
			if hay[i + j] != needle[j] {
				eq = false
				break
			}
		}
		if !eq {continue}
		end_ok := is_word_end(hay, i + nl - 1)
		s := 2000 - i * 10
		if i == 0 && nl == hl {
			s = 6000
		} else if i == 0 && end_ok {
			s = 5000
		} else if i == 0 {
			s = 4400
		} else if is_word_start(hay, i) {
			s = (4000 if end_ok else 3200) - i * 10
		}
		if s > best_s {
			best_s, best_p = s, i
			if s == 6000 {return s, 0, true}
		}
	}

	// Word-initials match (e.g. "pr" -> "Piano roll", "em" -> "Export MIDI").
	if nl >= 2 {
		starts: [32]int
		sc := 0
		for i in 0 ..< hl {
			if !is_sep(hay[i]) && is_word_start(hay, i) && sc < len(starts) {
				starts[sc] = i
				sc += 1
			}
		}
		for k := 0; k + nl <= sc; k += 1 {
			eq := true
			for j in 0 ..< nl {
				if hay[starts[k + j]] != needle[j] {
					eq = false
					break
				}
			}
			if eq {
				init_s := 3600 if k == 0 && nl == sc else (3400 if k == 0 else 2800 - k * 20)
				if best_s == 4400 && k == 0 && nl == sc {init_s = 4500}
				if init_s > best_s {best_s, best_p = init_s, starts[k]}
				break
			}
		}
	}
	if best_s >= 0 {return best_s, best_p, true}

	// Linear fuzzy subsequence preferring word starts and consecutive runs.
	qi, prev, fscore := 0, -2, 500
	for i in 0 ..< hl {
		if hay[i] != needle[qi] {continue}
		if i == prev + 1 {
			fscore += 40
		} else if is_word_start(hay, i) {
			fscore += 50
		} else {
			fscore += 5
		}
		if prev >= 0 {fscore -= min(20, i - prev - 1)} else {fscore -= min(20, i)}
		prev = i
		qi += 1
		if qi == nl {return max(1, fscore - hl), i, true}
	}
	return 0, 0, false
}

@(private = "file")
score_item :: proc(item: Palette_Item, query: []rune, tokens: [][]rune) -> (int, bool) {
	tbuf, kbuf: [128]rune
	gbuf, sbuf: [64]rune
	title := tbuf[:fold_runes(item.title, tbuf[:])]
	group := gbuf[:fold_runes(item.group, gbuf[:])]
	kw := kbuf[:fold_runes(item.keywords, kbuf[:])]
	shortcut := sbuf[:fold_runes(item.shortcut, sbuf[:])]

	// Single-token queries score directly without double-counting.
	if len(tokens) == 1 {
		tok := tokens[0]
		best, ok := -1, false
		if s, _, hit := score_text(title, tok); hit && s * 10 > best {best, ok = s * 10, true}
		if s, _, hit := score_text(group, tok); hit && s * 4 > best {best, ok = s * 4, true}
		if s, _, hit := score_text(kw, tok); hit && s * 4 > best {best, ok = s * 4, true}
		if s, _, hit := score_text(shortcut, tok); hit && s * 3 > best {best, ok = s * 3, true}
		if !ok {return 0, false}
		return best - len(title) * 2, true
	}

	// Multi-token queries require every token to match; exact title phrase ranks highest.
	sum := 0
	prev_pos := -1
	in_order := true
	for tok in tokens {
		best, hit := -1, false
		if s, pos, ok := score_text(title, tok); ok {
			if s * 10 > best {best, hit = s * 10, true}
			if in_order && pos >= prev_pos {prev_pos = pos} else {in_order = false}
		} else {
			in_order = false
		}
		if s, _, ok := score_text(group, tok); ok && s * 5 > best {best, hit = s * 5, true}
		if s, _, ok := score_text(kw, tok); ok && s * 4 > best {best, hit = s * 4, true}
		if s, _, ok := score_text(shortcut, tok); ok && s * 3 > best {best, hit = s * 3, true}
		if !hit {return 0, false}
		sum += best
	}

	phrase := 0
	if ps, _, pok := score_text(title, query); pok {
		phrase = ps * 15
	} else if ks, _, kok := score_text(kw, query); kok {
		phrase = ks * 4
	} else if ss, _, sok := score_text(shortcut, query); sok {
		phrase = ss * 3
	}
	return phrase + sum + (3000 if in_order else 0) - len(title) * 2, true
}

@(private)
palette_search :: proc(
	p: ^Palette,
	items: []Palette_Item,
) -> (
	matches: [PALETTE_MAX_ITEMS]Palette_Match,
	count: int,
) {
	n := min(len(items), PALETTE_MAX_ITEMS)
	if n == 0 {return}

	q_buf: [PALETTE_QUERY_MAX]rune
	ql := 0
	prev_space := true
	for rest := palette_query(p); len(rest) > 0 && ql < len(q_buf); {
		r, size := utf8.decode_rune_in_string(rest)
		if size <= 0 {break}
		rest = rest[size:]
		if r == utf8.RUNE_ERROR && size == 1 {continue}
		if r == ' ' || r == '\t' {
			if !prev_space {
				q_buf[ql] = ' '
				ql += 1
				prev_space = true
			}
			continue
		}
		q_buf[ql] = fold_rune(r)
		ql += 1
		prev_space = false
	}
	for ql > 0 && q_buf[ql - 1] == ' ' {ql -= 1}

	if ql == 0 {
		for i in 0 ..< n {matches[i] = {
				index = i,
			}}
		return matches, n
	}

	tok_slices: [16][]rune
	tok_count, start := 0, 0
	for i := 0; i <= ql && tok_count < len(tok_slices); i += 1 {
		if i == ql || q_buf[i] == ' ' {
			if i > start {
				tok_slices[tok_count] = q_buf[start:i]
				tok_count += 1
			}
			start = i + 1
		}
	}
	for i in 0 ..< n {
		if score, ok := score_item(items[i], q_buf[:ql], tok_slices[:tok_count]); ok {
			matches[count] = {
				index = i,
				score = score,
			}
			count += 1
		}
	}

	// Deterministic stable insertion sort: higher score first, then original index ascending.
	for i in 1 ..< count {
		cur := matches[i]
		j := i - 1
		for j >= 0 &&
		    (matches[j].score < cur.score ||
				    (matches[j].score == cur.score && matches[j].index > cur.index)) {
			matches[j + 1] = matches[j]
			j -= 1
		}
		matches[j + 1] = cur
	}
	return matches, count
}
