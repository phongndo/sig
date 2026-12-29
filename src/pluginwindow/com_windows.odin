#+build windows
package pluginwindow

import win32 "core:sys/windows"

@(private)
com_init :: proc() -> bool {
	hr := win32.CoInitializeEx(nil, win32.COINIT.APARTMENTTHREADED)
	// S_OK (0) or S_FALSE (1) both mean STA COM is active and needs CoUninitialize.
	return hr == 0 || hr == 1
}

@(private)
com_uninit :: proc(owned: bool) {
	if owned {win32.CoUninitialize()}
}
