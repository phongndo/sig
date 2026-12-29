#+build !windows
package pluginwindow

@(private)
com_init :: proc() -> bool {
	return false
}

@(private)
com_uninit :: proc(owned: bool) {
	_ = owned
}
