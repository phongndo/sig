package pluginwindow

import "base:intrinsics"

@(private, objc_class = "NSWindow")
Window :: struct {
	using _: intrinsics.objc_object,
}
@(private, objc_class = "NSView")
View :: struct {
	using _: intrinsics.objc_object,
}

@(private)
content_view :: proc(window: rawptr) -> rawptr {
	if window == nil {return nil}
	return intrinsics.objc_send(^View, (^Window)(window), "contentView")
}

// The fixture child uses SDL dummy video and a detached AppKit view.
// No NSApplication activation, visible window or event injection.
when FIXTURE {
	@(private)
	fixture_view :: proc() -> rawptr {
		view := intrinsics.objc_send(^View, View, "alloc")
		return intrinsics.objc_send(^View, view, "init")
	}
	@(private)
	release_fixture_view :: proc(parent: rawptr) {intrinsics.objc_send(
			nil,
			(^View)(parent),
			"release",
		)}
}
