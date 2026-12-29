// Native Windows window frame styling. Applies a dark titlebar through DWM
// while preserving the standard system window chrome and hit testing.
package main

import win32 "core:sys/windows"
import s "vendor:sdl3"

@(private = "file")
DWMWA_USE_IMMERSIVE_DARK_MODE_PRE_20H1 :: win32.DWORD(19)

Chrome_State :: struct {
	hwnd: win32.HWND,
}

release_chrome :: proc(c: ^Canvas) {
	if c == nil {return}
	c.chrome = {}
}

// Configure a native Windows dark titlebar on an open visible window.
// Returns false because Windows owns the titlebar and window buttons,
// so the client header keeps its standard layout without traffic lights.
unified_chrome :: proc(c: ^Canvas) -> bool {
	if c == nil || c.window == nil {return false}
	props := s.GetWindowProperties(c.window)
	if props == 0 {return false}
	hwnd := win32.HWND(s.GetPointerProperty(props, s.PROP_WINDOW_WIN32_HWND_POINTER, nil))
	if hwnd == nil {return false}

	c.chrome.hwnd = hwnd
	sync_native_appearance(c, dark_background(c.theme.bg))
	return false
}
sync_native_appearance :: proc(c: ^Canvas, active: bool) {
	hwnd := c.chrome.hwnd
	if hwnd == nil {return}
	dark := win32.BOOL(active)
	hr := win32.DwmSetWindowAttribute(
		hwnd,
		win32.DWORD(win32.DWMWINDOWATTRIBUTE.DWMWA_USE_IMMERSIVE_DARK_MODE),
		&dark,
		size_of(dark),
	)
	if hr < 0 {
		// Windows 10 builds 17763-18363 (before 20H1) used attribute 19.
		hr = win32.DwmSetWindowAttribute(
			hwnd,
			DWMWA_USE_IMMERSIVE_DARK_MODE_PRE_20H1,
			&dark,
			size_of(dark),
		)
	}
	if hr >= 0 {
		_ = win32.SetWindowPos(
			hwnd,
			nil,
			0,
			0,
			0,
			0,
			win32.SWP_NOMOVE |
			win32.SWP_NOSIZE |
			win32.SWP_NOZORDER |
			win32.SWP_NOACTIVATE |
			win32.SWP_FRAMECHANGED,
		)
	}
}

chrome_set_exclusions :: proc(c: ^Canvas, drag_height: int, boxes: []Box) {
}
