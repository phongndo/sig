// Native macOS unified titlebar chrome. Extends SDL's content view under the
// transparent titlebar using public AppKit selectors and routes unused top-row
// clicks to native window dragging via SDL_SetWindowHitTest.
package main

import "base:intrinsics"
import cffi "core:c"
import objc "core:sys/darwin/ObjectiveC"
import s "vendor:sdl3"

CHROME_TRAFFIC_W :: 82
CHROME_TRAFFIC_H :: 30
CHROME_MAX_EXCLUSIONS :: 4

@(private = "file")
CHROME_EDGE_RESIZE :: 4

@(private = "file")
NS_WINDOW_STYLE_MASK_FULL_SIZE_CONTENT_VIEW :: cffi.ulong(1 << 15)
@(private = "file")
NS_WINDOW_TITLE_HIDDEN :: cffi.long(1)
@(private = "file")
NS_TITLEBAR_SEPARATOR_STYLE_NONE :: cffi.long(1)

@(require) foreign import appkit "system:AppKit.framework"

@(private = "file")
foreign appkit {
	@(link_name = "NSAppearanceNameDarkAqua")
	NSAppearanceNameDarkAqua: ^NSString
	@(link_name = "NSAppearanceNameAqua")
	NSAppearanceNameAqua: ^NSString
}

@(private = "file", objc_class = "NSAutoreleasePool")
NSAutoreleasePool :: struct {
	using _: intrinsics.objc_object,
}

@(private = "file", objc_class = "NSString")
NSString :: struct {
	using _: intrinsics.objc_object,
}

@(private = "file", objc_class = "NSAppearance")
NSAppearance :: struct {
	using _: intrinsics.objc_object,
}

@(private = "file", objc_class = "NSWindow")
NSWindow :: struct {
	using _: intrinsics.objc_object,
}

@(private = "file", objc_class = "NSView")
NSView :: struct {
	using _: intrinsics.objc_object,
}

@(private = "file", objc_class = "NSEvent")
Pointer_Event :: struct {
	using _: intrinsics.objc_object,
}

// During an external drag AppKit can handle modifier keys without
// delivering the matching keyboard events to our SDL window.
appkit_drop_keys :: proc() -> (snap, layer: bool) {
	SHIFT :: 1 << 17
	OPTION :: 1 << 19
	flags := intrinsics.objc_send(uint, Pointer_Event, "modifierFlags")
	return flags & SHIFT != 0, flags & OPTION != 0
}

@(private = "file")
NSPoint :: struct {
	x, y: f64,
}

Chrome_State :: struct {
	drag_height:   int,
	exclude_count: int,
	exclude:       [CHROME_MAX_EXCLUSIONS]Box,
	native:        ^NSWindow,
	monitor:       objc.id,
	captured:      uint,
	precise:       u32,
}

// AppKit reports titlebar clicks in window coordinates. SDL normally
// reuses its last motion for button events, which can be outside the
// control after a focus switch. Use the actual point for every gesture.
@(private = "file")
title_pointer :: proc "c" (event: ^Pointer_Event, c: ^Canvas) -> ^Pointer_Event {
	st := &c.chrome

	if intrinsics.objc_send(^NSWindow, event, "window") != st.native {return event}
	pt := intrinsics.objc_send(NSPoint, event, "locationInWindow")
	x, y := f32(pt.x), f32(f64(c.h) - pt.y)
	ev: s.Event
	kind := intrinsics.objc_send(uint, event, "type")
	if kind == 22 {
		// SDL's wheel event drops both the precision bit and momentum phase.
		// Keep their identity in two registered event types. Use the same
		// signed wheel units as SDL and route through the normal event queue.
		if st.precise == 0 ||
		   !intrinsics.objc_send(objc.BOOL, event, "hasPreciseScrollingDeltas") {return event}
		momentum := intrinsics.objc_send(uint, event, "momentumPhase") != 0
		ev.type = s.EventType(st.precise + u32(momentum))
		ev.wheel.mouse_x, ev.wheel.mouse_y = x, y
		ev.wheel.x = -f32(intrinsics.objc_send(f64, event, "scrollingDeltaX")) * 0.1
		ev.wheel.y = f32(intrinsics.objc_send(f64, event, "scrollingDeltaY")) * 0.1
		if !momentum {
			// A zero-delta begin still fixes the target for the next packets.
			NS_PHASE_BEGAN :: 1 << 0
			NS_PHASE_CANCELLED :: 1 << 4
			NS_PHASE_MAY_BEGIN :: 1 << 5
			phase := intrinsics.objc_send(uint, event, "phase")
			switch phase {
			case NS_PHASE_MAY_BEGIN, NS_PHASE_BEGAN:
				// Resting fingers can stop a glide without ever scrolling.
				// An actual begin will anchor again at its own position.
				ev.wheel.integer_y = SCROLL_BEGAN
			case NS_PHASE_CANCELLED:
				ev.wheel.integer_y = SCROLL_CANCELLED
			case 0:
			case:
				ev.wheel.integer_y = SCROLL_CHANGED
			}
		}
		if ev.wheel.x == 0 &&
		   ev.wheel.y == 0 &&
		   ev.wheel.integer_y != SCROLL_BEGAN &&
		   ev.wheel.integer_y != SCROLL_CANCELLED {return nil}
		// Preserve spacing within a batch. SDL_PushEvent would timestamp all
		// queued packets at dispatch, making a slow gesture look high-rate.
		// These private timestamps are boot-relative and used only for gaps.
		ev.wheel.timestamp = u64(intrinsics.objc_send(f64, event, "timestamp") * 1e9)
		if s.PushEvent(&ev) {return nil}
		return event
	}
	button := uint(1) if kind == 1 || kind == 2 || kind == 6 else uint(3)
	if kind == 1 || kind == 3 {
		if y < 3 || y >= HEADER || x < CHROME_TRAFFIC_W || x >= f32(c.w - 4) {return event}
		over_control := false
		for i in 0 ..< st.exclude_count {
			b := st.exclude[i]
			if int(x) >= b.x &&
			   int(x) < b.x + b.w &&
			   int(y) >= b.y &&
			   int(y) < b.y + b.h {over_control = true; break}
		}
		if !over_control {return event}
		st.captured = button
	} else if st.captured != button {return event}
	if kind == 2 || kind == 4 {st.captured = 0}
	switch kind {
	case 1, 2, 3, 4:
		// left/right down/up
		down := kind == 1 || kind == 3
		ev.type = .MOUSE_BUTTON_DOWN if down else .MOUSE_BUTTON_UP
		ev.button.x, ev.button.y = x, y
		ev.button.button = 1 if kind <= 2 else 3
		ev.button.down = down
		ev.button.clicks = u8(clamp(intrinsics.objc_send(int, event, "clickCount"), 0, 255))
	case 6, 7:
		// left/right drag
		ev.type = .MOUSE_MOTION
		ev.motion.x, ev.motion.y = x, y
	case:
		return event
	}
	_ = s.PushEvent(&ev)
	return nil
}

// Only the local application receives this monitor. A pointer to the
// main-thread canvas lives until the monitor is removed before destruction.
release_chrome :: proc(c: ^Canvas) {
	if c.chrome.monitor != nil {
		intrinsics.objc_send(nil, Pointer_Event, "removeMonitor:", c.chrome.monitor)
		c.chrome.monitor = nil
	}
}

// Update the draggable top band height and interactive exclusion rectangles
// (in window logical points). Main thread only. Pass drag_height = 0 to
// temporarily disable dragging (e.g. while a menu or modal drag is active).
chrome_set_exclusions :: proc(c: ^Canvas, drag_height: int, boxes: []Box) {
	chrome_state := &c.chrome
	chrome_state.drag_height = max(0, drag_height)
	n := min(len(boxes), CHROME_MAX_EXCLUSIONS)
	for i in 0 ..< n {chrome_state.exclude[i] = boxes[i]}
	chrome_state.exclude_count = n
}

@(private)
chrome_hit_test :: proc "c" (win: ^s.Window, area: ^s.Point, data: rawptr) -> s.HitTestResult {
	if win == nil || area == nil || data == nil {return .NORMAL}
	if .FULLSCREEN in s.GetWindowFlags(win) {return .NORMAL}
	st := (^Chrome_State)(data)
	x, y := int(area.x), int(area.y)
	if y < CHROME_EDGE_RESIZE || y >= st.drag_height || x < CHROME_EDGE_RESIZE {return .NORMAL}
	w, h: i32
	if s.GetWindowSize(win, &w, &h) && x >= int(w) - CHROME_EDGE_RESIZE {return .NORMAL}
	// Never intercept clicks on the native traffic lights at top-left.
	if x < CHROME_TRAFFIC_W && y < CHROME_TRAFFIC_H {return .NORMAL}
	for i in 0 ..< st.exclude_count {
		b := st.exclude[i]
		if b.x <= x && x < b.x + b.w && b.y <= y && y < b.y + b.h {return .NORMAL}
	}
	return .DRAGGABLE
}

// Configure a native macOS unified dark titlebar on an open visible window.
// Call on the main thread after open_canvas (never for hidden/snapshot windows).
unified_chrome :: proc(c: ^Canvas) -> bool {
	if c == nil || c.window == nil {return false}
	props := s.GetWindowProperties(c.window)
	if props == 0 {return false}
	raw := s.GetPointerProperty(props, s.PROP_WINDOW_COCOA_WINDOW_POINTER, nil)
	if raw == nil {return false}

	c.chrome.drag_height = CHROME_TRAFFIC_H
	if !s.SetWindowHitTest(c.window, chrome_hit_test, &c.chrome) {
		c.chrome.drag_height = 0
		return false
	}

	pool := intrinsics.objc_send(^NSAutoreleasePool, NSAutoreleasePool, "alloc")
	pool = intrinsics.objc_send(^NSAutoreleasePool, pool, "init")
	defer intrinsics.objc_send(nil, pool, "drain")

	nswin := (^NSWindow)(raw)
	content := intrinsics.objc_send(^NSView, nswin, "contentView")
	if content == nil {return false}
	c.chrome.native = nswin
	c.chrome.precise = s.RegisterEvents(2)
	pointer_mask :: uint(1 << 1 | 1 << 2 | 1 << 3 | 1 << 4 | 1 << 6 | 1 << 7 | 1 << 22)
	handler := intrinsics.objc_block(c, title_pointer)
	c.chrome.monitor = intrinsics.objc_send(
		objc.id,
		Pointer_Event,
		"addLocalMonitorForEventsMatchingMask:handler:",
		pointer_mask,
		handler,
	)
	if c.chrome.monitor == nil {return false}
	// Changing style can reset the content view's nextResponder. SDL
	// attaches its event listener there; keep it across the style change.
	responder := intrinsics.objc_send(objc.id, content, "nextResponder")
	intrinsics.objc_send(nil, content, "setNextResponder:", objc.id(nil))
	mask := intrinsics.objc_send(cffi.ulong, nswin, "styleMask")
	intrinsics.objc_send(
		nil,
		nswin,
		"setStyleMask:",
		mask | NS_WINDOW_STYLE_MASK_FULL_SIZE_CONTENT_VIEW,
	)
	intrinsics.objc_send(nil, content, "setNextResponder:", responder)
	intrinsics.objc_send(nil, nswin, "setTitlebarAppearsTransparent:", objc.BOOL(true))
	intrinsics.objc_send(nil, nswin, "setTitleVisibility:", NS_WINDOW_TITLE_HIDDEN)
	intrinsics.objc_send(nil, nswin, "setMovableByWindowBackground:", objc.BOOL(false))

	sep_sel := objc.sel_registerName("setTitlebarSeparatorStyle:")
	if intrinsics.objc_send(objc.BOOL, nswin, "respondsToSelector:", sep_sel) {
		intrinsics.objc_send(
			nil,
			nswin,
			"setTitlebarSeparatorStyle:",
			NS_TITLEBAR_SEPARATOR_STYLE_NONE,
		)
	}

	sync_native_appearance(c, dark_background(c.theme.bg))
	if c.renderer != nil {_ = resize_canvas(c)}
	return true
}

sync_native_appearance :: proc(c: ^Canvas, dark: bool) {
	if c.window == nil {return}
	props := s.GetWindowProperties(c.window)
	nswin := (^NSWindow)(s.GetPointerProperty(props, s.PROP_WINDOW_COCOA_WINDOW_POINTER, nil))
	if nswin == nil {return}
	name := NSAppearanceNameDarkAqua if dark else NSAppearanceNameAqua
	if name == nil {return}
	pool := intrinsics.objc_send(^NSAutoreleasePool, NSAutoreleasePool, "new")
	defer intrinsics.objc_send(nil, pool, "drain")
	if appearance := intrinsics.objc_send(^NSAppearance, NSAppearance, "appearanceNamed:", name);
	   appearance != nil {
		intrinsics.objc_send(nil, nswin, "setAppearance:", appearance)
	}
}
