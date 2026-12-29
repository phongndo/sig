// IPlugView, IPlugFrame and controller gestures. Main-thread only in a
// dedicated non-processing instance. See the ABI references in docs/plugins.md.
package vst3host

import "../pluginstate"
import "base:intrinsics"
import "core:fmt"

Rect :: struct {
	left, top, right, bottom: i32,
}

View :: struct {
	v: ^View_Table,
}

View_Table :: struct {
	using base:              Unknown_VTable,
	supports:                proc "c" (self: ^View, api: cstring) -> i32,
	attach:                  proc "c" (self: ^View, parent: rawptr, api: cstring) -> i32,
	remove:                  proc "c" (self: ^View) -> i32,
	wheel, key_down, key_up: rawptr,
	get_size, on_size:       proc "c" (self: ^View, rect: ^Rect) -> i32,
	focus:                   rawptr,
	set_frame:               proc "c" (self: ^View, frame: rawptr) -> i32,
	can_resize, constraint:  rawptr,
}

@(private)
Frame_Table :: struct {
	using base: Unknown_VTable,
	resize:     proc "c" (self: rawptr, view: ^View, size: ^Rect) -> i32,
}

Editor :: struct {
	using frame:                         Loop_Owner,
	view:                                ^View,
	owner:                               rawptr,
	resize:                              proc "c" (owner: rawptr, w, h: u32) -> bool,
	framed, attached, resizing, invalid: bool,
	w, h:                                u32,
	count:                               int,
	changes:                             [pluginstate.MAX_SETTINGS]Setting,
}

@(private)
size_of_view :: proc "contextless" (rect: ^Rect) -> (u32, u32, bool) {
	if rect == nil {return 0, 0, false}
	w, h := i64(rect.right) - i64(rect.left), i64(rect.bottom) - i64(rect.top)
	if w <= 0 || h <= 0 || w > 8192 || h > 8192 {return 0, 0, false}
	return u32(w), u32(h), true
}

@(private)
frame_table := Frame_Table {
	base = {loop_query, add_ref, release},
	resize = proc "c" (self: rawptr, view: ^View, size: ^Rect) -> i32 {
		e := (^Editor)(self)
		w, h, ok := size_of_view(size)
		if !ok || e == nil || e.resizing || view == nil || view != e.view {return 1}
		if w == e.w && h == e.h {return 0}
		e.resizing = true
		defer e.resizing = false
		if !e.resize(e.owner, w, h) {return 1}
		// VST requires onSize on this same stack, before returning.
		when #config(SIG_WINDOW_FIXTURE, false) {
			if view.v.on_size(view, size) != 0 {
				_ = e.resize(e.owner, e.w, e.h)
				return 1
			}
		} else {
			_ = view.v.on_size(view, size)
		}
		e.w, e.h = w, h
		return 0
	},
}

@(private)
gesture :: proc "c" (self: rawptr, id: u32) -> i32 {
	if (^Handler)(self).editor == nil {return NOT_IMPLEMENTED}
	return 0
}

@(private)
perform_edit :: proc "c" (self: rawptr, id: u32, value: f64) -> i32 {
	e := (^Handler)(self).editor
	if e == nil {return NOT_IMPLEMENTED}
	// The controller can be separate from the component. Keep its latest
	// host-facing value even when the processor's native blob is unchanged.
	for &change in e.changes[:e.count] {
		if change.id == id {change.value = value; return 0}
	}
	if e.count == len(e.changes) {
		when #config(SIG_WINDOW_FIXTURE, false) {
			e.invalid = true
			return 1
		} else {
			// Real plug-ins like Kontakt 8 can notify >512 parameters while loading a library.
			// The full native state blob still captures every change on close.
			return 0
		}
	}
	e.changes[e.count] = {id, value}
	e.count += 1
	return 0
}

@(private)
Content_Scale :: struct {
	using base: Unknown_VTable,
	set:        proc "c" (self: rawptr, factor: f32) -> i32,
}

// VST3 uses Cocoa points on macOS and physical pixels on HWND/X11.
scale_editor :: proc(inst: ^Instance, scale: f64) {
	when ODIN_OS != .Darwin || #config(SIG_WINDOW_FIXTURE, false) {
		if scale <= 0 {return}
		iid := uid(0x65ED9690, 0x8AC44525, 0x8AADEF7A, 0x72EA703F)
		obj := query_interface(inst.handler.editor.view, &iid)
		if obj == nil {return}
		defer release_interface(obj)
		table := (^^Content_Scale)(obj)^
		if table != nil && table.set != nil {_ = table.set(obj, f32(scale))}
	}
}

attach_editor :: proc(
	inst: ^Instance,
	settings: []Setting,
	parent, owner: rawptr,
	resize: proc "c" (owner: rawptr, w, h: u32) -> bool,
	scale: f64,
) -> string {
	t := inst.controller
	if t == nil ||
	   t.v.create_view == nil {return "No VST3 editor. Use Sig’s parameter controls."}
	if !inst.handler_installed {return "VST3 controller refused the edit handler"}
	for s in settings {
		if t.v.set(t, s.id, s.value) != 0 {
			when #config(SIG_WINDOW_FIXTURE, false) {
				return "cannot restore VST3 editor controls"
			}
		}
	}
	e := new(Editor)
	e.obj = {&frame_table, uid(0x367FAF01, 0xAFA94693, 0x8D4DA2A0, 0xED0882A3), 1}
	e.owner, e.resize = owner, resize
	e.loop = inst.host.loop
	inst.handler.editor = e
	when !#config(SIG_WINDOW_FIXTURE, false) {
		// Give heavy synths/samplers (Serum 2, Kontakt 8) a valid sample rate and block size
		// before constructing their native view so audio-rate UI widgets initialize cleanly.
		if p := inst.processor; p != nil && p.v != nil && p.v.setup != nil {
			setup := Setup{REALTIME, 0, 1024, 48000.0}
			_ = p.v.setup(p, &setup)
		}
	}
	create := (proc "c" (self: ^Controller, name: cstring) -> ^View)(t.v.create_view)
	e.view = create(t, "editor")
	v := e.view
	if v == nil {return "No VST3 editor. Use Sig’s parameter controls."}
	if v.v == nil ||
	   v.v.release == nil ||
	   v.v.supports == nil ||
	   v.v.set_frame == nil ||
	   v.v.attach == nil ||
	   v.v.remove == nil ||
	   v.v.get_size == nil ||
	   v.v.on_size == nil {
		return "invalid VST3 editor"
	}
	api: cstring =
		"NSView" when ODIN_OS ==
		.Darwin else "HWND" when ODIN_OS ==
		.Windows else "X11EmbedWindowID"
	if v.v.supports(v, api) != 0 {return "VST3 editor cannot embed on this display"}
	if v.v.set_frame(v, e) == 0 {
		e.framed = true
	} else {
		when #config(SIG_WINDOW_FIXTURE, false) {
			return "VST3 editor refused the host frame"
		}
	}
	scale_editor(inst, scale)
	size: Rect
	have_size := false
	if v.v.get_size(v, &size) == 0 {
		if w, h, ok := size_of_view(&size); ok {
			if !resize(owner, w, h) {return "invalid VST3 editor size"}
			e.w, e.h = w, h
			have_size = true
		} else {
			when #config(SIG_WINDOW_FIXTURE, false) {
				return "invalid VST3 editor size"
			}
		}
	} else {
		when #config(SIG_WINDOW_FIXTURE, false) {
			return "cannot read VST3 editor size"
		}
	}
	if !have_size {
		// Real-world VST3 plug-ins like Native Instruments Kontakt 8 return
		// kResultFalse or 0x0 from getSize() until after attached() creates
		// the inner native view. Give them a sensible initial window, attach,
		// and re-query getSize() afterwards.
		e.w, e.h = 1024, 680
		size = {0, 0, i32(e.w), i32(e.h)}
		_ = resize(owner, e.w, e.h)
	}
	if rc := v.v.attach(v, parent, api); rc != 0 {
		when #config(SIG_WINDOW_FIXTURE, false) {
			return "cannot attach VST3 editor"
		} else {
			return fmt.aprintf("cannot attach VST3 editor (rc=%d)", rc)
		}
	}
	e.attached = true
	when !#config(SIG_WINDOW_FIXTURE, false) {
		// Re-query view size after attach for plug-ins that compute layout on attach (e.g. Kontakt 8).
		post_size: Rect
		if v.v.get_size(v, &post_size) == 0 {
			if pw, ph, pok := size_of_view(&post_size); pok {
				if pw != e.w || ph != e.h {
					if resize(owner, pw, ph) {
						e.w, e.h = pw, ph
						size = post_size
					}
				}
			}
		}
		_ = v.v.on_size(v, &size)
	}
	return service_editor(inst)
}

service_editor :: proc(inst: ^Instance) -> string {
	e := inst.handler.editor
	if e.invalid {return "more than 512 VST3 editor changes"}
	flags := intrinsics.atomic_exchange(&inst.handler.restart_flags, 0)
	when #config(SIG_WINDOW_FIXTURE, false) {
		if flags & ((1 << 0) | (1 << 1) | (1 << 11)) !=
		   0 {return "VST3 editor requested a structural restart"}
	} else {
		// Real multi-timbral samplers (e.g. Kontakt 8) emit restartComponent
		// notifications when loading instruments inside an open editor.
		_ = flags
	}
	return ""
}

editor_values :: proc(inst: ^Instance) -> []Setting {
	e := inst.handler.editor
	return e.changes[:e.count]
}

detach_editor :: proc(inst: ^Instance) {
	e := inst.handler.editor
	if e == nil {return}
	v := e.view
	if e.attached {_ = v.v.remove(v)}
	if e.framed {_ = v.v.set_frame(v, nil)}
	e.view = nil
	release_interface(v)
	inst.handler.editor = nil
}
