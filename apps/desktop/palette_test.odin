package main

import "../../src/model"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

@(private)
test_editor_commands :: proc() -> (e: Editor, p: model.Project) {
	p = model.Project {
		name        = "Search",
		tempo_milli = 120_000,
		tracks      = []model.Track{{id = "t0", name = "Main"}},
		patterns    = []model.Pattern{{id = "p0", name = "Pattern 1", length = 2 * model.BAR}},
		clips       = []model.Clip{{id = "c0", track = "t0", pattern = "p0", tick = 0}},
		samples     = []model.Sample {
			{id = "s0", name = "Tone.wav"},
			{id = "s1", name = "Bass.wav"},
		},
	}
	// Slice literals borrow this procedure's stack. Reindex and shortcut
	// dispatch use the project after return, throughout the test.
	p.tracks = slice.clone(p.tracks, context.temp_allocator)
	p.patterns = slice.clone(p.patterns, context.temp_allocator)
	p.clips = slice.clone(p.clips, context.temp_allocator)
	p.samples = slice.clone(p.samples, context.temp_allocator)
	e = Editor {
		device = true,
		bars   = 8,
		view   = .Steps,
	}
	return e, p
}

@(test)
palette_utf8_query_and_guards :: proc(t: ^testing.T) {
	items := []Palette_Item {
		{group = "File", title = "Open", action = {op = .Open}, enabled = true},
	}

	// Nil and inactive states are safe no-ops.
	palette_open(nil)
	palette_input(nil, "abc")
	palette_backspace(nil)
	palette_move(nil, items, 1)
	act, ok := palette_choose(nil, items)
	testing.expect(t, !ok && act.op == .None)

	p: Palette
	palette_input(&p, "abc")
	palette_backspace(&p)
	palette_move(&p, items, 1)
	act, ok = palette_choose(&p, items)
	testing.expect(t, !ok && act.op == .None && palette_query(&p) == "")

	// Open resets state; control bytes and invalid UTF-8 are ignored; backspace removes whole runes.
	palette_open(&p)
	raw := [6]byte{0x00, 'a', 0xff, 0x1b, 'b', 0x7f}
	palette_input(&p, string(raw[:]))
	palette_input(&p, "É🥁")
	testing.expect_value(t, palette_query(&p), "abÉ🥁")
	palette_backspace(&p)
	testing.expect_value(t, palette_query(&p), "abÉ")

	// Capacity bound never splits a multi-byte UTF-8 rune.
	palette_open(&p)
	palette_input(&p, strings.repeat("x", PALETTE_QUERY_MAX - 2, context.temp_allocator))
	palette_input(&p, "🥁z")
	testing.expect_value(t, len(palette_query(&p)), PALETTE_QUERY_MAX - 2)
	palette_input(&p, "é")
	testing.expect_value(t, len(palette_query(&p)), PALETTE_QUERY_MAX)
	testing.expect(t, utf8.valid_string(palette_query(&p)))
}

@(test)
palette_shortcut_labels :: proc(t: ^testing.T) {
	cases := [][3]string {
		{"Cmd Shift I", "⇧⌘", "I"},
		{"Cmd Alt I", "⌥⌘", "I"},
		{"Cmd Shift Alt 1", "⌥⇧⌘", "1"},
		{"Shift Space", "⇧", "Space"},
		{"Shift F12", "⇧", "F12"},
		{"Delete", "", "Delete"},
		{"Unknown key", "", "Unknown key"},
	}
	for parts in cases {
		mods, key := palette_key_parts(parts[0])
		testing.expect_value(t, mods, parts[1])
		testing.expect_value(t, key, parts[2])
	}
}

@(test)
palette_real_commands_and_ranking :: proc(t: ^testing.T) {
	e, proj := test_editor_commands()
	snap := Snapshot {
		project = &proj,
	}
	e.current = &snap
	reindex(&e.grid, &proj)
	defer delete(e.grid.rows)
	items := command_items(&e)

	// First-letter initials ("pr" -> Piano roll) rank ahead of "New/Open project",
	// and at bar 0 (Previous bar disabled) Enter chooses Piano roll directly.
	p: Palette
	palette_open(&p)
	palette_input(&p, "pr")
	m, c := palette_search(&p, items)
	testing.expect(t, c >= 4 && items[m[1].index].title == "Piano roll")
	act, ok := palette_choose(&p, items)
	testing.expect(t, ok && act.op == .View && act.delta == int(View.Roll) && p.active)

	// Other real catalogue initials, exact phrases, keywords, and disabled skipping.
	cases := [][2]string {
		{"iw", "Import WAV"},
		{"im", "Import MIDI"},
		{"qh", "Quantize halfway"},
		{"tk", "Typing keyboard"},
		{"cs", "Compare sounds"},
		{"export midi", "Export MIDI"},
		{"render", "Export mix"},
	}
	for tc in cases {
		palette_open(&p)
		palette_input(&p, tc[0])
		chosen, hit := palette_choose(&p, items)
		testing.expectf(t, hit, "expected match for %q", tc[0])
		matches, cnt := palette_search(&p, items)
		got_title := items[matches[0].index].title if cnt > 0 else ""
		testing.expectf(
			t,
			cnt > 0 && got_title == tc[1],
			"query %q: got %q, want %q",
			tc[0],
			got_title,
			tc[1],
		)
		testing.expect(t, chosen == items[matches[0].index].action)
	}
	// Keyword "bounce" ranks disabled "Export loop" first, so choose skips to enabled "Export mix".
	palette_open(&p)
	palette_input(&p, "bounce")
	act, ok = palette_choose(&p, items)
	testing.expect(t, ok && act.op == .Export)

	// Undo is disabled at undo_depth == 0 and cannot be chosen.
	palette_open(&p)
	palette_input(&p, "undo")
	act, ok = palette_choose(&p, items)
	testing.expect(t, !ok && act.op == .None)

	// Exact phrase > prefix > word-prefix > split-field; determinism & 128-item cap.
	phrase_items := []Palette_Item {
		{
			group = "File",
			title = "Export",
			keywords = "midi score",
			action = {op = .Export},
			enabled = true,
		},
		{
			group = "File",
			title = "Re-Export MIDI Track",
			action = {op = .ExportArea},
			enabled = true,
		},
		{group = "File", title = "Export MIDI Track", action = {op = .ExportMidi}, enabled = true},
		{group = "File", title = "Export MIDI", action = {op = .ImportMidi}, enabled = true},
	}
	palette_open(&p)
	palette_input(&p, "export midi")
	mp, cp := palette_search(&p, phrase_items)
	testing.expect_value(t, cp, 4)
	testing.expect_value(t, phrase_items[mp[0].index].title, "Export MIDI")
	testing.expect_value(t, phrase_items[mp[1].index].title, "Export MIDI Track")
	testing.expect_value(t, phrase_items[mp[2].index].title, "Re-Export MIDI Track")
	testing.expect_value(t, phrase_items[mp[3].index].title, "Export")

	many: [PALETTE_MAX_ITEMS + 10]Palette_Item
	for &it, i in many {
		it = {
			group = "Cmd",
			title = fmt.tprintf("Item %03d", i),
			action = {op = .Row, delta = i},
			enabled = true,
		}
	}
	palette_open(&p)
	ma, ca := palette_search(&p, many[:])
	mb, cb := palette_search(&p, many[:])
	testing.expect(t, ca == PALETTE_MAX_ITEMS && cb == PALETTE_MAX_ITEMS)
	for i in 0 ..< ca {testing.expect(t, ma[i] == mb[i])}
}

@(test)
palette_navigation_scroll_and_hit_test :: proc(t: ^testing.T) {
	items: [16]Palette_Item
	for &it, i in items {
		it = {
			group = "Cmd",
			title = fmt.tprintf("Action %02d", i),
			shortcut = fmt.tprintf("K%d", i),
			action = {op = .Track, row = i},
			enabled = i != 0 && i != 2 && i != 15,
		}
	}

	p: Palette
	palette_open(&p)
	act, ok := palette_choose(&p, items[:])
	testing.expect(t, ok && act.row == 1 && p.selected == 1 && p.scroll == 0)

	// Skip disabled row 2, wrap up past 0 and 15 to 14 with scroll, wrap down back to 1.
	palette_move(&p, items[:], 1)
	testing.expect_value(t, p.selected, 3)
	palette_move(&p, items[:], -1)
	palette_move(&p, items[:], -1)
	testing.expect(t, p.selected == 14 && p.scroll == 14 - PALETTE_VISIBLE_MAX + 1)
	palette_move(&p, items[:], 1)
	testing.expect(
		t,
		p.selected == 1 && p.selected >= p.scroll && p.selected < p.scroll + PALETTE_VISIBLE_MAX,
	)

	// Headless palette_draw hit testing (no SDL init): outside & disabled -> .None, enabled -> action.
	c := Canvas {
		w = 1440,
		h = 900,
	}
	lay := palette_layout(&c, len(items))
	testing.expect(t, lay.panel.w == PALETTE_WIDTH && PALETTE_ROW_H >= 26 && PALETTE_ROW_H <= 30)

	a := Action {
		op = .Play,
	}
	c.mx, c.my = 4, 4
	palette_draw(&c, &p, items[:], &a)
	testing.expect_value(t, a.op, Operation.None)

	// Row 2 is disabled (index 2 at scroll 1 -> visual row 1).
	c.mx, c.my = lay.list.x + 20, lay.list.y + (2 - p.scroll) * PALETTE_ROW_H + 6
	palette_draw(&c, &p, items[:], &a)
	testing.expect_value(t, a.op, Operation.None)

	// Move mouse to enabled row 4 -> returns action and selects it; stationary mouse yields to arrows.
	c.mx, c.my = lay.list.x + 20, lay.list.y + (4 - p.scroll) * PALETTE_ROW_H + 6
	palette_draw(&c, &p, items[:], &a)
	testing.expect(t, a.op == .Track && a.row == 4 && p.selected == 4)
	palette_move(&p, items[:], 1)
	testing.expect_value(t, p.selected, 5)
	palette_draw(&c, &p, items[:], &a)
	testing.expect_value(t, p.selected, 5)

	// No string retention after caller mutates backing slice.
	buf := [6]byte{'R', 'e', 'l', 'o', 'a', 'd'}
	tmp := [1]Palette_Item {
		{group = "File", title = string(buf[:]), action = {op = .Reload}, enabled = true},
	}
	palette_open(&p)
	palette_input(&p, "rel")
	act, ok = palette_choose(&p, tmp[:])
	testing.expect(t, ok && act.op == .Reload)
	for &b in buf {b = 'x'}
	act, ok = palette_choose(&p, tmp[:])
	testing.expect(t, !ok && palette_query(&p) == "rel")
}
