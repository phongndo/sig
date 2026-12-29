package main

import pref "../../src/preferences"
import "core:fmt"
import s "vendor:sdl3"

Shortcuts :: struct {
	dir, path:  string,
	stamp:      File_Stamp,
	ready:      bool,
	generation: u64,
	keys:       pref.Keymap,
	lookup:     [8][pref.KEY_LIMIT]u8,
	moved:      [8][pref.KEY_LIMIT]bool,
	labels:     [pref.Key_Command]pref.Key_Label,
	sizes:      [pref.Key_Command]u8,
	panel:      Palette,
}

@(private)
shortcuts_apply :: proc(st: ^Shortcuts, keys: pref.Keymap) {
	st.keys = keys
	st.lookup = {}
	st.moved = {}
	st.ready = true
	st.generation += 1
	for cmd in pref.Key_Command {
		ch := keys[cmd]
		old := pref.key_info(cmd).default
		if old.key != 0 && old != ch {st.moved[transmute(u8)old.mod][old.key] = true}
		st.sizes[cmd] = u8(len(pref.key_text(ch, &st.labels[cmd])))
		if ch.key != 0 {st.lookup[transmute(u8)ch.mod][ch.key] = u8(cmd) + 1}
	}
}

shortcuts_reload :: proc(e: ^Editor) -> bool {
	st := &e.shortcuts
	if st.dir == "" {return false}
	current := stamp(st.path)
	if st.ready && current == st.stamp {return false}
	st.stamp = current
	keys, err := pref.load_keys(st.dir, profile_keys(e))
	if err != "" {
		notice(e, err, true)
		if st.ready {return true}
	}
	shortcuts_apply(st, keys)
	return true
}

shortcuts_close :: proc(e: ^Editor) {
	delete(e.shortcuts.dir)
	delete(e.shortcuts.path)
	e.shortcuts = {}
}

@(private)
shortcut_system_key :: proc(event: s.KeyboardEvent) -> bool {
	// Preserve AltGr character entry and the Windows/Super modifier.
	when ODIN_OS != .Darwin {
		if event.mod & s.KMOD_GUI != {} {return true}
		if event.mod & s.KMOD_RALT != {} && event.mod & s.KMOD_CTRL != {} {return true}
	}
	return event.mod & s.KMOD_MODE != {}
}

@(private)
shortcut_chord :: proc(event: s.KeyboardEvent) -> pref.Chord {
	if shortcut_system_key(event) {return {}}
	ch: pref.Chord
	if event.mod & (s.KMOD_CTRL | s.KMOD_GUI) != {} {ch.mod += {.Primary}}
	if event.mod & s.KMOD_ALT != {} {ch.mod += {.Alt}}
	if event.mod & s.KMOD_SHIFT != {} {ch.mod += {.Shift}}
	switch event.key {
	case s.K_F1 ..= s.K_F12:
		ch.key = pref.KEY_F1 + u8(event.key - s.K_F1)
	case s.K_HOME:
		ch.key = pref.KEY_HOME
	case s.K_DELETE, s.K_BACKSPACE:
		ch.key = pref.KEY_DELETE
	case s.K_A ..= s.K_Z:
		ch.key = 'A' + u8(event.key - s.K_A)
	case s.K_0 ..=
	     s.K_9,
	     s.K_SPACE,
	     s.K_COMMA,
	     s.K_LEFTBRACKET,
	     s.K_RIGHTBRACKET,
	     s.K_MINUS,
	     s.K_EQUALS:
		ch.key = u8(event.key)
	case s.K_PLUS:
		ch.key = '='
	}
	return ch
}

shortcut_key :: proc(e: ^Editor, event: s.KeyboardEvent) -> bool {
	if e.current == nil {return false}
	if e.menu || e.settings.active || shortcut_system_key(event) {return true}
	st := &e.shortcuts
	if !st.ready {shortcuts_apply(st, pref.key_defaults())}
	ch := shortcut_chord(event)
	if ch.key == 0 {return false}
	if .Alt in ch.mod && .Primary not_in ch.mod {
		// Keep temporary listening shortcuts out of the legacy grid mapper.
		listen_key(e, event)
		return true
	}
	// Preserve F1 and Cmd/Ctrl Shift P as alternate routes into search.
	if (ch == pref.Chord{key = pref.KEY_F1} || ch == pref.Chord{'P', {.Primary, .Shift}}) {
		if !event.repeat {open_commands(e)}
		return true
	}
	// The dock can show both editors. Only explicit Arrangement focus
	// gives the shared Delete key to the clip while a roll is open.
	if ch.key == pref.KEY_DELETE {
		if e.space.ready &&
		   e.space.focus == .Arrangement &&
		   e.space.geometry.visible[.Arrangement] &&
		   !e.roll.focused &&
		   e.roll.selection.count == 0 {
			if st.keys[.ClipDelete].key == pref.KEY_DELETE && !event.repeat {
				item := command_item(e, .ClipDelete)
				if menu_enabled(e, item) {dispatch(e, item.action)}
			}
			return true
		}
		cmd := pref.Key_Command.NotesDelete if active_roll(e) else pref.Key_Command.ClipDelete
		return(
			st.keys[cmd].key != pref.KEY_DELETE ||
			(cmd == .NotesDelete && !command_view_visible(e)) \
		)
	}
	slot := st.lookup[transmute(u8)ch.mod][ch.key]
	if slot == 0 {
		// The legacy grid mapper accepts extra modifiers. Swallow obsolete
		// defaults so clearing or moving a binding cannot leave an alias.
		return(
			.Primary in ch.mod ||
			st.moved[transmute(u8)ch.mod][ch.key] ||
			(ch.mod == {.Shift} && st.moved[0][ch.key]) \
		)
	}
	cmd := pref.Key_Command(slot - 1)
	if !event.repeat || cmd == .PatternPrevBar || cmd == .PatternNextBar {
		item := command_item(e, cmd)
		if menu_enabled(
			e,
			item,
		) {dispatch(e, item.action)} else if cmd == .ClipSplit && pair_at(e, e.grid.clip_index) != nil {
			notice(e, LOCKED_TAKE_HINT, true)
		}
	}
	return true
}

is_library_shortcut :: proc(e: ^Editor, event: s.KeyboardEvent) -> bool {
	ch := shortcut_chord(event)
	if ch.key == 0 {return false}
	if !e.shortcuts.ready {return ch == pref.key_info(.ViewLibrary).default}
	return ch == e.shortcuts.keys[.ViewLibrary]
}

@(private)
key_feedback :: proc(p: ^Palette, text: string, problem := false) {
	p.feedback_n = copy(p.feedback[:], text)
	p.problem = problem
}

@(private)
start_binding :: proc(p: ^Palette, index: int) {
	if index < 0 || index >= len(pref.Key_Command) {return}
	if pref.key_fixed(pref.Key_Command(index)) {
		key_feedback(p, "Fixed shortcut · always available", true)
		return
	}
	p.target = index
	p.binding = true
	p.feedback_n = 0
}

@(private)
save_binding :: proc(e: ^Editor, p: ^Palette, ch: pref.Chord) {
	if p.target < 0 || p.target >= len(pref.Key_Command) {return}
	id := pref.Key_Command(p.target)
	keys, err := pref.update_keys(e.shortcuts.dir, id, ch, initial = profile_keys(e))
	if err != "" {key_feedback(p, err, true); return}
	p.binding = false
	shortcuts_apply(&e.shortcuts, keys)
	if p == &e.shortcuts.panel {shortcut_panel_select(e, p.target)}
	e.shortcuts.stamp = stamp(e.shortcuts.path)
	info := pref.key_info(id)
	key_feedback(
		p,
		fmt.tprintf(
			"%s   ·   %s",
			info.title,
			"Shortcut cleared" if ch == {} else string(e.shortcuts.labels[id][:e.shortcuts.sizes[id]]),
		),
	)
}

@(private)
record_shortcut :: proc(e: ^Editor, p: ^Palette, event: s.KeyboardEvent) {
	if event.repeat {return}
	if event.mod & (s.KMOD_CTRL | s.KMOD_GUI | s.KMOD_ALT | s.KMOD_SHIFT) != {} {
		switch event.key {
		case s.K_DELETE, s.K_BACKSPACE, s.K_RETURN, s.K_KP_ENTER:
			key_feedback(p, "Release modifiers to clear or restore the shortcut", true)
			return
		}
	}
	switch event.key {
	case s.K_ESCAPE:
		p.binding = false
		p.feedback_n = 0
		return
	case s.K_LCTRL ..= s.K_RGUI:
		return
	case s.K_DELETE, s.K_BACKSPACE:
		save_binding(e, p, {})
		return
	case s.K_RETURN, s.K_KP_ENTER:
		save_binding(e, p, pref.key_info(pref.Key_Command(p.target)).default)
		return
	}
	ch := shortcut_chord(event)
	if ch.key ==
	   0 {key_feedback(p, "Use " + PRIMARY + "with a letter or digit, or F2–F12", true); return}
	save_binding(e, p, ch)
}
