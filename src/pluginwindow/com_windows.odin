#+build windows
package pluginwindow

foreign import ole32 "system:ole32.lib"

@(default_calling_convention = "system")
foreign ole32 {
	OleInitialize :: proc(pvReserved: rawptr) -> i32 ---
	OleUninitialize :: proc() ---
}

@(private)
com_init :: proc() -> bool {
	// OleInitialize initializes BOTH STA COM and OLE drag-and-drop / clipboard /
	// WebView2 embedding required by Native Instruments Kontakt 8 and Xfer Serum 2.
	hr := OleInitialize(nil)
	// S_OK (0) or S_FALSE (1) both require a matching OleUninitialize call.
	return hr == 0 || hr == 1
}

@(private)
com_uninit :: proc(owned: bool) {
	if owned {OleUninitialize()}
}
