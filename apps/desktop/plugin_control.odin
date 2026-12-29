package main

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:sync"
import s "vendor:sdl3"

Plugin_Cmd :: enum {
	Close,
	Refresh,
	Search,
	Clear,
	Select,
	Open,
	Class,
	LoadState,
	OpenEditor,
	UseEdits,
	SaveState,
	Param,
	Slider,
	Number,
	Default,
	Input,
	Track,
	Scope,
	Print,
	Stem,
	FreezeLane,
	SourcePrint,
	Key,
	Duration,
	Live,
	Record,
	Listen,
	Bypass,
	Octave,
	Preview,
	Add,
	Cancel,
	PresetToggle,
	PresetSearch,
	PresetClear,
	PresetSelect,
	PresetCapture,
	PresetEdit,
	PresetDelete,
	PresetLink,
	PresetRecall,
	PresetBack,
	PresetAccept,
	PresetTrack,
	PresetName,
}

PLUGIN_WIDTH :: 860
PLUGIN_HEIGHT :: 546
PLUGIN_SPLIT :: 276

@(private)
plugin_panel :: proc(c: ^Canvas) -> Box {
	return {(c.w - PLUGIN_WIDTH) / 2, (c.h - PLUGIN_HEIGHT) / 2, PLUGIN_WIDTH, PLUGIN_HEIGHT}
}

@(private)
plugin_track :: proc(c: ^Canvas, row: int) -> Box {
	panel := plugin_panel(c)
	return {panel.x + PLUGIN_SPLIT + 222, panel.y + 126 + row * 31, 214, 30}
}

@(private)
plugin_focus :: proc(e: ^Editor, controls: bool) {
	b := &e.plugin
	b.controls = controls && plugin_ready(b)
	if !b.controls {monitor_stop(e)}
	b.number = {}
	b.dragging = false
	b.status = {}
}

@(private)
plugin_move :: proc(e: ^Editor, controls: bool, delta: int, reveal := true) {
	b := &e.plugin
	plugin_focus(e, controls)
	row := b.params.row if b.controls else b.files.row
	plugin_select(b, b.controls, row + delta, reveal)
}

@(private)
plugin_class :: proc(e: ^Editor, dir: int) {
	b := &e.plugin
	if !plugin_ready(b) {return}
	r := &b.page.reply
	if len(r.classes) <= 1 {return}
	for entry, i in r.classes {
		if entry.id == r.id {
			next := (i + len(r.classes) + dir) % len(r.classes)
			plugin_inspect(e, r.classes[next].id)
			return
		}
	}
}

@(private)
plugin_number :: proc(e: ^Editor) {
	b := &e.plugin
	i := plugin_index(&b.params)
	if i < 0 || !plugin_ready(b) || !b.page.reply.parameters[i].writable {return}
	if live := monitor_view(e); live.active && !live.audition {monitor_panic(e)}
	b.number = {
		active   = true,
		selected = true,
		row      = i,
	}
	b.number.buf_len = copy(b.number.buf[:], fmt.tprintf("%.12g", b.values[i]))
}

@(private)
plugin_number_done :: proc(b: ^Plugin_Browser) -> bool {
	if !b.number.active {return true}
	i := b.number.row
	v, ok := strconv.parse_f64(rename_text(&b.number))
	p := b.page.reply.parameters[i]
	if !ok || math.is_nan(v) || v < p.min || v > p.max {
		notice(&b.status, fmt.tprintf("Enter a value from %g to %g", p.min, p.max), true)
		return false
	}
	plugin_set(b, i, v)
	b.number = {}
	return true
}

plugin_text :: proc(e: ^Editor, text: string) {
	b := &e.plugin
	if !b.active || b.job != nil || b.dragging || b.choosing {return}
	if b.bank.mode != .Closed {preset_text(e, text); return}
	if b.number.active {rename_input(&b.number, text); return}
	if live := monitor_view(e); live.active && !live.audition {return}
	if b.controls && text == " " && b.params.query.buf_len == 0 {return}
	list := &b.params if b.controls else &b.files
	rename_input(&list.query, text)
	plugin_filter(b, b.controls)
	b.status = {}
}

plugin_key :: proc(e: ^Editor, event: s.KeyboardEvent) {
	b := &e.plugin
	if !b.active || b.choosing {return}
	if event.key == s.K_ESCAPE && !event.repeat {
		if b.job != nil {sync.atomic_store(&b.job.cancel, true); return}
		if b.bank.mode != .Closed {preset_action(e, .PresetBack); return}
		if monitor_view(e).audition {
			b.number, b.status = {}, {}
			monitor_stop(e)
			return
		}
		if b.number.active {b.number = {}; b.status = {}; return}
		if monitor_view(e).active {monitor_stop(e); return}
		plugin_close(e)
		return
	}
	if b.job != nil {return}
	mod := event.mod & (s.KMOD_GUI | s.KMOD_CTRL) != {}
	fine := event.mod & s.KMOD_SHIFT != {}
	// Record wins over rescan only while a live instrument owns the keys.
	// A held R must never stop one take and launch another.
	if mod && event.key == s.K_R && event.mod & (s.KMOD_SHIFT | s.KMOD_ALT) == {} {
		if live := monitor_view(e); e.recorder.instrument || (live.active && !live.audition) {
			if !event.repeat {instrument_record_toggle(e)}
			return
		}
	}
	if e.recorder.instrument {
		// Parameter edits and performance keys remain available. Keep
		// rescan, state dialogs and class switches out of the take.
		switch event.key {
		case s.K_P,
		     s.K_S,
		     s.K_O,
		     s.K_R,
		     s.K_1,
		     s.K_2,
		     s.K_3,
		     s.K_4,
		     s.K_5,
		     s.K_6,
		     s.K_7,
		     s.K_8,
		     s.K_RETURN,
		     s.K_KP_ENTER:
			if mod {return}
		case s.K_LEFT, s.K_RIGHT:
			if mod || event.mod & s.KMOD_ALT != {} {return}
		case s.K_TAB:
			return
		}
	}
	if mod && (event.key == s.K_P || event.key == s.K_S && fine) {
		if !event.repeat {plugin_preset_action(e, .PresetToggle if event.key == s.K_P else .PresetCapture)}
		return
	}
	if b.bank.mode != .Closed {preset_key(e, event); return}
	if plugin_live_key(e, event) || b.dragging {return}
	if b.number.active {
		switch event.key {
		case s.K_RETURN, s.K_KP_ENTER:
			if !event.repeat {_ = plugin_number_done(b)}
		case s.K_BACKSPACE:
			rename_backspace(&b.number)
		case s.K_A:
			if mod {b.number.selected = true}
		}
		return
	}
	list := &b.params if b.controls else &b.files
	switch event.key {
	case s.K_1, s.K_2, s.K_3, s.K_4, s.K_5:
		if mod && !event.repeat {plugin_input(e, Plugin_Input(int(event.key) - int(s.K_1)))}
	case s.K_7:
		if mod && !event.repeat {plugin_input(e, .Song)}
	case s.K_6:
		if mod && !event.repeat {plugin_input(e, .Track, .InMix)}
	case s.K_8:
		if mod && !event.repeat {plugin_input(e, .Track, .Source)}
	case s.K_TAB:
		plugin_move(e, !b.controls, 0)
	case s.K_BACKSPACE:
		rename_backspace(&list.query)
		plugin_filter(b, b.controls)
	case s.K_UP, s.K_DOWN, s.K_PAGEUP, s.K_PAGEDOWN:
		dir := -1 if event.key == s.K_UP || event.key == s.K_PAGEUP else 1
		if event.key == s.K_PAGEUP ||
		   event.key == s.K_PAGEDOWN {dir *= PLUGIN_CONTROLS if b.controls else PLUGIN_ROWS}
		target := rows_key_target(plugin_rows({}, b, b.controls), list.row, dir)
		plugin_move(e, b.controls, target - list.row)
	case s.K_HOME, s.K_END:
		plugin_move(e, b.controls, -list.count if event.key == s.K_HOME else list.count)
	case s.K_LEFT, s.K_RIGHT:
		dir := -1 if event.key == s.K_LEFT else 1
		if !plugin_ready(b) {return}
		if b.input == .Track && !mod && event.mod & s.KMOD_ALT != {} {
			plugin_cycle_track(e, dir)
			return
		}
		if mod {
			if !event.repeat {plugin_class(e, dir)}
			return
		}
		i := plugin_index(&b.params)
		if i < 0 || !b.controls {return}
		plugin_select(b, true, list.row)
		p := b.page.reply.parameters[i]
		step := p.step if p.stepped else (p.max - p.min) / (1000 if fine else 100)
		plugin_set(b, i, b.values[i] + step * f64(dir))
	case s.K_RETURN, s.K_KP_ENTER:
		if event.repeat {return}
		if mod && plugin_ready(b) {
			if b.input == .Song && event.mod & s.KMOD_ALT != {} {
				plugin_song_print(e, .Stem)
			} else {plugin_render(
					e,
					.Print if fine && (b.input == .Track || b.input == .Song) else .Add,
				)}
		} else if b.controls {
			plugin_select(b, true, list.row)
			plugin_number(e)
		} else if plugin_ready(b) {
			plugin_move(e, true, 0)
		} else {
			plugin_select(b, false, list.row)
			plugin_inspect(e)
		}
	case s.K_SPACE:
		if !event.repeat && b.controls && b.params.query.buf_len == 0 {plugin_render(e, .Preview)}
	case s.K_DELETE:
		if i := plugin_index(&b.params); b.controls && i >= 0 {
			plugin_select(b, true, list.row)
			plugin_set(b, i, b.page.reply.parameters[i].default_value)
		}
	case s.K_F:
		if mod && fine && event.mod & s.KMOD_ALT == {} && !event.repeat {
			if b.input ==
			   .Song {plugin_song_print(e, .Freeze)} else if b.input == .Track {plugin_render(e, .Print, true)}
		}
	case s.K_R:
		if mod && !event.repeat {plugin_scan(e)}
	case s.K_S, s.K_O:
		if mod &&
		   !event.repeat {plugin_choose_state(e, .PluginSave if event.key == s.K_S else .PluginLoad)}
	case s.K_A:
		if live := monitor_view(e);
		   mod && (!live.active || live.audition) {list.query.selected = true}
	}
}

plugin_rows :: proc(panel: Box, b: ^Plugin_Browser, controls: bool) -> List_Rows {
	if controls {
		l := &b.params
		view := Box{panel.x + PLUGIN_SPLIT + 8, panel.y + 126, 574, PLUGIN_CONTROLS * 31}
		return {view, 31, l.count, &l.first, &l.viewport}
	}
	l := &b.files
	view := Box{panel.x + 1, panel.y + 94, PLUGIN_SPLIT - 1, PLUGIN_ROWS * 29}
	return {view, 29, l.count, &l.first, &l.viewport}
}

// Browsing either column must not move keyboard focus. Changing file focus
// can stop a live instrument, and selection decides which controls are loaded.
plugin_pointer_rows :: proc(c: ^Canvas, b: ^Plugin_Browser) -> List_Rows {
	if !b.active || b.job != nil || b.choosing || b.number.active || b.dragging {return {}}
	panel := plugin_panel(c)
	controls := c.mx >= panel.x + PLUGIN_SPLIT
	if b.bank.mode != .Closed {
		if b.bank.mode != .Browse || b.bank.saving {return {}}
		if controls {return preset_rows(panel, &b.bank)}
		return plugin_rows(panel, b, false)
	}
	if controls && !plugin_ready(b) {return {}}
	return plugin_rows(panel, b, controls)
}

plugin_scroll :: proc(c: ^Canvas, e: ^Editor, dir: int, dy: f64 = 0) {
	rows_wheel(c, plugin_pointer_rows(c, &e.plugin), dy if dy != 0 else f64(dir), s.GetTicks())
}

plugin_motion :: proc(c: ^Canvas, e: ^Editor) {
	b := &e.plugin
	if b.bank.viewport.dragging {
		rows_motion(c, preset_rows(plugin_panel(c), &b.bank))
		return
	}
	if b.files.viewport.dragging || b.params.viewport.dragging {
		rows_motion(c, plugin_rows(plugin_panel(c), b, b.params.viewport.dragging))
		return
	}
	if !b.dragging || !plugin_ready(b) {return}
	i := plugin_index(&b.params)
	if i < 0 {return}
	slider := plugin_track(c, b.params.row - b.params.first)
	p := b.page.reply.parameters[i]
	f := clamp(f64(c.mx - slider.x) / f64(slider.w - 1), 0, 1)
	plugin_set(b, i, p.min + (p.max - p.min) * f)
	if !c.pressed {b.dragging = false}
}

plugin_press :: proc(c: ^Canvas, e: ^Editor, a: Action, right, double: bool) {
	b := &e.plugin
	if !right && rows_press(c, plugin_pointer_rows(c, b)) {return}
	if a.op != .PluginAction || b.choosing {return}
	cmd := Plugin_Cmd(a.row)
	if cmd == .Close {plugin_close(e); return}
	if e.recorder.instrument && !plugin_record_control(cmd) {return}
	if b.job != nil {
		if cmd == .Cancel {sync.atomic_store(&b.job.cancel, true)}
		if !right && cmd == .UseEdits && b.job.task == .Window && b.window_status == .Editing {
			sync.atomic_store(&b.job.window_apply, true)
		}
		return
	}
	if b.bank.saving {return}
	if double && (cmd == .PresetRecall || cmd == .PresetLink) {return}
	if b.bank.mode != .Closed && cmd < .PresetToggle {
		b.bank.confirm = false
		if b.bank.mode != .Browse ||
		   (cmd != .Select && cmd != .Search && cmd != .Clear && cmd != .Refresh) {return}
	}
	if cmd != .Live &&
	   cmd != .Listen &&
	   cmd != .Bypass &&
	   cmd != .Record &&
	   !plugin_number_done(b) {return}
	if right && cmd != .Slider && cmd != .Number && cmd != .Param {return}
	switch cmd {
	case .PresetToggle,
	     .PresetSearch,
	     .PresetClear,
	     .PresetSelect,
	     .PresetCapture,
	     .PresetEdit,
	     .PresetDelete,
	     .PresetLink,
	     .PresetRecall,
	     .PresetBack,
	     .PresetAccept,
	     .PresetTrack,
	     .PresetName:
		plugin_preset_action(e, cmd, a.delta)
	case .Close, .Cancel, .UseEdits:
	case .OpenEditor:
		plugin_open_window(e)
	case .Live:
		plugin_live_toggle(e)
	case .Record:
		instrument_record_toggle(e)
	case .Listen:
		plugin_listen_toggle(e)
	case .Bypass:
		if live := monitor_view(e); live.audition && live.ready {audition_bypass(e)}
	case .Octave:
		plugin_octave(e, a.delta)
	case .Refresh:
		plugin_scan(e)
	case .Search, .Clear:
		if !monitor_view(e).audition {monitor_stop(e)}
		plugin_focus(e, a.delta != 0)
		if cmd == .Clear {
			list := &b.params if b.controls else &b.files
			list.query = {
				active = true,
			}
			plugin_filter(b, b.controls)
		}
	case .Select:
		plugin_move(e, false, a.delta - b.files.row, false)
		if double && b.bank.mode == .Closed {
			when #config(SIG_PLUGIN_TEST, false) {
				if plugin_ready(b) {plugin_focus(e, true)} else {plugin_inspect(e)}
			} else {
				if plugin_ready(b) {
					plugin_open_window(e)
				} else {
					b.auto_open_editor = true
					plugin_inspect(e)
				}
			}
		}
	case .Open:
		when !#config(SIG_PLUGIN_TEST, false) {
			b.auto_open_editor = true
		}
		plugin_inspect(e)
	case .Class:
		plugin_class(e, a.delta)
	case .LoadState, .SaveState:
		plugin_choose_state(e, .PluginSave if cmd == .SaveState else .PluginLoad)
	case .Input:
		plugin_input(e, Plugin_Input(a.delta), b.scope if b.input == .Track else .Solo)
	case .Scope:
		plugin_input(e, .Track, Track_Scope(a.delta))
	case .Track:
		plugin_cycle_track(e, a.delta)
	case .FreezeLane:
		plugin_song_print(e, .Freeze)
	case .SourcePrint:
		plugin_render(e, .Print, true)
	case .Stem:
		plugin_song_print(e, .Stem)
	case .Print:
		plugin_render(e, .Print)
	case .Key:
		b.key = clamp(b.key + a.delta, 0, 127)
	case .Duration:
		b.duration = clamp(b.duration + a.delta, 100, 8000)
	case .Preview:
		plugin_render(e, .Preview)
	case .Add:
		plugin_render(e, .Add)
	case .Slider, .Param, .Default, .Number:
		plugin_move(e, true, a.delta - b.params.row, false)
		i := plugin_index(&b.params)
		if i < 0 || !b.controls {return}
		p := b.page.reply.parameters[i]
		if !p.writable {return}
		if right || cmd == .Default {
			plugin_set(b, i, p.default_value)
		} else if cmd == .Number {
			plugin_number(e)
		} else if cmd == .Slider {
			b.dragging = true
			plugin_motion(c, e)
		}
	}
}
