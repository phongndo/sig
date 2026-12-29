// Linux stub for unified titlebar chrome. Native unified titlebars are macOS-only.
package main

Chrome_State :: struct {}
release_chrome :: proc(c: ^Canvas) {}

unified_chrome :: proc(c: ^Canvas) -> bool {
	return false
}

chrome_set_exclusions :: proc(c: ^Canvas, drag_height: int, boxes: []Box) {
}
sync_native_appearance :: proc(c: ^Canvas, dark: bool) {}
