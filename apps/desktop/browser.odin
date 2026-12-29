package main

import "../../src/audio"
import lib "../../src/library"
import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:strings"
import "core:thread"
import s "vendor:sdl3"

// UI owns the filter and visible indices. A single worker scans or prepares
// one preview. Rapid navigation replaces the queued choice without starting
// another worker. No worker retains a pointer to a project or a UI snapshot.
Browser :: struct {
	library, searching, focused:    bool,
	adding:                         bool,
	choice:                         int,
	filter:                         Rename,
	dir:                            string,
	list:                           ^Sound_List,
	row, first, rows:               int,
	project_scroll, library_scroll: List_Scroll,
	rescan, audition, rebind:       bool,
	generation:                     u64,
	worker:                         ^thread.Thread,
	job:                            Sound_Job,
	collapsed_dirs:                 map[string]bool,
}

Browser_Row :: struct {
	is_dir:    bool,
	depth:     int,
	entry_idx: int,
	label:     string,
	path:      string,
}

Sound_List :: struct {
	arena:   vm.Arena,
	catalog: lib.Catalog,
	matches: []int,
	rows:    [dynamic]Browser_Row,
	count:   int,
}

Sound_Job :: struct {
	dir, path, err: string,
	generation:     u64,
	list:           ^Sound_List,
	preview:        Preview,
}

Browser_Op :: enum {
	Save,
	Search,
	Clear,
	Refresh,
	Hear,
	Use,
	Toggle_Dir,
	Pick_Folder,
}

@(private = "file")
release_list :: proc(list: ^Sound_List) {
	if list == nil {return}
	vm.arena_destroy(&list.arena)
	free(list)
}

@(private = "file")
load_sound :: proc(job: ^Sound_Job) {
	if job.list != nil {
		context.allocator = vm.arena_allocator(&job.list.arena)
		job.list.catalog, job.err = lib.scan(job.dir)
		job.list.matches = make([]int, len(job.list.catalog.entries))
		return
	}
	// Keep encoded bytes out of the long-lived preview slot.
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	raw, err := lib.read(job.dir, job.path)
	if err != "" {job.err = err; return}
	context.allocator = vm.arena_allocator(&job.preview.arena)
	job.preview.plan, job.err = audio.audition_bytes(raw, 60, RATE)
}

@(private = "file")
dir_ancestors_collapsed :: proc(b: ^Browser, dir_path: string) -> bool {
	if len(b.collapsed_dirs) == 0 || dir_path == "" {return false}
	cur := dir_path
	for {
		if b.collapsed_dirs[cur] {return true}
		slash := strings.last_index_byte(cur, '/')
		if slash < 0 {break}
		cur = cur[:slash]
	}
	return false
}

@(private)
filter_sounds :: proc(b: ^Browser) {
	b.library_scroll = {}
	b.row, b.first, b.audition = -1, 0, false
	b.generation += 1
	list := b.list
	if list == nil {return}
	alloc := vm.arena_allocator(&list.arena)
	if list.rows == nil {
		list.rows = make([dynamic]Browser_Row, 0, len(list.catalog.entries) + 32, alloc)
	} else {
		clear(&list.rows)
	}
	list.count = 0
	query := rename_text(&b.filter)
	if query != "" {
		// Searching shows flat instant matches across all subfolders.
		for item, i in list.catalog.entries {
			if lib.matches(item, query) {
				k := strings.last_index_byte(item.path, '/')
				name := item.path[k + 1:max(k + 1, len(item.path) - 4)]
				append(
					&list.rows,
					Browser_Row {
						is_dir = false,
						depth = 0,
						entry_idx = i,
						label = name,
						path = item.path,
					},
				)
				list.matches[list.count] = i
				list.count += 1
			}
		}
		return
	}

	// Build a collapsible folder tree from the sorted catalog entries!
	// Flat root-level files (no '/') emit depth 0 rows with zero folder headers.
	seen_dirs := make(map[string]bool, 32, context.temp_allocator)
	for item, i in list.catalog.entries {
		slash := strings.last_index_byte(item.path, '/')
		if slash >= 0 {
			dir_full := item.path[:slash]
			// Emit any unseen ancestor directory rows in order.
			pos := 0
			depth := 0
			for pos < len(dir_full) {
				next := strings.index_byte(dir_full[pos:], '/')
				end := len(dir_full) if next < 0 else pos + next
				prefix := dir_full[:end]
				parent := "" if pos == 0 else dir_full[:pos - 1]
				if !(prefix in seen_dirs) {
					seen_dirs[prefix] = true
					if !dir_ancestors_collapsed(b, parent) {
						append(
							&list.rows,
							Browser_Row {
								is_dir = true,
								depth = depth,
								entry_idx = -1,
								label = dir_full[pos:end],
								path = prefix,
							},
						)
					}
				}
				pos = end + 1
				depth += 1
			}
			if dir_ancestors_collapsed(b, dir_full) {continue}
			name := item.path[slash + 1:max(slash + 1, len(item.path) - 4)]
			append(
				&list.rows,
				Browser_Row {
					is_dir = false,
					depth = depth,
					entry_idx = i,
					label = name,
					path = item.path,
				},
			)
		} else {
			name := item.path[:max(0, len(item.path) - 4)]
			append(
				&list.rows,
				Browser_Row {
					is_dir = false,
					depth = 0,
					entry_idx = i,
					label = name,
					path = item.path,
				},
			)
		}
	}
	list.count = len(list.rows)
}

@(private)
browser_selected :: proc(b: ^Browser) -> string {
	if b.list == nil || b.row < 0 || b.row >= len(b.list.rows) {return ""}
	r := b.list.rows[b.row]
	if r.is_dir {return ""}
	return r.path
}

@(private)
browser_toggle_dir :: proc(b: ^Browser, row_idx: int) {
	if b.list == nil || row_idx < 0 || row_idx >= len(b.list.rows) {return}
	r := b.list.rows[row_idx]
	if !r.is_dir {return}
	if b.collapsed_dirs[r.path] {
		old_key := ""
		for k in b.collapsed_dirs {if k == r.path {old_key = k; break}}
		delete_key(&b.collapsed_dirs, r.path)
		if old_key != "" {delete(old_key)}
	} else {
		key := strings.clone(r.path)
		b.collapsed_dirs[key] = true
	}
	filter_sounds(b)
}

// Decode off-thread into a private arena. After joining, the UI moves its
// ownership into a vacant preview slot. The raw plan retains no allocator,
// and the four-slot mailbox stays available while decoding is in progress.
browser_tick :: proc(e: ^Editor) -> bool {
	b := &e.browser
	changed := false
	if b.worker != nil {
		if !thread.is_done(b.worker) {return false}
		thread.join(b.worker)
		thread.destroy(b.worker)
		b.worker = nil
		job := &b.job
		if job.list != nil {
			if job.err == "" {
				release_list(b.list)
				b.list = job.list
				filter_sounds(b)
			} else {
				release_list(job.list)
				notice(e, job.err, true)
			}
		} else {
			current := b.library && !e.swap.active && b.generation == job.generation
			if current && job.err == "" && e.device {
				e.preview_row = -1
				slot := vacant_preview(&e.rt.preview_slots)
				vm.arena_destroy(&slot.arena)
				slot.plan, slot.arena = job.preview.plan, job.preview.arena
				job.preview = {}
				publish_preview(&e.rt, slot)
			} else {
				vm.arena_destroy(&job.preview.arena)
				if current && job.err != "" {notice(e, job.err, true)}
			}
		}
		b.job = {}
		changed = true
	}
	if b.rebind {
		browser_close(e)
		return true
	}
	if !b.library || e.swap.active {return changed}
	if b.rescan {
		b.rescan, b.audition = false, false
		b.job = {
			dir  = b.dir,
			list = new(Sound_List),
		}
	} else if b.audition {
		b.audition = false
		path := browser_selected(b)
		if path == "" {return changed}
		if !e.device {notice(e, "No audio output available", true); return true}
		b.job = {
			dir        = b.dir,
			path       = path,
			generation = b.generation,
		}
	} else {return changed}
	b.worker = thread.create_and_start_with_poly_data(&b.job, load_sound)
	if b.worker == nil {
		release_list(b.job.list)
		vm.arena_destroy(&b.job.preview.arena)
		b.job = {}
		notice(e, "Cannot start sample library worker", true)
	}
	return true
}

browser_blur :: proc(e: ^Editor) {
	b := &e.browser
	if b.searching && e.window != nil {_ = s.StopTextInput(e.window)}
	b.searching, b.focused = false, false
	b.adding = false
	b.filter.selected = false
	b.audition = false
	b.generation += 1
}

browser_reset :: proc(e: ^Editor) {
	browser_blur(e)
	e.browser.library = false
	e.browser.filter = {}
	filter_sounds(&e.browser)
}

// A scan or preview can still borrow the old path. Retire it after the
// worker completes, without waiting in a Settings click handler.
browser_library_changed :: proc(e: ^Editor) {
	browser_reset(e)
	if e.browser.worker != nil {e.browser.rebind = true} else {browser_close(e)}
}

browser_close :: proc(e: ^Editor) {
	// SDL may already have destroyed the window at shutdown. Only release
	// owned resources here. Live project switches call browser_reset.
	b := &e.browser
	if b.worker != nil {
		thread.join(b.worker)
		thread.destroy(b.worker)
		release_list(b.job.list)
		vm.arena_destroy(&b.job.preview.arena)
	}
	release_list(b.list)
	delete(b.dir)
	for k in b.collapsed_dirs {delete(k)}
	delete(b.collapsed_dirs)
	b^ = {}
}

@(private = "file")
browser_focus :: proc(e: ^Editor) {
	b := &e.browser
	if !b.searching && e.window != nil {_ = s.StartTextInput(e.window)}
	b.searching, b.focused, b.filter.active = true, true, true
}

@(private = "file")
hear_library :: proc(e: ^Editor, row: int, reveal := true) {
	b := &e.browser
	if b.list == nil || b.list.count == 0 || b.rescan || b.job.list != nil {return}
	b.row = clamp(row, 0, b.list.count - 1)
	if reveal {
		if r := browser_dock_rows(e); r.v != nil {
			rows_reveal(r, b.row)
		} else {
			b.first = clamp(b.first, max(0, b.row - max(1, b.rows) + 1), b.row)
		}
	}
	b.generation += 1
	b.audition, b.focused = true, true
	browser_tick(e)
}

@(private = "file")
browser_convolver_open :: proc(e: ^Editor) -> bool {
	if e.mix.page != .Effect || e.current == nil {return false}
	ch := mix_channel(e)
	idx := mix_stage(e, &ch)
	return idx >= 0 && e.current.project.effects[idx].kind == "convolver"
}

@(private = "file")
use_sound :: proc(e: ^Editor) {
	b := &e.browser
	if b.list != nil && b.row >= 0 && b.row < len(b.list.rows) && b.list.rows[b.row].is_dir {
		browser_toggle_dir(b, b.row)
		return
	}
	path := browser_selected(b)
	if path == "" || b.job.list != nil || b.rescan {return}
	load_into_convolver := browser_convolver_open(e)
	id := fresh_id(
		e.current.project.samples,
		"ir" if load_into_convolver else "sample",
		e.current.revision,
	)
	args := encode(struct {
			path, id:          string,
			expected_revision: int,
		}{path, id, e.current.revision})
	if commit(e, "library_use", args, {library_dir = b.dir}) {
		if load_into_convolver {
			ch := mix_channel(e)
			if stage_idx := mix_stage(e, &ch);
			   stage_idx >= 0 && e.current.project.effects[stage_idx].kind == "convolver" {
				edit(e, encode(struct {
						op, id, asset: string,
					}{"effect.asset", e.current.project.effects[stage_idx].id, id}))
				notice(e, fmt.tprintf("Loaded IR %s into Convolver", path))
				return
			}
		}
		e.grid.row = max(0, len(e.grid.rows) - 1)
		e.first_sound = max(0, e.grid.row - max(1, e.sound_rows) + 1)
		browser_blur(e)
		b.library = false
		notice(e, fmt.tprintf("Added %s to project", path))
	}
}

@(private = "file")
save_sound :: proc(e: ^Editor) {
	p := e.current.project
	if e.grid.row < 0 || e.grid.row >= len(p.samples) {return}
	sample := p.samples[e.grid.row]
	if sample.kind != "" {notice(e, "The library stores WAV files"); return}
	filename := sample.name
	if len(filename) <= 4 ||
	   !strings.equal_fold(filename[len(filename) - 4:], ".wav") ||
	   strings.contains_any(filename, "/\\") ||
	   strings.has_prefix(filename, ".") {
		filename = fmt.tprintf("%s.wav", sample.id)
	}
	args := encode(struct {
		id, path:          string,
		expected_revision: int,
	}{sample.id, filename, e.current.revision})
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	if invoke(
		e.root,
		&e.report,
		"library_save",
		args,
		nil,
		&e.current.validated,
		{library_dir = e.browser.dir},
	) {
		notice(e, fmt.tprintf("Saved %s to library", filename))
	}
}

browser_action :: proc(e: ^Editor, a: Action) {
	if e.swap.active {return}
	b := &e.browser
	if b.rebind {notice(e, "Finishing previous library scan", true); return}
	if b.dir == "" {
		why: string
		b.dir, why = lib.user_root()
		if why != "" {notice(e, why, true); return}
		if b.dir == "" {notice(e, "Choose a sample library in Settings", true); return}
	}
	if a.op == .OpenLibrary {
		b.adding = false
		cancel_lists(e)
		if b.library {
			browser_blur(e)
			b.library = false
		} else {
			end_typing(e)
			b.library = true
			b.rescan = b.job.list == nil
			browser_focus(e)
			browser_tick(e)
		}
		return
	}
	if a.op != .BrowserAction {return}
	op := Browser_Op(a.delta)
	if !b.library {
		if op == .Save {save_sound(e)}
		return
	}
	switch op {
	case .Save:
	case .Search:
		browser_focus(e)
	case .Clear:
		b.filter = {}
		browser_focus(e)
		filter_sounds(b)
	case .Refresh:
		if b.job.list == nil {b.rescan = true; b.generation += 1; browser_tick(e)}
	case .Hear:
		hear_library(e, a.row, reveal = false)
	case .Use:
		use_sound(e)
	case .Toggle_Dir:
		browser_toggle_dir(b, a.row)
	case .Pick_Folder:
		if !show_dialog(e.window, .LibraryDir) {
			notice(e, "Could not open folder picker", true)
		}
	}
}

browser_text :: proc(e: ^Editor, text: string) {
	b := &e.browser
	if !b.library || !b.searching {return}
	rename_input(&b.filter, text)
	filter_sounds(b)
}

browser_key :: proc(e: ^Editor, event: s.KeyboardEvent) -> bool {
	b := &e.browser
	if e.swap.active || e.rename.active || e.drag.action.op != .None {return false}
	command := event.mod & (s.KMOD_CTRL | s.KMOD_GUI) != {}
	if b.adding && !command {return source_key(e, event)}
	if !b.library || !b.focused {return false}
	if is_library_shortcut(e, event) {
		if !event.repeat {dispatch(e, {op = .OpenLibrary})}
		return true
	}
	if command {
		switch event.key {
		case s.K_A:
			browser_focus(e)
			b.filter.selected = true
			return true
		case s.K_V:
			if !event.repeat && e.window != nil {
				if clip := s.GetClipboardText(); clip != nil {
					defer s.free(clip)
					browser_focus(e)
					browser_text(e, string(cstring(clip)))
				}
			}
			return true
		case s.K_C, s.K_X, s.K_B, s.K_UP, s.K_DOWN, s.K_LEFT, s.K_RIGHT:
			// Text focus must not route editing shortcuts to selected notes.
			return true
		case:
			browser_blur(e)
			return false
		}
	}
	switch event.key {
	case s.K_ESCAPE:
		if b.filter.buf_len > 0 {
			browser_action(e, {op = .BrowserAction, delta = int(Browser_Op.Clear)})
		} else {browser_action(e, {op = .OpenLibrary})}
	case s.K_UP, s.K_DOWN, s.K_PAGEUP, s.K_PAGEDOWN:
		delta := 1 if event.key == s.K_DOWN || event.key == s.K_PAGEDOWN else -1
		if event.key == s.K_PAGEUP || event.key == s.K_PAGEDOWN {delta *= max(1, b.rows)}
		hear_library(e, rows_key_target(browser_dock_rows(e), b.row, delta))
	case s.K_HOME:
		hear_library(e, 0)
	case s.K_END:
		if b.list != nil {hear_library(e, b.list.count - 1)}
	case s.K_RETURN, s.K_KP_ENTER:
		if !event.repeat {
			if b.row < 0 {hear_library(e, 0)} else {use_sound(e)}
		}
	case s.K_DELETE:
		if b.filter.selected {rename_backspace(&b.filter); filter_sounds(b)}
	case s.K_BACKSPACE:
		rename_backspace(&b.filter)
		filter_sounds(b)
	case:
		return b.searching
	}
	return true
}

browser_wheel :: proc(e: ^Editor, direction: int) {
	cancel_lists(e)
	b := &e.browser
	if b.library && !e.swap.active {
		if b.list != nil {b.first = clamp(b.first - direction, 0, max(0, b.list.count - b.rows))}
	} else {
		e.first_sound = clamp(
			e.first_sound - direction,
			0,
			max(0, len(e.current.project.samples) - e.sound_rows),
		)
	}
}

@(private)
SOUND_HEIGHT :: 24

@(private)
sound_button :: proc(
	c: ^Canvas,
	b: Box,
	i: Icon,
	title: string,
	enabled: bool,
	primary := false,
) -> bool {
	hot := enabled && over(c, b)
	bg := c.theme.hover if hot else c.theme.panel
	fg := c.theme.fg if hot else (c.theme.dim if enabled else c.theme.disabled)
	if primary && enabled {
		bg, fg = c.theme.fg if hot else c.theme.accent, c.theme.ink
	}
	if hot && c.pressed {bg, fg = c.theme.armed, c.theme.fg}
	fill(c, b, bg)
	text := b
	if b.w >= 68 {
		left := max(2, (b.w - 68) / 2)
		icon(c, {b.x + left, b.y, 21, b.h}, i, fg)
		text.x += left + 21
		text.w -= 2 * left + 21
	}
	label(c, text, title, fg, .Caption, true)
	return hot
}

draw_sounds :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	b := &e.browser
	fill(c, {0, 0, c.w, c.h}, c.theme.strip)
	if c.h < 35 || c.w < 90 {return}
	footer := c.h - 32
	fill(c, {0, footer, c.w, 32}, c.theme.bg)
	fill(c, {0, footer, c.w, 1}, c.theme.line)
	if b.library && !e.swap.active {
		draw_library(c, e, a, footer)
		return
	}

	p := e.current.project
	n := len(p.samples)
	if (b.adding || n == 0) && !e.swap.active {
		draw_source_menu(c, e, a)
		return
	}
	r := browser_rows(e, {0, 0, c.w, c.h})
	if r.v == nil {return}
	e.sound_rows = max(1, r.view.h / SOUND_HEIGHT)
	d := rows_begin(c, r)
	for i in d.first ..< d.end {
		y := d.y + (i - d.first) * SOUND_HEIGHT
		row := Box{0, y, d.w, SOUND_HEIGHT}
		hot := over(c, row)
		selected := e.grid.row == i
		if e.swap.active {selected = i == (e.swap.target if e.swap.selected_b else e.swap.source)}
		color := sample_color(c, i)
		if i % 2 == 0 {fill(c, row, c.theme.panel)}
		if hot {fill(c, row, c.theme.focus)}
		if selected {
			fill(c, row, tint(c.theme.focus, color, 14))
			fill(c, {0, y + 2, 2, row.h - 4}, color)
		}
		if hot {a^ = {
				op    = .CompareSound if e.swap.active else .Preview,
				row   = i,
				delta = 60,
			}}
		number := fmt.tprintf("%02d", i + 1)
		if e.swap.active && (i == e.swap.source || i == e.swap.target) {
			number = "A" if i == e.swap.source else "B"
		}
		if hot && !e.swap.active && p.samples[i].kind != model.SOUND_MIDI {
			icon(c, {4, y, 24, row.h}, .Play, c.theme.accent)
		} else {
			label(c, {3, y, 26, row.h}, number, color if selected else c.theme.soft, .Small, true)
		}
		width := clamp(d.w / 4, 34, 100)
		label(
			c,
			{32, y, d.w - width - 48, row.h},
			sample_name(p.samples[i].name),
			c.theme.fg if selected || hot else c.theme.dim,
			.Bold if selected else .Body,
		)
		voice_mark(
			c,
			e,
			i,
			{d.w - width - 10, y + 2, width, 20},
			color if selected || hot else tint(c.theme.soft, color, 50),
		)
	}
	rows_end(c, r, d)
	y := footer + 4
	if e.swap.active {
		half := (c.w - 12) / 2
		if sound_button(c, {4, y, half, 24}, .Close, "Cancel", true) {a^ = {
				op = .CancelSwap,
			}}
		if sound_button(
			c,
			{8 + half, y, half, 24},
			.Check,
			"Keep B",
			e.swap.selected_b,
			true,
		) {a^ = {
				op = .UseSound,
			}}
		return
	}
	width := (c.w - 14) / 3
	if sound_button(c, {4, y, width, 24}, .Plus, "Import", true) {a^ = {
			op = .Import,
		}}
	if sound_button(c, {7 + width, y, width, 24}, .Swap, "Swap", can_swap(e)) {a^ = {
			op = .Swap,
		}}
	if sound_button(
		c,
		{10 + 2 * width, y, c.w - 14 - 2 * width, 24},
		.Export,
		"Save",
		n > 0 && p.samples[e.grid.row].kind == "",
	) {
		a^ = {
			op    = .BrowserAction,
			delta = int(Browser_Op.Save),
		}
	}
}

@(private = "file")
draw_library :: proc(c: ^Canvas, e: ^Editor, a: ^Action, footer: int) {
	b := &e.browser
	scanning := b.rescan || b.job.list != nil
	if footer <= 33 {return}
	search := Box{5, 4, max(40, c.w - 65), 25}
	fill(c, search, c.theme.focus if over(c, search) || b.searching else c.theme.bg)
	if b.searching {fill(c, {search.x, search.y + search.h - 1, search.w, 1}, c.theme.accent)}
	icon(c, {6, 4, 24, 24}, .Search, c.theme.accent if b.searching else c.theme.soft)
	text := rename_text(&b.filter)
	field := Box{31, 4, max(10, search.w - 50), 24}
	if b.filter.selected {fill(c, field, c.theme.armed)}
	label(
		c,
		field,
		text if text != "" else "Search folders & WAVs",
		c.theme.fg if text != "" else c.theme.soft,
		.Body,
	)
	if over(c, search) {a^ = {
			op    = .BrowserAction,
			delta = int(Browser_Op.Search),
		}}
	if text != "" && tool(c, {search.x + search.w - 22, 5, 21, 22}, .Close) {
		a^ = {
			op    = .BrowserAction,
			delta = int(Browser_Op.Clear),
		}
	}
	if tool(c, {c.w - 56, 4, 26, 24}, .Folder, false, !scanning) {a^ = {
			op    = .BrowserAction,
			delta = int(Browser_Op.Pick_Folder),
		}}
	if tool(c, {c.w - 29, 4, 26, 24}, .Redo, false, !scanning) {a^ = {
			op    = .BrowserAction,
			delta = int(Browser_Op.Refresh),
		}}
	r := browser_rows(e, {0, 0, c.w, c.h})
	if r.v == nil {return}
	n := r.count
	b.rows = max(1, r.view.h / SOUND_HEIGHT)
	d := rows_begin(c, r)
	for i in d.first ..< d.end {
		br: Browser_Row
		if i < len(b.list.rows) {
			br = b.list.rows[i]
		} else if i < len(b.list.matches) {
			mi := b.list.matches[i]
			br = {
				entry_idx = mi,
				label     = b.list.catalog.entries[mi].path,
				path      = b.list.catalog.entries[mi].path,
			}
		} else {
			continue
		}
		y := d.y + (i - d.first) * SOUND_HEIGHT
		row := Box{0, y, d.w, SOUND_HEIGHT}
		hot, selected := over(c, row), i == b.row
		if i % 2 == 0 {fill(c, row, c.theme.panel)}
		if hot || selected {fill(c, row, c.theme.rule if selected else c.theme.focus)}
		if selected {fill(c, {0, y + 2, 2, row.h - 4}, c.theme.accent)}
		indent := min(br.depth * 12, max(0, d.w - 80))
		if br.is_dir {
			if hot {a^ = {
					op    = .BrowserAction,
					delta = int(Browser_Op.Toggle_Dir),
					row   = i,
				}}
			collapsed := b.collapsed_dirs[br.path]
			icon(
				c,
				{4 + indent, y, 22, row.h},
				.Right if collapsed else .Down,
				c.theme.accent if hot || selected else c.theme.dim,
			)
			icon(
				c,
				{22 + indent, y, 20, row.h},
				.Folder,
				c.theme.accent if !collapsed else c.theme.soft,
			)
			fitted_label(
				c,
				{44 + indent, y, max(20, d.w - 50 - indent), row.h},
				br.label,
				c.theme.fg if hot || selected || !collapsed else c.theme.dim,
				.Bold,
			)
		} else {
			if hot {a^ = {
					op    = .BrowserAction,
					delta = int(Browser_Op.Hear),
					row   = i,
				}}
			icon(
				c,
				{4 + indent, y, 24, row.h},
				.Play if hot || selected else .Sample,
				c.theme.accent if hot || selected else c.theme.soft,
			)
			item := b.list.catalog.entries[br.entry_idx]
			suffix := fmt.tprintf("%d KB", max(1, item.bytes / 1024))
			if text != "" {
				if k := strings.last_index_byte(item.path, '/'); k >= 0 {suffix = item.path[:k]}
			}
			width := clamp(d.w / 4, 40, 92)
			fitted_label(
				c,
				{28 + indent, y, max(20, d.w - 40 - indent - width), row.h},
				br.label,
				c.theme.fg if selected || hot else c.theme.dim,
				.Body,
			)
			label(c, {d.w - 8 - width, y, width, row.h}, suffix, c.theme.soft, .Small, true)
		}
	}
	rows_end(c, r, d)
	if n == 0 && footer >= 62 {
		message := "Click Folder icon to choose samples"
		if scanning {message = "Scanning…"} else if text != "" {message = "No matches"}
		label(c, {5, 33, c.w - 10, footer - 33}, message, c.theme.dim, .Body, true)
	}
	total_files := len(b.list.catalog.entries) if b.list != nil else 0
	count := fmt.tprintf("%d sounds", total_files)
	if total_files == 1 {count = "1 sound"}
	if b.list != nil &&
	   b.list.catalog.truncated {count = fmt.tprintf("%d · partial", total_files)}
	label(c, {10, footer + 3, c.w - 98, 26}, count, c.theme.dim, .Small)
	can_use := b.row >= 0 && b.row < n && (b.row >= len(b.list.rows) || !b.list.rows[b.row].is_dir)
	btn_title := "Load IR" if browser_convolver_open(e) else "Add"
	if sound_button(c, {c.w - 84, footer + 4, 80, 24}, .Plus, btn_title, can_use, true) {
		a^ = {
			op    = .BrowserAction,
			delta = int(Browser_Op.Use),
		}
	}
}

browser_help :: proc(a: Action) -> string {
	if a.op ==
	   .OpenLibrary {return "Switch between project samples and the library   ·   Cmd / Ctrl Shift B"}
	switch Browser_Op(a.delta) {
	case .Save:
		return "Save the selected project WAV to your shared sample library"
	case .Search:
		return "Type to filter paths   ·   Up / Down to audition   ·   Enter to add"
	case .Clear:
		return "Clear the library search"
	case .Refresh:
		return "Rescan the sample library"
	case .Hear:
		return "Audition without editing   ·   Enter to copy this WAV into the project"
	case .Use:
		return "Load into open Convolver or copy into project   ·   Enter"
	case .Toggle_Dir:
		return "Expand or collapse this folder"
	case .Pick_Folder:
		return "Choose sample / impulse response root folder"
	}
	return ""
}
