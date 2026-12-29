package main

import "../../src/library"
import pref "../../src/preferences"
import ws "../../src/workspace"
import "core:fmt"
import "core:os"
import "core:strings"
import s "vendor:sdl3"

Settings_Page :: enum {
	Audio,
	MIDI,
	Recording,
	Editing,
	Shortcuts,
	Appearance,
	Workspace,
	Locations,
}
Setting_Group :: struct {
	label: string,
	icon:  Icon,
	words: string,
}
@(private, rodata)
SETTING_GROUPS := [Settings_Page]Setting_Group {
	.Audio      = {"Audio", .Mix, "audio playback"},
	.MIDI       = {"MIDI", .Piano, "midi controller"},
	.Recording  = {"Recording", .Sample, "recording microphone input interface audio"},
	.Editing    = {"Editing", .Arrange, "editing"},
	.Shortcuts  = {"Shortcuts", .Command, "shortcuts keyboard keymap commands bindings hotkeys"},
	.Appearance = {"Appearance", .Eye, "appearance theme scheme colors colours"},
	.Workspace  = {"Workspace", .Workspace, "workspace layout panels tabs dock"},
	.Locations  = {"Locations", .Folder, "locations folders paths"},
}
Settings_Cmd :: enum {
	Page,
	Search,
	Clear,
	Reset,
	Cancel,
	Apply,
	Output,
	Frames,
	Rescan,
	Preview,
	Input,
	CaptureDevice,
	CaptureChannel,
	CaptureCountIn,
	CaptureOffset,
	Panic,
	Previous,
	Next,
	Velocity,
	Guides,
	Follow,
	WheelGlide,
	Snap,
	Launch,
	Folder,
	DefaultPath,
	Theme,
	Custom,
	Layout,
	Manage,
}
@(private, rodata)
LAUNCH_NAMES := [3]string{"resume", "sketchpad", "example"}
@(private, rodata)
SNAP_NAMES := [4]string{"bar", "beat", "step", "off"}
OUTPUT_ROWS :: 4
MIDI_ROWS :: 7

settings_option :: proc(cmd: Settings_Cmd, delta := 0) -> Action {
	return {op = .SettingsAction, row = int(cmd), delta = delta}
}

// Bind environment overrides for the lifetime of the dialog. A paint must
// never enumerate a device or resolve the sample library.
Settings_Location :: struct {
	display:  [88]byte,
	n:        int,
	override: bool,
}

settings_locations_init :: proc(st: ^Settings_State) {
	context.allocator = context.temp_allocator
	for key, i in ([2]string{"SIG_SAMPLE_LIBRARY", "SIG_PLUGIN_DIR"}) {
		p := &st.locations[i]
		value := os.get_env(key, context.temp_allocator)
		p.override = value != ""
		if !p.override {
			value = library.root() if i == 0 else "Standard plug-in locations"
		}
		p.n = copy(p.display[:], short_setting_path(value))
	}
}

settings_dirty :: proc(e: ^Editor) -> bool {
	st := &e.settings
	return(
		st.current != st.draft ||
		capture_dirty(&st.capture) ||
		st.reconnect ||
		st.reconnect_input ||
		st.layout_changed ||
		st.theme != e.space.colors.current \
	)
}

settings_keyboard :: proc(e: ^Editor) {
	if e.window == nil {return}
	st := &e.settings
	if st.active && (st.search_focus || st.page == .Shortcuts) {
		_ = s.StartTextInput(e.window)
	} else {
		_ = s.StopTextInput(e.window)
	}
}

settings_page :: proc(e: ^Editor, page: Settings_Page) {
	st := &e.settings
	if st.page != page {
		st.devices = {}
		st.report_n = 0
		shortcut_panel_blur(e)
		shortcut_panel_reset(e)
	}
	st.page = page
	st.focus = {}
	if e.window != nil &&
	   page == .MIDI &&
	   !st.scanned_midi &&
	   !e.midi.input.active &&
	   !st.search_focus {midi_scan(e); st.scanned_midi = true}
	settings_keyboard(e)
}

settings_open :: proc(e: ^Editor) {
	if e.drag.action.op != .None || e.swap.active || e.plugin.active || e.rename.active {return}
	st := &e.settings
	if st.active {return}
	end_typing(e)
	close_commands(e)
	dismiss_layouts(e)
	browser_blur(e)
	e.midi.menu = false
	e.roll.menu = .Closed
	e.menu = false
	if !st.loaded {cfg := pref.settings_default(); install_preferences(e, &cfg)}
	if !e.space.colors.loaded {e.space.colors.current = pref.theme_default(); e.space.colors.loaded = true}
	cancel_lists(e)
	st.active = true
	settings_locations_init(st)
	st.devices = {}
	st.scanned_midi = false
	st.search_focus, st.reconnect, st.reconnect_input, st.layout_changed =
		false, false, false, false
	st.report_n, st.query_n, st.first_output, st.first_midi = 0, 0, 0, 0
	st.theme = e.space.colors.current
	st.draft = st.current
	st.capture.draft = st.capture.choice
	capture_scroll_choice(&st.capture)
	if e.window != nil {_ = audio_scan(e)}
	st.first_output = clamp(
		e.outputs.selected + 2 - OUTPUT_ROWS,
		0,
		max(0, e.outputs.count + 1 - OUTPUT_ROWS),
	)
	if e.midi.input.active {st.first_midi = max(0, e.midi.selected + 2 - MIDI_ROWS)}
	shortcut_panel_reset(e)
	settings_page(e, st.page)
}

settings_close :: proc(e: ^Editor) {
	st := &e.settings
	if e.drag.action.op == .SettingsAction {cancel_drag(e)}
	st.active = false
	st.search_focus = false
	shortcut_panel_reset(e)
	settings_keyboard(e)
}

settings_apply :: proc(e: ^Editor) {
	st := &e.settings
	if capture_dirty(&st.capture) &&
	   capture_index(&st.capture.draft.source, st.capture.list) <
		   0 {settings_report(st, "Input unavailable. Rescan or choose System default.", true); return}
	if st.theme != e.space.colors.current && stamp(e.space.theme_path) != e.space.theme_stamp ||
	   st.layout_changed && stamp(e.space.path) != e.space.layout_stamp {
		settings_report(st, "Your theme or layout changed elsewhere. Reopen Settings.", true)
		return
	}
	// Stage independent visual files before probing devices. If a later store
	// refuses the operation, put the old values back unless another client
	// has changed them meanwhile. Never apply a partial theme in memory.
	layout_written, theme_written, committed := false, false, false
	defer if !committed {
		ok := true
		if layout_written {
			ok =
				stamp(e.space.path) == e.space.layout_stamp &&
				pref.save(e.space.dir, pref.CURRENT, &e.space.tree) == ""
			if ok {e.space.layout_stamp = stamp(e.space.path)}
		}
		if theme_written {
			reverted :=
				stamp(e.space.theme_path) == e.space.theme_stamp &&
				pref.save_theme_at(e.settings.dir, &e.space.colors.current) == ""
			if reverted {e.space.theme_stamp = stamp(e.space.theme_path)}
			ok = ok && reverted
		}
		if !ok {settings_report(st, "Settings changed elsewhere. Reopen to review.", true)}
	}
	if st.layout_changed {
		w := ws.preset(st.workspace)
		if err := pref.save(e.space.dir, pref.CURRENT, &w);
		   err != "" {settings_report(st, err, true); return}
		e.space.layout_stamp = stamp(e.space.path)
		layout_written = true
	}
	if st.theme != e.space.colors.current {
		if why := pref.save_theme_at(e.settings.dir, &st.theme);
		   why != "" {settings_report(st, why, true); return}
		e.space.theme_stamp = stamp(e.space.theme_path)
		theme_written = true
	}
	if !settings_save(e) {return}
	st.capture.choice = st.capture.draft
	committed = true
	if theme_written {e.space.colors.current = st.theme}
	if layout_written {use_layout(e, ws.preset(st.workspace))}
	settings_close(e)
}

settings_change :: proc(e: ^Editor, key, value: string) {
	st := &e.settings
	if err := pref.change_settings(&st.draft, []pref.Setting_Change{{key, value}}); err != "" {
		settings_report(st, err, true)
		return
	}
	st.report_n = 0
}

settings_defaults :: proc(e: ^Editor) {
	st := &e.settings
	d := pref.settings_default()
	switch st.page {
	case .Audio:
		st.draft.audio_output = d.audio_output
		st.draft.buffer_frames = d.buffer_frames
		st.draft.preview_gain_db = d.preview_gain_db
		st.reconnect = audio_preference(e) != ""
	case .Recording:
		st.capture.draft = {}
		st.draft.recording_count_in_bars = d.recording_count_in_bars
		st.draft.recording_offset_frames = d.recording_offset_frames
		st.capture.first = 0
		st.devices = {}
	case .MIDI:
		st.draft.midi_input = d.midi_input
		st.reconnect_input = e.midi.input.active
	case .Editing:
		st.draft.show_guides = d.show_guides
		st.draft.guide_mode = d.guide_mode
		st.draft.mixer_density = d.mixer_density
		st.draft.new_velocity = d.new_velocity
		st.draft.follow_playhead = d.follow_playhead
		st.draft.clip_snap = d.clip_snap
		st.draft.wheel_glide = d.wheel_glide
	case .Appearance:
		st.theme = pref.theme_default()
	case .Workspace:
		st.workspace = .Studio; st.layout_changed = true
	case .Locations:
		st.draft.on_launch = d.on_launch
		if !st.locations[0].override {st.draft.sample_library = {}}
		if !st.locations[1].override {st.draft.plugin_folder = {}}
	case .Shortcuts:
		return
	}
	st.report_n = 0
}

settings_scroll :: proc(e: ^Editor, dir: int) {
	e.settings.devices = {}
	st := &e.settings
	#partial switch st.page {
	case .Audio:
		st.first_output = clamp(
			st.first_output - dir,
			0,
			max(0, e.outputs.count + 1 - OUTPUT_ROWS),
		)
	case .Recording:
		st.capture.first = clamp(
			st.capture.first - dir,
			0,
			max(0, len(st.capture.list) + 1 - CAPTURE_ROWS),
		)
	case .MIDI:
		st.first_midi = clamp(st.first_midi - dir, 0, max(0, len(e.midi.devices) + 1 - MIDI_ROWS))
	case .Shortcuts:
		p := &e.shortcuts.panel
		if !p.binding {
			p.browsing = true
			p.viewport = {}
			p.scroll = clamp(p.scroll - dir, 0, max(0, p.count - p.visible))
		}
	}
}

settings_folder :: proc(e: ^Editor, kind: Dialog_Kind, path: string) {
	if kind != .LibraryDir && kind != .PluginDir {return}
	from_browser := !e.settings.active && kind == .LibraryDir && e.browser.library
	if !e.settings.active && !from_browser {return}
	if info, err := os.stat(path, context.temp_allocator); err != nil || info.type != .Directory {
		if from_browser {
			notice(e, "Select an accessible folder.", true)
		} else {
			settings_report(&e.settings, "Select an accessible folder.", true)
		}
		return
	}
	if from_browser {
		// Persist sample_library cleanly and immediately rescan the side folder tree.
		updated, err := pref.patch_settings_at(
			e.settings.dir,
			[]pref.Setting_Change{{"sample_library", path}},
		)
		if err != "" {
			notice(e, err, true)
			return
		}
		e.settings.current = updated
		e.settings.draft = updated
		browser_library_changed(e)
		e.browser.dir = strings.clone(path)
		e.browser.library = true
		e.browser.rescan = true
		browser_tick(e)
		return
	}
	settings_change(e, "sample_library" if kind == .LibraryDir else "plugin_folder", path)
}

settings_action :: proc(e: ^Editor, a: Action) {
	st := &e.settings
	if a.op == .Settings {settings_open(e); return}
	if !st.active {return}
	if st.search_focus {st.search_focus = false; settings_keyboard(e)}
	if a.op == .ShortcutAction {shortcut_panel_action(e, a); return}
	if a.op != .SettingsAction {return}
	st.report_n = 0
	d := &st.draft
	switch Settings_Cmd(a.row) {
	case .Cancel:
		settings_close(e)
	case .Page:
		st.query_n = 0
		settings_page(e, Settings_Page(a.delta))
	case .Apply:
		settings_apply(e)
	case .Search, .Clear:
		st.focus = {}
		shortcut_panel_blur(e)
		if Settings_Cmd(a.row) == .Clear {st.query_n = 0}
		st.search_focus = true
		settings_keyboard(e)
	case .Reset:
		settings_defaults(e)
	case .Rescan:
		st.devices = {}
		if st.page == .Recording {capture_scan(&st.capture)} else if st.page == .Audio {
			st.first_output = 0
			if !audio_scan(e) {settings_report(st, string(e.hint[:e.hint_size]), true)}
		} else if !e.midi.input.active {st.first_midi = 0; midi_scan(e)}
	case .CaptureDevice:
		capture_pick(st, a.delta)
	case .CaptureChannel:
		if a.delta >= 0 &&
		   a.delta < len(Capture_Channel) {st.capture.draft.channel = Capture_Channel(a.delta)}
	case .CaptureCountIn:
		st.focus = {.CaptureCountIn, 0}
		settings_change(e, "recording_count_in_bars", fmt.tprintf("%d", a.delta))
	case .CaptureOffset:
		st.focus = {.CaptureOffset, 0}
		settings_change(e, "recording_offset_frames", fmt.tprintf("%d", a.delta))
	case .Frames:
		settings_change(e, "buffer_frames", fmt.tprintf("%d", a.delta))
	case .Output:
		if a.delta < -1 || a.delta >= max(1, e.outputs.count) {return}
		name := ""
		if a.delta < 0 {name = AUDIO_OFFLINE}
		if a.delta > 0 {
			name = audio_name(e, a.delta)
			if name == "" || output_match(&e.outputs, name) != a.delta {
				settings_report(st, "This output name is not unique. Use System default.", true)
				return
			}
		}
		settings_change(e, "audio_output", name)
		st.reconnect = name != audio_preference(e) || !e.device && name != AUDIO_OFFLINE
	case .Input:
		if a.delta < -1 || a.delta >= len(e.midi.devices) {return}
		name := ""
		if a.delta >= 0 {name = e.midi.devices[a.delta].name}
		settings_change(e, "midi_input", name)
		st.reconnect_input =
			a.delta != e.midi.selected || !e.midi.input.active if a.delta >= 0 else e.midi.input.active
	case .Panic:
		if e.rt.controller != nil {
			midi_action(e, {op = .MidiDevice, delta = int(Midi_Command.Panic)})
			settings_report(st, "Released held notes")
		}
	case .Previous, .Next:
		settings_scroll(e, 1 if Settings_Cmd(a.row) == .Previous else -1)
	case .Preview:
		settings_change(e, "preview_gain_db", fmt.tprintf("%d", a.delta))
	case .Velocity:
		settings_change(e, "new_velocity", fmt.tprintf("%d", a.delta))
	case .Guides:
		d.show_guides = !d.show_guides
		d.guide_mode = .Pattern if d.show_guides else .Off
	case .Follow:
		d.follow_playhead = !d.follow_playhead
	case .WheelGlide:
		if a.delta >= 0 && a.delta < len(pref.Wheel_Glide) {
			d.wheel_glide = pref.Wheel_Glide(a.delta)
		}
	case .Snap:
		settings_change(e, "clip_snap", SNAP_NAMES[a.delta])
	case .Launch:
		if a.delta >= 0 &&
		   a.delta < len(LAUNCH_NAMES) {settings_change(e, "on_launch", LAUNCH_NAMES[a.delta])}
	case .Folder:
		if !show_dialog(e.window, .LibraryDir if a.delta == 0 else .PluginDir) {
			settings_report(st, "Unable to open the folder picker.", true)
		}
	case .DefaultPath:
		settings_change(e, "sample_library" if a.delta == 0 else "plugin_folder", "")
	case .Theme:
		st.theme = pref.theme_preset(a.delta)
	case .Layout:
		st.workspace = ws.Preset(a.delta)
		st.layout_changed = ws.preset(st.workspace) != e.space.tree
	case .Manage, .Custom:
		if settings_dirty(
			e,
		) {settings_report(st, "Apply or discard changes before opening another editor.", true); return}
		settings_close(e)
		workspace_action(e, {op = .Workspace if Settings_Cmd(a.row) == .Manage else .Colors})
	}
}

Settings_Result :: struct {
	found: bool,
	focus: Settings_Field,
}

settings_page_matches :: proc(st: ^Settings_State, page: Settings_Page) -> bool {
	return st.query_n == 0 || st.matches[page].found
}

// Match words across the section title and a single setting. A unique
// result focuses the control on Enter. Category-only queries just open it.
// Recompute with the query, never inside the rendering loop.
settings_search :: proc(e: ^Editor) {
	st := &e.settings
	query := strings.trim_space(string(st.query[:st.query_n]))
	for page in Settings_Page {
		words := SETTING_GROUPS[page].words
		found := 0
		target: Settings_Field
		for f in SETTINGS_FIELDS[page] {
			if f.cmd == .Page && page != .Shortcuts {break}
			terms := settings_terms(f)
			remaining := query
			match := true
			for token in strings.split_by_byte_iterator(&remaining, ' ') {
				if strings.contains(words, token) || strings.contains(terms, token) {continue}
				match = false
				break
			}
			if match {
				found += 1
				target = f
				if found > 1 {target = {}; break}
			}
			if page == .Shortcuts {break}
		}
		st.matches[page] = {found > 0, target}
	}
	if !settings_page_matches(st, st.page) {settings_next_page(e, 1)}
}

settings_next_page :: proc(e: ^Editor, dir: int) {
	st := &e.settings
	for i in 1 ..= len(SETTING_GROUPS) {
		next := Settings_Page((int(st.page) + dir * i + len(SETTING_GROUPS)) % len(SETTING_GROUPS))
		if settings_page_matches(st, next) {settings_page(e, next); return}
	}
}

settings_text :: proc(e: ^Editor, text: string) {
	st := &e.settings
	if !st.active {return}
	if !st.search_focus {
		if st.page == .Shortcuts {shortcut_panel_text(e, text)}
		return
	}
	for x in transmute([]byte)text {
		if st.query_n >= len(st.query) || x < 32 || x > 126 {continue}
		st.query[st.query_n] = x + 32 if x >= 'A' && x <= 'Z' else x
		st.query_n += 1
	}
	settings_search(e)
}

settings_key :: proc(e: ^Editor, event: s.KeyboardEvent) {
	st := &e.settings
	cmd := event.mod & (s.KMOD_CTRL | s.KMOD_GUI) != {}
	if e.drag.action.op == .SettingsAction {
		if event.key == s.K_ESCAPE {cancel_drag(e)}
		return
	}
	if !st.search_focus && st.page == .Shortcuts && e.shortcuts.panel.binding {
		shortcut_panel_key(e, event)
		return
	}
	if cmd && event.key == s.K_F {
		settings_action(e, settings_option(.Clear))
		return
	}
	if cmd && event.key == s.K_COMMA {
		if !event.repeat {settings_close(e)}
		return
	}
	if event.key == s.K_TAB {
		settings_next_page(e, -1 if event.mod & s.KMOD_SHIFT != {} else 1)
		return
	}
	enter := event.key == s.K_RETURN || event.key == s.K_KP_ENTER
	if cmd && enter {
		if !event.repeat {settings_apply(e)}
		return
	}
	if !st.search_focus && st.page == .Shortcuts && shortcut_panel_key(e, event) {return}
	if event.key == s.K_ESCAPE {
		if st.search_focus || st.query_n > 0 {
			st.search_focus = false
			st.query_n = 0
			settings_page(e, st.page)
			return
		}
		settings_close(e)
		return
	}
	if st.search_focus {
		switch event.key {
		case s.K_BACKSPACE:
			st.query_n = max(0, st.query_n - 1)
			settings_search(e)
		case s.K_DOWN, s.K_UP:
			settings_next_page(e, 1 if event.key == s.K_DOWN else -1)
		case s.K_RETURN, s.K_KP_ENTER:
			if event.repeat || !settings_page_matches(st, st.page) {return}
			match := st.matches[st.page].focus
			if st.query_n == 0 {match = {}}
			st.search_focus = false
			st.query_n = 0
			settings_page(e, st.page)
			if settings_field_enabled(e, match) {st.focus = match}
		}
		return
	}
	if settings_field_key(e, event) {return}
	if event.repeat {return}
	if enter {settings_apply(e)}
	if event.key == s.K_SPACE && transport_running(&e.rt) {transport_pause(&e.rt)}
}
