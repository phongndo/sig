// Native Win32 application menu bar built from the shared command catalog.
// Attaches a system HMENU to the SDL3 window and subclasses its WndProc to
// forward menu invocations into SDL's event queue without reentering editor
// code or double-firing keyboard shortcuts.
package main

import "core:strings"
import win32 "core:sys/windows"
import s "vendor:sdl3"

foreign import user32_menu "system:User32.lib"

@(private = "file", default_calling_convention = "system")
foreign user32_menu {
	DrawMenuBar :: proc(hWnd: win32.HWND) -> win32.BOOL ---
}

@(private = "file")
MENU_ID_BASE :: u16(0x4000)
@(private = "file")
MENU_ID_MAX :: 0x3fff
@(private = "file")
MNC_CLOSE :: win32.LRESULT(1)
@(private = "file")
MIN_CLIENT_W :: i32(1060)
@(private = "file")
MIN_CLIENT_H :: i32(680)

@(private = "file")
MENU_BAR_PROP :: "SigNativeMenuBar"
@(private = "file")
MENU_PREV_PROP :: "SigNativeMenuPrev"

// Win32 owns the menu handles while attached to the window. Neither the
// window subclass nor any menu item stores pointers into a project.
Native_Bar :: struct {
	event:              s.EventType,
	hwnd:               win32.HWND,
	menu:               win32.HMENU,
	prev_wndproc:       win32.WNDPROC,
	items:              []Native_Item,
	item_count:         int,
	group_mnemonics:    [len(MENU_NAMES)][26]bool,
	in_menu:            bool,
	block_alt_menu:     bool,
	had_mnemonic_hint:  bool,
	prev_mnemonic_hint: bool,
	mnemonic_set:       bool,
}

@(private = "file")
Native_Item :: struct {
	submenu:          win32.HMENU,
	id:               u16,
	// Shortcut text lives in mutable editor storage. Cache the generation.
	title:            string,
	key_generation:   u64,
	group_idx:        u8,
	mnemonic_letter:  u8,
	enabled, checked: bool,
}

@(private = "file")
ascii_lower :: proc(ch: byte) -> (u8, bool) {
	if ch >= 'A' && ch <= 'Z' {return ch + 32, true}
	if ch >= 'a' && ch <= 'z' {return ch, true}
	return 0, false
}

@(private = "file")
pick_mnemonic :: proc(title: string, used: ^[26]bool) -> (int, u8) {
	for i in 0 ..< len(title) {
		if i > 0 && title[i - 1] != ' ' {continue}
		if low, ok := ascii_lower(title[i]); ok && !used[low - 'a'] {
			used[low - 'a'] = true
			return i, low
		}
	}
	for i in 0 ..< len(title) {
		if low, ok := ascii_lower(title[i]); ok && !used[low - 'a'] {
			used[low - 'a'] = true
			return i, low
		}
	}
	return -1, 0
}

@(private = "file")
release_mnemonic :: proc(letter: u8, used: ^[26]bool) {
	if letter >= 'a' && letter <= 'z' {used[letter - 'a'] = false}
}

@(private = "file")
format_shortcut :: proc(b: ^strings.Builder, shortcut: string) {
	rest := shortcut
	for len(rest) > 0 {
		if strings.has_prefix(rest, "Ctrl ") {
			strings.write_string(b, "Ctrl+")
			rest = rest[5:]
		} else if strings.has_prefix(rest, "Shift ") {
			strings.write_string(b, "Shift+")
			rest = rest[6:]
		} else if strings.has_prefix(rest, "Alt ") {
			strings.write_string(b, "Alt+")
			rest = rest[4:]
		} else {
			strings.write_string(b, rest)
			break
		}
	}
}

@(private = "file")
format_menu_label :: proc(title, shortcut: string, mnemonic_pos: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(title) {
		if i == mnemonic_pos {strings.write_byte(&b, '&')}
		if title[i] == '&' {
			strings.write_string(&b, "&&")
		} else {
			strings.write_byte(&b, title[i])
		}
	}
	if len(shortcut) > 0 {
		strings.write_byte(&b, '\t')
		format_shortcut(&b, shortcut)
	}
	return strings.to_string(b)
}

@(private = "file")
format_top_label :: proc(group: string) -> string {
	return format_menu_label(group, "", 0 if len(group) > 0 else -1)
}

@(private = "file")
menu_wndproc :: proc "system" (
	hwnd: win32.HWND,
	msg: win32.UINT,
	wparam: win32.WPARAM,
	lparam: win32.LPARAM,
) -> win32.LRESULT {
	bar := (^Native_Bar)(win32.GetPropW(hwnd, win32.L(MENU_BAR_PROP)))
	prev := win32.WNDPROC(rawptr(win32.GetPropW(hwnd, win32.L(MENU_PREV_PROP))))

	if msg == win32.WM_NCDESTROY {
		if bar != nil {
			bar.hwnd = nil
			bar.menu = nil
			bar.prev_wndproc = nil
			bar.in_menu = false
		}
		if prev != nil &&
		   win32.GetWindowLongPtrW(hwnd, win32.GWLP_WNDPROC) ==
			   win32.LONG_PTR(uintptr(rawptr(menu_wndproc))) {
			_ = win32.SetWindowLongPtrW(
				hwnd,
				win32.GWLP_WNDPROC,
				win32.LONG_PTR(uintptr(rawptr(prev))),
			)
		}
		_ = win32.RemovePropW(hwnd, win32.L(MENU_BAR_PROP))
		_ = win32.RemovePropW(hwnd, win32.L(MENU_PREV_PROP))
		if prev != nil {return win32.CallWindowProcW(prev, hwnd, msg, wparam, lparam)}
		return win32.DefWindowProcW(hwnd, msg, wparam, lparam)
	}

	if bar != nil {
		switch msg {
		case win32.WM_ENTERMENULOOP:
			bar.in_menu = true
		case win32.WM_EXITMENULOOP:
			bar.in_menu = false
		case win32.WM_SYSCOMMAND:
			// Preserve Alt+Space for the system window menu, while avoiding
			// accidental menu focus during drags or modal text/comparison modes.
			if (wparam & 0xfff0) == win32.SC_KEYMENU && bar.block_alt_menu && lparam != ' ' {
				return 0
			}
		case win32.WM_MENUCHAR:
			// Suppress the Windows beep on unmatched Alt+<key> outside an open
			// menu while preserving valid Alt+mnemonic navigation.
			if !bar.in_menu {return MNC_CLOSE << 16}
		case win32.WM_COMMAND:
			// Only handle menu item selections (HIWORD == 0, lParam == 0).
			// Keyboard shortcuts run through SDL3 KEY_DOWN; no Win32 HACCEL
			// table is installed, avoiding double firing.
			if win32.HIWORD(win32.DWORD(wparam)) == 0 && lparam == 0 && bar.event != .FIRST {
				id := win32.LOWORD(win32.DWORD(wparam))
				if id >= MENU_ID_BASE {
					index := int(id - MENU_ID_BASE)
					if index >= 0 && index < bar.item_count {
						// Deliver pointer, mnemonic and accessibility invocations
						// in event order after Win32 unwinds its menu loop.
						ev: s.Event
						ev.type = bar.event
						ev.user.code = i32(index)
						_ = s.PushEvent(&ev)
						return 0
					}
				}
			}
		}
	}

	if prev != nil {return win32.CallWindowProcW(prev, hwnd, msg, wparam, lparam)}
	return win32.DefWindowProcW(hwnd, msg, wparam, lparam)
}

native_install :: proc(bar: ^Native_Bar, e: ^Editor) -> bool {
	if bar == nil || e == nil || e.window == nil {return false}
	if bar.menu != nil || bar.hwnd != nil {native_release(bar)}

	props := s.GetWindowProperties(e.window)
	if props == 0 {return false}
	hwnd := win32.HWND(s.GetPointerProperty(props, s.PROP_WINDOW_WIN32_HWND_POINTER, nil))
	if hwnd == nil || !win32.IsWindow(hwnd) {return false}

	event := s.RegisterEvents(1)
	if event == 0 || event == ~u32(0) {return false}

	menu := win32.CreateMenu()
	if menu == nil {return false}

	list := command_items(e)
	bar.event = s.EventType(event)
	bar.menu = menu
	bar.items = make([]Native_Item, len(list))
	bar.item_count = len(list)

	ok := false
	defer if !ok {native_release(bar)}

	for group, i in MENU_NAMES {
		sub := win32.CreatePopupMenu()
		if sub == nil {return false}
		added := 0
		for item, j in list {
			if item.group != group || j > MENU_ID_MAX {continue}
			if menu_separator(item.action) && added > 0 {
				if !win32.AppendMenuW(sub, win32.MF_SEPARATOR, 0, nil) {
					_ = win32.DestroyMenu(sub)
					return false
				}
			}
			pos, letter := pick_mnemonic(item.title, &bar.group_mnemonics[i])
			wlabel := win32.utf8_to_wstring(format_menu_label(item.title, item.shortcut, pos))
			if wlabel == nil {
				_ = win32.DestroyMenu(sub)
				return false
			}
			id := MENU_ID_BASE + u16(j)
			if !win32.AppendMenuW(sub, win32.MF_STRING, win32.UINT_PTR(id), wlabel) {
				_ = win32.DestroyMenu(sub)
				return false
			}
			bar.items[j] = {
				submenu         = sub,
				id              = id,
				title           = item.title,
				key_generation  = e.shortcuts.generation,
				group_idx       = u8(i),
				mnemonic_letter = letter,
				enabled         = true,
			}
			added += 1
		}
		wgroup := win32.utf8_to_wstring(format_top_label(group))
		if wgroup == nil ||
		   !win32.AppendMenuW(menu, win32.MF_POPUP, win32.UINT_PTR(uintptr(sub)), wgroup) {
			_ = win32.DestroyMenu(sub)
			return false
		}
	}

	if !win32.SetMenu(hwnd, menu) {return false}
	bar.hwnd = hwnd

	prev_raw := win32.GetWindowLongPtrW(hwnd, win32.GWLP_WNDPROC)
	if prev_raw == 0 {return false}
	prev := win32.WNDPROC(rawptr(uintptr(prev_raw)))
	if !win32.SetPropW(hwnd, win32.L(MENU_BAR_PROP), win32.HANDLE(bar)) {return false}
	if !win32.SetPropW(hwnd, win32.L(MENU_PREV_PROP), win32.HANDLE(rawptr(prev))) {
		_ = win32.RemovePropW(hwnd, win32.L(MENU_BAR_PROP))
		return false
	}
	bar.prev_wndproc = prev
	if win32.SetWindowLongPtrW(
		   hwnd,
		   win32.GWLP_WNDPROC,
		   win32.LONG_PTR(uintptr(rawptr(menu_wndproc))),
	   ) ==
	   0 {
		_ = win32.RemovePropW(hwnd, win32.L(MENU_BAR_PROP))
		_ = win32.RemovePropW(hwnd, win32.L(MENU_PREV_PROP))
		bar.prev_wndproc = nil
		return false
	}

	prev_hint := s.GetHint(s.HINT_WINDOWS_ENABLE_MENU_MNEMONICS)
	bar.had_mnemonic_hint = prev_hint != nil
	bar.prev_mnemonic_hint = s.GetHintBoolean(s.HINT_WINDOWS_ENABLE_MENU_MNEMONICS, false)
	bar.mnemonic_set = true
	_ = s.SetHint(s.HINT_WINDOWS_ENABLE_MENU_MNEMONICS, "1")

	_ = DrawMenuBar(hwnd)
	cw, ch: i32
	if s.GetWindowSize(e.window, &cw, &ch) && (cw < MIN_CLIENT_W || ch < MIN_CLIENT_H) {
		_ = s.SetWindowSize(e.window, max(cw, MIN_CLIENT_W), max(ch, MIN_CLIENT_H))
	}

	native_sync(bar, e)
	ok = true
	return true
}

native_sync :: proc(bar: ^Native_Bar, e: ^Editor) {
	if bar == nil || e == nil || bar.menu == nil || bar.hwnd == nil {return}
	bar.block_alt_menu =
		e.starter.active ||
		e.settings.active ||
		e.swap.active ||
		e.signature.open ||
		e.midi.menu ||
		e.plugin.active ||
		e.space.menu ||
		e.space.colors.active ||
		e.palette.active ||
		e.rename.active ||
		e.drag.action.op != .None
	items := command_items(e)
	n := min(len(items), len(bar.items))
	for i in 0 ..< n {
		item := items[i]
		ui := &bar.items[i]
		if ui.submenu == nil {continue}

		on := menu_enabled(e, item)
		check := menu_checked(e, item.action)
		state_changed := ui.enabled != on || ui.checked != check
		text_changed := ui.title != item.title || ui.key_generation != e.shortcuts.generation
		if !state_changed && !text_changed {continue}

		mii := win32.MENUITEMINFOW {
			cbSize = size_of(win32.MENUITEMINFOW),
		}
		if state_changed {
			state: win32.UINT = win32.MFS_ENABLED if on else win32.MFS_GRAYED
			if check {state |= win32.MFS_CHECKED}
			mii.fMask |= win32.MIIM_STATE
			mii.fState = state
		}

		new_letter := ui.mnemonic_letter
		old_letter := ui.mnemonic_letter
		if text_changed {
			used := &bar.group_mnemonics[ui.group_idx]
			release_mnemonic(old_letter, used)
			pos: int
			pos, new_letter = pick_mnemonic(item.title, used)
			wlabel := win32.utf8_to_wstring(format_menu_label(item.title, item.shortcut, pos))
			if wlabel != nil {
				mii.fMask |= win32.MIIM_STRING
				mii.dwTypeData = win32.LPWSTR(rawptr(wlabel))
			} else {
				release_mnemonic(new_letter, used)
				if old_letter >= 'a' && old_letter <= 'z' {used[old_letter - 'a'] = true}
				new_letter = old_letter
			}
		}

		if mii.fMask != 0 && win32.SetMenuItemInfoW(ui.submenu, win32.UINT(ui.id), false, &mii) {
			if state_changed {
				ui.enabled = on
				ui.checked = check
			}
			if mii.fMask & win32.MIIM_STRING != 0 {
				ui.title = item.title
				ui.key_generation = e.shortcuts.generation
				ui.mnemonic_letter = new_letter
			}
		} else if text_changed && mii.fMask & win32.MIIM_STRING != 0 {
			used := &bar.group_mnemonics[ui.group_idx]
			release_mnemonic(new_letter, used)
			if old_letter >= 'a' && old_letter <= 'z' {used[old_letter - 'a'] = true}
		}
	}
}

native_release :: proc(bar: ^Native_Bar) {
	if bar == nil {return}
	if bar.mnemonic_set {
		if bar.had_mnemonic_hint {
			_ = s.SetHint(
				s.HINT_WINDOWS_ENABLE_MENU_MNEMONICS,
				"1" if bar.prev_mnemonic_hint else "0",
			)
		} else {
			_ = s.ResetHint(s.HINT_WINDOWS_ENABLE_MENU_MNEMONICS)
		}
	}
	hwnd := bar.hwnd
	menu := bar.menu
	prev := bar.prev_wndproc
	if hwnd != nil && win32.IsWindow(hwnd) {
		_ = win32.RemovePropW(hwnd, win32.L(MENU_BAR_PROP))
		if prev != nil &&
		   win32.GetWindowLongPtrW(hwnd, win32.GWLP_WNDPROC) ==
			   win32.LONG_PTR(uintptr(rawptr(menu_wndproc))) {
			_ = win32.SetWindowLongPtrW(
				hwnd,
				win32.GWLP_WNDPROC,
				win32.LONG_PTR(uintptr(rawptr(prev))),
			)
			_ = win32.RemovePropW(hwnd, win32.L(MENU_PREV_PROP))
		}
		if menu != nil && win32.GetMenu(hwnd) == menu {
			_ = win32.SetMenu(hwnd, nil)
			_ = DrawMenuBar(hwnd)
		}
	}
	if menu != nil {
		_ = win32.DestroyMenu(menu)
	}
	delete(bar.items)
	bar^ = {}
}
