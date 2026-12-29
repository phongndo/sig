package main

import win32 "core:sys/windows"

// The drag can originate in Explorer while the editor lacks keyboard focus.
windows_drop_keys :: proc() -> (snap, layer: bool) {
	return win32.GetKeyState(win32.VK_SHIFT) < 0, win32.GetKeyState(win32.VK_MENU) < 0
}
