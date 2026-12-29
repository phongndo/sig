package main

import "base:intrinsics"
import "core:fmt"
import "core:strings"
import objc "core:sys/darwin/ObjectiveC"
import s "vendor:sdl3"

// AppKit owns the menus. The bar owns the action target until it removes its
// menus. Neither the target nor any item contains pointers into a project.
@(private = "file", objc_class = "NSApplication")
Application :: struct {
	using _: intrinsics.objc_object,
}
@(private = "file", objc_class = "NSMenu")
Menu :: struct {
	using _: intrinsics.objc_object,
}
@(private = "file", objc_class = "NSMenuItem")
Menu_Item :: struct {
	using _: intrinsics.objc_object,
}
@(private = "file", objc_class = "NSString")
Menu_Text :: struct {
	using _: intrinsics.objc_object,
}
@(private = "file", objc_class = "NSAutoreleasePool")
Menu_Pool :: struct {
	using _: intrinsics.objc_object,
}
@(private = "file", objc_class = "NSEvent")
Menu_Event :: struct {
	using _: intrinsics.objc_object,
}
@(private = "file", objc_class = "NSObject")
Menu_Target :: struct {
	using _: intrinsics.objc_object,
}

Native_Bar :: struct {
	event:                s.EventType,
	main:                 ^Menu,
	application:          ^Menu,
	settings_item:        ^Menu_Item,
	settings_placeholder: ^Menu_Item,
	settings_index:       int,
	target:               ^Menu_Target,
	groups:               [len(MENU_NAMES)]^Menu_Item,
	items:                []Native_Item,
}
Native_Item :: struct {
	handle:           ^Menu_Item,
	// The catalog uses literal strings for all action names.
	title:            string,
	key_generation:   u64,
	enabled, checked: bool,
}

@(private = "file")
ns :: proc(text: string) -> ^Menu_Text {
	return intrinsics.objc_send(
		^Menu_Text,
		Menu_Text,
		"stringWithUTF8String:",
		strings.clone_to_cstring(text, context.temp_allocator),
	)
}

@(private = "file")
COMMAND_FLAG :: uint(1 << 20)

@(private = "file")
action_selected :: proc "c" (_: objc.id, _: objc.SEL, item: ^Menu_Item) {
	// SDL_Cocoa forwards key presses to the SDL queue *before* AppKit
	// resolves menu shortcuts. Let Sig's normal key handler run once.
	app := intrinsics.objc_send(^Application, Application, "sharedApplication")
	event := intrinsics.objc_send(^Menu_Event, app, "currentEvent")
	if event != nil &&
	   intrinsics.objc_send(uint, event, "type") == 10 &&
	   intrinsics.objc_send(uint, event, "modifierFlags") & COMMAND_FLAG != 0 {return}

	// Deliver pointer and accessibility invocations in event order, after
	// AppKit has unwound its tracking loop. Don't reenter editor code here.
	tag := intrinsics.objc_send(int, item, "tag")
	ev: s.Event
	ev.type = s.EventType(tag >> 16)
	ev.user.code = i32(tag & 0xffff)
	_ = s.PushEvent(&ev)
}

@(private = "file")
menu_shortcut :: proc(hint: string) -> (string, uint) {
	if !strings.has_prefix(hint, "Cmd ") {return "", 0}
	key := hint[4:]
	mask := COMMAND_FLAG
	if strings.has_prefix(key, "Shift ") {key = key[6:]; mask |= 1 << 17}
	if strings.has_prefix(key, "Alt ") {key = key[4:]; mask |= 1 << 19}
	if len(key) != 1 {return "", 0}
	return strings.to_lower(key, context.temp_allocator), mask
}

// AppKit command equivalents participate in native menu highlighting.
// Show unmodified keys and function keys as labels so Cocoa cannot intercept
// live notes or text before the editor routes the SDL event.
@(private = "file")
menu_title :: proc(item: Palette_Item, equivalent: string) -> ^Menu_Text {
	if equivalent == "" &&
	   item.shortcut != "" {return ns(fmt.tprintf("%s    %s", item.title, item.shortcut))}
	return ns(item.title)
}

// SDL supplies an inactive Settings item on some macOS versions. Identify
// it by its localized menu's Command-comma equivalent. Keep the original
// item intact (including its target and title) for teardown.
@(private = "file")
settings_menu_index :: proc(bar: ^Native_Bar) -> int {
	menu := bar.application
	n := intrinsics.objc_send(int, menu, "numberOfItems")
	comma := ns(",")
	for i in 0 ..< n {
		item := intrinsics.objc_send(^Menu_Item, menu, "itemAtIndex:", i)
		key := intrinsics.objc_send(^Menu_Text, item, "keyEquivalent")
		if !intrinsics.objc_send(objc.BOOL, key, "isEqualToString:", comma) {continue}
		if intrinsics.objc_send(uint, item, "keyEquivalentModifierMask") != COMMAND_FLAG {continue}
		bar.settings_placeholder = intrinsics.objc_send(^Menu_Item, item, "retain")
		intrinsics.objc_send(nil, menu, "removeItem:", item)
		return i
	}
	return min(1, n)
}

native_install :: proc(bar: ^Native_Bar, e: ^Editor) -> bool {
	pool := intrinsics.objc_send(^Menu_Pool, Menu_Pool, "new")
	defer intrinsics.objc_send(nil, pool, "drain")
	app := intrinsics.objc_send(^Application, Application, "sharedApplication")
	bar.main = intrinsics.objc_send(^Menu, app, "mainMenu")
	if bar.main == nil || intrinsics.objc_send(int, bar.main, "numberOfItems") < 1 {return false}
	sel := objc.sel_registerName("performSigCommand:")
	cls := objc.objc_getClass("SigMenuTarget")
	if cls == nil {
		cls = objc.objc_allocateClassPair(objc.objc_getClass("NSObject"), "SigMenuTarget", 0)
		if cls == nil {return false}
		if !objc.class_addMethod(cls, sel, cast(objc.IMP)action_selected, "v@:@") {
			objc.objc_disposeClassPair(cls)
			return false
		}
		objc.objc_registerClassPair(cls)
	}
	event := s.RegisterEvents(1)
	if event == 0 {return false}
	bar.event = s.EventType(event)
	instance := (^Menu_Target)(objc.class_createInstance(cls, 0))
	bar.target = intrinsics.objc_send(^Menu_Target, instance, "init")
	if bar.target == nil {return false}
	app_item := intrinsics.objc_send(^Menu_Item, bar.main, "itemAtIndex:", int(0))
	bar.application = intrinsics.objc_send(^Menu, app_item, "submenu")
	list := command_items(e)
	bar.items = make([]Native_Item, len(list))
	// Preserve the existing Sig and Window menus, their system actions
	// and automatically managed Services, document and fullscreen entries.
	for group, i in MENU_NAMES {
		title := ns(group)
		sub := intrinsics.objc_send(^Menu, Menu, "alloc")
		sub = intrinsics.objc_send(^Menu, sub, "initWithTitle:", title)
		intrinsics.objc_send(nil, sub, "setAutoenablesItems:", objc.BOOL(false))
		head := intrinsics.objc_send(
			^Menu_Item,
			bar.main,
			"insertItemWithTitle:action:keyEquivalent:atIndex:",
			title,
			objc.SEL(nil),
			ns(""),
			i + 1,
		)
		intrinsics.objc_send(nil, head, "setSubmenu:", sub)
		bar.groups[i] = head
		for item, j in list {
			if item.group != group {continue}
			if menu_separator(item.action) {
				line := intrinsics.objc_send(^Menu_Item, Menu_Item, "separatorItem")
				intrinsics.objc_send(nil, sub, "addItem:", line)
			}
			key, mods := menu_shortcut(item.shortcut)
			h: ^Menu_Item
			if item.action.op == .Settings && bar.application != nil {
				bar.settings_index = settings_menu_index(bar)
				h = intrinsics.objc_send(
					^Menu_Item,
					bar.application,
					"insertItemWithTitle:action:keyEquivalent:atIndex:",
					menu_title(item, key),
					sel,
					ns(key),
					bar.settings_index,
				)
				bar.settings_item = h
			} else {
				h = intrinsics.objc_send(
					^Menu_Item,
					sub,
					"addItemWithTitle:action:keyEquivalent:",
					menu_title(item, key),
					sel,
					ns(key),
				)
			}
			intrinsics.objc_send(nil, h, "setKeyEquivalentModifierMask:", mods)
			intrinsics.objc_send(nil, h, "setTarget:", bar.target)
			intrinsics.objc_send(nil, h, "setTag:", int(event) << 16 | j)
			bar.items[j] = {
				handle         = h,
				title          = item.title,
				key_generation = e.shortcuts.generation,
				enabled        = true,
			}
		}
		intrinsics.objc_send(nil, sub, "release")
	}
	native_sync(bar, e)
	return true
}

native_sync :: proc(bar: ^Native_Bar, e: ^Editor) {
	if bar.target == nil {return}
	for item, i in command_items(e) {
		ui := &bar.items[i]
		if ui.handle == nil {continue}
		on := menu_enabled(e, item)
		if ui.enabled != on {
			intrinsics.objc_send(nil, ui.handle, "setEnabled:", on)
			ui.enabled = on
		}
		check := menu_checked(e, item.action)
		if ui.checked != check {
			intrinsics.objc_send(nil, ui.handle, "setState:", int(check))
			ui.checked = check
		}
		if ui.title != item.title || ui.key_generation != e.shortcuts.generation {
			pool := intrinsics.objc_send(^Menu_Pool, Menu_Pool, "new")
			key, mods := menu_shortcut(item.shortcut)
			intrinsics.objc_send(nil, ui.handle, "setTitle:", menu_title(item, key))
			intrinsics.objc_send(nil, ui.handle, "setKeyEquivalent:", ns(key))
			intrinsics.objc_send(nil, ui.handle, "setKeyEquivalentModifierMask:", mods)
			ui.key_generation = e.shortcuts.generation
			intrinsics.objc_send(nil, pool, "drain")
			ui.title = item.title
		}
	}
}

native_release :: proc(bar: ^Native_Bar) {
	if bar.target == nil {return}
	if bar.settings_item !=
	   nil {intrinsics.objc_send(nil, bar.application, "removeItem:", bar.settings_item)}
	if original := bar.settings_placeholder; original != nil {
		at := min(bar.settings_index, intrinsics.objc_send(int, bar.application, "numberOfItems"))
		intrinsics.objc_send(nil, bar.application, "insertItem:atIndex:", original, at)
		intrinsics.objc_send(nil, original, "release")
	}
	for handle in bar.groups {intrinsics.objc_send(nil, bar.main, "removeItem:", handle)}
	intrinsics.objc_send(nil, bar.target, "release")
	delete(bar.items)
	bar^ = {}
}
