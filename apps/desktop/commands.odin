package main

import pref "../../src/preferences"
import "core:fmt"
import "core:sync"
import s "vendor:sdl3"

Phrase_Action :: struct {
	mode:   string,
	amount: int,
}

// Defaults express musical units. The same validated note.transform command
// accepts arbitrary spacing, pitch or velocity through the project API.
PRIMARY :: "Cmd " when ODIN_OS == .Darwin else "Ctrl "
PHRASES :: [?]Phrase_Action {
	{"legato", 0},
	{"reverse", 0},
	{"strum", 24},
	{"strum", -24},
	{"humanize", 12},
	{"velocity", 8},
	{"velocity", -8},
	{"transpose", 12},
	{"transpose", -12},
}

// All three entry points resolve the same actions and availability. A
// keystroke computes just the selected command, with no heap allocation.
command_items :: proc(e: ^Editor) -> []Palette_Item {
	items := make([]Palette_Item, len(pref.Key_Command), context.temp_allocator)
	// Transform availability scans notes. Share that result across the menu.
	transform := command_view_visible(e) && phrase_ready(e)
	for id in pref.Key_Command {items[int(id)] = command_item(e, id, transform)}
	return items
}

@(private)
command_view_visible :: proc(e: ^Editor) -> bool {
	return !e.space.ready || e.space.geometry.visible[view_panel(e.view)]
}

command_item :: proc(
	e: ^Editor,
	id: pref.Key_Command,
	transform: Maybe(bool) = nil,
) -> Palette_Item {
	st := &e.shortcuts
	if !st.ready {shortcuts_apply(st, pref.key_defaults())}
	info := pref.key_info(id)
	label := string(st.labels[id][:st.sizes[id]])
	item := Palette_Item {
		group    = info.group,
		title    = info.title,
		keywords = info.keywords,
		shortcut = label,
		enabled  = true,
	}
	p := e.current.project
	clip := e.grid.clip != nil
	roll := active_roll(e) && command_view_visible(e)
	notes := roll && e.roll.selection.count > 0
	wav := len(p.samples) > 0
	render := e.job.worker == nil && len(p.clips) > 0
	area := selection(&e.rt).last > 0
	switch id {
	case .FileNew:
		item.action = {
			op = .New,
		}
	case .FileTemplate:
		item.action = {
			op = .Templates,
		}
		item.enabled = e.job.worker == nil
	case .FileSaveTemplate:
		item.action = {
			op = .SaveTemplate,
		}
		item.enabled = e.job.worker == nil
	case .FileReference:
		item.action = {
			op = .Reference,
		}
		item.enabled = e.job.worker == nil
	case .FileSketch:
		item.action = {
			op = .Sketch,
		}
		item.enabled = wav
	case .FileOpen:
		item.action = {
			op = .Open,
		}
	case .FileRecent:
		item.action = {
			op = .Recent,
		}
		item.enabled = recent_available(e) && e.job.worker == nil && !edit_busy(e)
	case .FileImportWav:
		item.action = {
			op = .Import,
		}
	case .FileImportAudio:
		item.action = {
			op = .ImportAudio,
		}
		item.enabled = !record_busy(e)
	case .FileImportMidi:
		item.action = {
			op = .ImportMidi,
		}
	case .FileMidiExpression:
		item.action = {
			op = .ImportExpression,
		}
		item.enabled = !record_busy(e)
	case .FileExportMix:
		item.action = {
			op = .Export,
		}
		item.enabled = render
	case .FileExportLoop:
		item.action = {
			op = .ExportArea,
		}
		item.enabled = render && area
	case .FileExportMidi:
		item.action = {
			op = .ExportMidi,
		}
		item.enabled = render && len(p.clips) > len(p.audio_clips)
	case .FileReload:
		item.action = {
			op = .Reload,
		}
	case .EditUndo:
		item.action = {
			op = .Undo,
		}
		item.enabled = history_enabled(e, false)
	case .EditRedo:
		item.action = {
			op = .Redo,
		}
		item.enabled = history_enabled(e, true)
	case .NotesSelectVisible:
		item.action = {
			op    = .RollAction,
			delta = int(s.K_A),
		}
		item.enabled = roll
	case .NotesSelectLane:
		item.action = {
			op    = .RollAction,
			delta = int(s.K_A),
			row   = 1,
		}
		item.enabled = roll
	case .NotesCut:
		item.action = {
			op    = .RollAction,
			delta = int(s.K_X),
		}
		item.enabled = notes
	case .NotesCopy:
		item.action = {
			op    = .RollAction,
			delta = int(s.K_C),
		}
		item.enabled = notes
	case .NotesPaste:
		item.action = {
			op    = .RollAction,
			delta = int(s.K_V),
		}
		item.enabled = roll && len(e.roll.clipboard) > 0
	case .NotesRepeat:
		item.action = {
			op = .DuplicateNotes,
		}
		item.enabled = notes
	case .NotesDelete:
		item.action = {
			op = .EraseNotes,
		}
		item.enabled = notes
	case .ViewCommands:
		item.action = {
			op = .Commands,
		}
	case .ViewSequencer:
		item.action = {
			op    = .View,
			delta = int(View.Steps),
		}
	case .ViewRoll:
		item.action = {
			op    = .View,
			delta = int(View.Roll),
		}
	case .ViewMixer:
		item.action = {
			op    = .View,
			delta = int(View.Mixer),
		}
	case .ViewExpandRoll:
		if e.roll.expanded {item.title = "Restore arrangement"}
		item.action = {
			op = .Expand,
		}
		item.enabled = roll
	case .ViewRollData:
		item.action = {
			op    = .RollMenu,
			delta = int(Roll_Menu.Data),
		}
		item.enabled = roll
	case .ViewGhostNotes:
		item.action = {
			op = .Guides,
		}
		item.enabled = roll
	case .ViewWorkspaces:
		item.action = {
			op = .Workspace,
		}
	case .ViewSettings:
		item.action = {
			op = .Settings,
		}
	case .ViewAppearance:
		item.action = {
			op = .Colors,
		}
	case .ViewPlugins:
		item.action = {
			op = .Plugin,
		}
	case .ViewMidiInput:
		item.action = {
			op = .MidiDevice,
		}
	case .ViewLibrary:
		item.action = {
			op = .OpenLibrary,
		}
	case .WorkspaceStudio:
		item.action = {
			op    = .WorkspaceAction,
			row   = int(Workspace_Cmd.Preset),
			delta = 0,
		}
	case .WorkspaceCompose:
		item.action = {
			op    = .WorkspaceAction,
			row   = int(Workspace_Cmd.Preset),
			delta = 1,
		}
	case .WorkspaceMix:
		item.action = {
			op    = .WorkspaceAction,
			row   = int(Workspace_Cmd.Preset),
			delta = 2,
		}
	case .WorkspaceArrange:
		item.action = {
			op    = .WorkspaceAction,
			row   = int(Workspace_Cmd.Preset),
			delta = 3,
		}
	case .ViewZoomIn:
		item.action = {
			op    = .Zoom,
			delta = -1,
		}
		item.enabled = timeline_window(e).span > timeline_minimum(e)
	case .ViewZoomOut:
		item.action = {
			op    = .Zoom,
			delta = 1,
		}
		item.enabled = timeline_window(e).span < timeline_limit(e)
	case .ViewAutomation:
		item.action = automation_action(.Toggle)
		item.enabled = len(p.tracks) > 0
	case .ViewFitSong:
		item.action = {
			op = .FitTime,
		}
		item.enabled = e.arranged_ticks > 0
	case .ViewFitSelection:
		item.action = {
			op    = .FitTime,
			delta = 1,
		}
		item.enabled = area || clip
	case .PatternPrevBar:
		item.action = {
			op    = .Bar,
			delta = -1,
		}
		item.enabled = clip && can_turn_page(e, false)
	case .PatternNextBar:
		item.action = {
			op    = .Bar,
			delta = 1,
		}
		item.enabled = clip && can_turn_page(e, true)
	case .TrackNew:
		item.action = {
			op    = .Variation,
			delta = int(Variation.New),
		}
	case .TrackMidiChannel:
		item.action = {
			op = .MidiChannel,
		}
		item.enabled = channel_blocked(e) == ""
	case .ClipRepeat:
		if area {item.title = "Repeat section"}
		item.action = {
			op    = .RepeatArea if area else .Variation,
			delta = int(Variation.Repeat),
		}
		item.enabled = clip
	case .ClipClone:
		item.action = {
			op    = .Variation,
			delta = int(Variation.Clone),
		}
		item.enabled = clip
	case .ClipUnlink:
		item.action = {
			op    = .Variation,
			delta = int(Variation.Unique),
		}
		item.enabled = clip
	case .ClipSplit:
		item.action = {
			op = .SplitAudio,
		}
		item.enabled = can_split_audio(e)
	case .ClipMute:
		item.action = {
			op = .ClipMute,
		}
		item.enabled = clip
	case .ClipDelete:
		item.action = {
			op    = .Variation,
			delta = int(Variation.Remove),
		}
		item.enabled = clip
	case .TransportPlay:
		item.action = {
			op = .Play,
		}
		item.enabled = e.device
	case .TransportRecord:
		item.action = {
			op = .Record,
		}
		item.enabled = record_enabled(e)
		if e.recorder.input.job != nil {item.title = "Finish recording"}
	case .ProjectTempo:
		item.action = {
			op = .TempoMap,
		}
		item.enabled = !record_busy(e)
	case .ProjectMeter:
		item.action = {
			op = .Signature,
		}
		item.enabled = !record_busy(e)
	case .TransportClick:
		item.action = {
			op = .Click,
		}
	case .TransportStop:
		item.action = {
			op = .Stop,
		}
	case .TransportRewind:
		item.action = {
			op = .Back,
		}
	case .TransportLoop:
		item.action = {
			op = .Loop,
		}
	case .TransportLoopClip:
		item.action = {
			op = .LoopClip,
		}
		item.enabled = clip
	case .TransportClearLoop:
		item.action = {
			op = .ClearArea,
		}
		item.enabled = area
	case .MeasureMix, .MeasureLoop:
		loop := id == .MeasureLoop
		item.action = measure_button(.Loop if loop else .Mix)
		item.enabled = can_measure(e) && (!loop || area)
	case .SoundsKeys:
		item.action = {
			op = .AddKeys,
		}
	case .SoundsMidi:
		item.action = {
			op = .AddMidi,
		}
	case .SoundsCompare:
		item.action = {
			op = .Swap,
		}
		item.enabled = can_swap(e)
	case .KeysTyping:
		item.action = {
			op = .Typing,
		}
	case .KeysKeepTake:
		item.action = {
			op = .Keep,
		}
	case .NotesQuantize:
		item.action = {
			op    = .Quantize,
			delta = 100,
		}
		item.enabled = clip && command_view_visible(e) && e.view != .Mixer
	case .NotesQuantizeHalf:
		item.action = {
			op    = .Quantize,
			delta = 50,
		}
		item.enabled = clip && command_view_visible(e) && e.view != .Mixer
	case .NotesLegato:
		item.action = {
			op    = .Phrase,
			delta = 0,
		}
	case .NotesReverse:
		item.action = {
			op    = .Phrase,
			delta = 1,
		}
	case .NotesStrumUp:
		item.action = {
			op    = .Phrase,
			delta = 2,
		}
	case .NotesStrumDown:
		item.action = {
			op    = .Phrase,
			delta = 3,
		}
	case .NotesHumanize:
		item.action = {
			op    = .Phrase,
			delta = 4,
		}
	case .NotesVelocityUp:
		item.action = {
			op    = .Phrase,
			delta = 5,
		}
	case .NotesVelocityDown:
		item.action = {
			op    = .Phrase,
			delta = 6,
		}
	case .NotesOctaveUp:
		item.action = {
			op    = .Phrase,
			delta = 7,
		}
	case .NotesOctaveDown:
		item.action = {
			op    = .Phrase,
			delta = 8,
		}
	}
	if record_busy(e) {
		#partial switch item.action.op {
		case .New, .Templates, .Reference, .Sketch, .Recent, .Open, .Swap, .AddKeys, .AddMidi:
			item.enabled = false
		}
	}
	if item.action.op == .Phrase {
		if ready, ok := transform.?;
		   ok {item.enabled = ready} else {item.enabled = command_view_visible(e) && phrase_ready(e)}
	}
	return item
}

menu_enabled :: proc(e: ^Editor, item: Palette_Item) -> bool {
	return(
		item.enabled &&
		!e.swap.active &&
		!e.palette.active &&
		!e.starter.active &&
		!e.settings.active &&
		!picker_open(e) &&
		!e.plugin.active &&
		!e.space.menu &&
		!e.space.colors.active &&
		!e.rename.active &&
		e.drag.action.op == .None \
	)
}

menu_checked :: proc(e: ^Editor, a: Action) -> bool {
	#partial switch a.op {
	case .Automation:
		return e.automation.open
	case .View:
		return int(e.view) == a.delta
	case .Typing:
		return e.typing
	case .Loop:
		return !sync.atomic_load(&e.rt.once)
	case .Record:
		return e.recorder.view.active
	case .Click:
		return click_view(&e.rt).enabled
	case .ClipMute:
		return e.grid.clip != nil && e.grid.clip.muted
	case .Guides:
		return active_roll(e) && !e.hide_guides
	}
	return false
}

menu_separator :: proc(a: Action) -> bool {
	return(
		(a.op == .Templates ||
			a.op == .Import ||
			a.op == .Export ||
			a.op == .Reload ||
			(a.op == .Zoom && a.delta < 0)) ||
		a.op == .RollAction && a.delta == int(s.K_A) && a.row == 0 ||
		a.op == .View && a.delta == 0 ||
		a.op == .Swap ||
		a.op == .Quantize && a.delta == 100 \
	)
}

invoke_menu :: proc(e: ^Editor, index: int) {
	items := command_items(e)
	if index < 0 || index >= len(items) || !menu_enabled(e, items[index]) {return}
	e.roll.menu = .Closed
	dispatch(e, items[index].action)
}

draw_menu :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	if a.op == .Menu {e.menu_index = a.delta}
	menu := menu_box(c, e.menu_index)
	names := MENU_NAMES
	group := names[e.menu_index]
	if a.op != .Menu {a^ = {
			op    = .Menu,
			delta = e.menu_index,
		}}
	w := 324 if group == "File" else 270
	y := TITLE_HEIGHT
	for item in command_items(e) {
		if item.group != group {continue}
		b := Box{menu.x, y, w, 25}
		hot := item.enabled && over(c, b)
		fill(c, b, c.theme.hover if hot else c.theme.focus)
		fill(c, {b.x, b.y, 1, b.h}, c.theme.keyline)
		fill(c, {b.x + w - 1, b.y, 1, b.h}, c.theme.keyline)
		label(
			c,
			{b.x + 12, b.y, w - 124, b.h},
			item.title,
			c.theme.fg if item.enabled else c.theme.soft,
			.Body,
		)
		label(
			c,
			{b.x + w - 115, b.y, 113, b.h},
			item.shortcut,
			c.theme.dim if item.enabled else c.theme.soft,
			.Small,
			true,
		)
		if hot {a^ = item.action}
		y += b.h
	}
	fill(c, {menu.x, TITLE_HEIGHT - 1, menu.w, 1}, c.theme.accent)
	fill(c, {menu.x, y, w, 1}, c.theme.keyline)
}

open_commands :: proc(e: ^Editor) {
	end_typing(e)
	e.menu = false
	e.roll.menu = .Closed
	palette_open(&e.palette)
	if e.window != nil && !s.StartTextInput(e.window) {
		e.palette.active = false
		notice(e, fmt.tprintf("Cannot start search    %s", s.GetError()), true)
	}
}

close_commands :: proc(e: ^Editor) {
	if !e.palette.active {return}
	e.palette.active = false
	if e.window != nil {_ = s.StopTextInput(e.window)}
}

search_key :: proc(e: ^Editor, event: s.KeyboardEvent) {
	p := &e.palette
	if p.binding {record_shortcut(e, p, event); return}
	p.feedback_n = 0
	if (event.key == s.K_RETURN || event.key == s.K_KP_ENTER) &&
	   event.mod & (s.KMOD_CTRL | s.KMOD_GUI) != {} {
		if event.repeat {return}
		items := command_items(e)
		matches, count := palette_search(p, items)
		if count > 0 {
			if p.browsing && p.selected < 0 {return}
			sync_selection(p, items, matches[:count], min(count, PALETTE_VISIBLE_MAX))
			if p.selected < 0 {return}
			p.browsing, p.viewport.dragging = false, false
			start_binding(p, matches[p.selected].index)
		}
		return
	}
	if event.key == s.K_K &&
	   event.mod & (s.KMOD_GUI | s.KMOD_CTRL) != {} {close_commands(e); return}
	switch event.key {
	case s.K_ESCAPE:
		close_commands(e)
	case s.K_BACKSPACE:
		palette_backspace(&e.palette)
	case s.K_PAGEUP, s.K_PAGEDOWN, s.K_HOME, s.K_END:
		palette_page(p, command_items(e), event.key)
	case s.K_UP, s.K_DOWN:
		palette_move(&e.palette, command_items(e), -1 if event.key == s.K_UP else 1)
	case s.K_RETURN, s.K_KP_ENTER:
		if a, ok := palette_choose(&e.palette, command_items(e)); ok {
			close_commands(e)
			dispatch(e, a)
		}
	}
}

run_roll_shortcut :: proc(e: ^Editor, a: Action) {
	mod := s.KMOD_GUI
	if a.row == 1 {mod |= s.KMOD_SHIFT}
	roll_key(e, {key = s.Keycode(a.delta), mod = mod})
}
