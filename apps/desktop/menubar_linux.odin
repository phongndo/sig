package main

import s "vendor:sdl3"

Native_Bar :: struct {
	event: s.EventType,
}
native_install :: proc(bar: ^Native_Bar, e: ^Editor) -> bool {return false}
native_sync :: proc(bar: ^Native_Bar, e: ^Editor) {}
native_release :: proc(bar: ^Native_Bar) {}
