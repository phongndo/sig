// CLAP embedded GUI and timer support. Only the isolated window worker
// advertises these interfaces, including during plug-in initialization.
package claphost

import "../pluginhost/eventloop"
import "base:intrinsics"

@(private)
Window :: struct {
	api:    cstring,
	handle: rawptr,
}

@(private)
GUI :: struct {
	supported:                 proc "c" (p: ^Plugin, api: cstring, floating: bool) -> bool,
	preferred:                 rawptr,
	create:                    proc "c" (p: ^Plugin, api: cstring, floating: bool) -> bool,
	destroy:                   proc "c" (p: ^Plugin),
	scale:                     proc "c" (p: ^Plugin, scale: f64) -> bool,
	size:                      proc "c" (p: ^Plugin, w, h: ^u32) -> bool,
	can_resize, hints, adjust: rawptr,
	set_size:                  proc "c" (p: ^Plugin, w, h: u32) -> bool,
	parent:                    proc "c" (p: ^Plugin, window: ^Window) -> bool,
	transient, title:          rawptr,
	show, hide:                proc "c" (p: ^Plugin) -> bool,
}

@(private)
GUI_Host :: struct {
	hints:      proc "c" (host: ^Host),
	resize:     proc "c" (host: ^Host, w, h: u32) -> bool,
	show, hide: proc "c" (host: ^Host) -> bool,
	closed:     proc "c" (host: ^Host, destroyed: bool),
}

@(private)
Timer :: struct {
	period, next: u64,
}
@(private)
Timer_Host :: struct {
	start: proc "c" (host: ^Host, period: u32, id: ^Id) -> bool,
	stop:  proc "c" (host: ^Host, id: Id) -> bool,
}
@(private)
Timer_Ext :: struct {
	tick: proc "c" (plugin: ^Plugin, id: Id),
}

Editor :: struct {
	gui:            ^GUI,
	created, shown: bool,
	w, h:           u32,
	resize:         proc "c" (owner: rawptr, w, h: u32) -> bool,
	owner:          rawptr,
	// GUI requests can originate on arbitrary plug-in threads.
	pending:        u64,
	closed:         u32,
	// Timers are registered, delivered and removed on the main thread.
	timer:          ^Timer_Ext,
	fd:             ^FD_Ext,
	files:          eventloop.Watches,
	timers:         [64]Timer,
	now:            u64,
}

@(private)
editor_of :: proc "contextless" (host: ^Host) -> ^Editor {
	return (^Instance)(host.host_data).editor
}

@(private)
timer_host := Timer_Host {
	start = proc "c" (host: ^Host, period: u32, id: ^Id) -> bool {
		if id == nil {return false}
		e := editor_of(host)
		for &t, i in e.timers {
			if t.period != 0 {continue}
			t.period = max(8, u64(period))
			t.next = e.now + t.period
			id^ = Id(i)
			return true
		}
		return false
	},
	stop = proc "c" (host: ^Host, id: Id) -> bool {
		e := editor_of(host)
		if id >= len(e.timers) || e.timers[id].period == 0 {return false}
		e.timers[id] = {}
		return true
	},
}

@(private)
gui_host := GUI_Host {
	hints = proc "c" (host: ^Host) {},
	resize = proc "c" (host: ^Host, w, h: u32) -> bool {
		if w == 0 || h == 0 || w > 8192 || h > 8192 {return false}
		intrinsics.atomic_store(&editor_of(host).pending, u64(w) << 32 | u64(h))
		return true
	},
	show = proc "c" (host: ^Host) -> bool {return false},
	hide = proc "c" (host: ^Host) -> bool {return false},
	closed = proc "c" (host: ^Host, destroyed: bool) {
		intrinsics.atomic_or(&editor_of(host).closed, 2 if destroyed else 1)
	},
}

attach_editor :: proc(
	inst: ^Instance,
	parent, owner: rawptr,
	resize: proc "c" (owner: rawptr, w, h: u32) -> bool,
	scale: f64,
) -> string {
	if inst.editor == nil || inst.state != .Initialized {return "invalid CLAP editor state"}
	e, p := inst.editor, inst.plugin
	e.resize, e.owner = resize, owner
	e.timer = (^Timer_Ext)(p.get_extension(p, "clap.timer-support"))
	when eventloop.SUPPORTED {e.fd = (^FD_Ext)(p.get_extension(p, "clap.posix-fd-support"))}
	g := (^GUI)(p.get_extension(p, "clap.gui"))
	if g == nil {return "No CLAP editor. Use Sig’s parameter controls."}
	if g.supported == nil ||
	   g.create == nil ||
	   g.destroy == nil ||
	   g.size == nil ||
	   g.parent == nil ||
	   g.show == nil ||
	   g.hide == nil {return "invalid CLAP GUI extension"}
	api: cstring = "cocoa" when ODIN_OS == .Darwin else "win32" when ODIN_OS == .Windows else "x11"
	if !g.supported(p, api, false) {return "CLAP editor cannot embed on this display"}
	e.gui = g
	if !g.create(p, api, false) {return "cannot create CLAP editor"}
	e.created = true
	scale_editor(inst, scale)
	have_size := g.size(p, &e.w, &e.h) && resize(owner, e.w, e.h)
	if !have_size {
		when #config(SIG_WINDOW_FIXTURE, false) {
			return "invalid CLAP editor size"
		} else {
			e.w, e.h = 1024, 680
			_ = resize(owner, e.w, e.h)
		}
	}
	window := Window{api, parent}
	if !g.parent(p, &window) {return "cannot attach CLAP editor"}
	if !g.show(p) {return "cannot show CLAP editor"}
	when !#config(SIG_WINDOW_FIXTURE, false) {
		if !have_size {
			pw, ph: u32
			if g.size(p, &pw, &ph) && pw > 0 && ph > 0 && pw <= 8192 && ph <= 8192 {
				if resize(owner, pw, ph) {e.w, e.h = pw, ph}
			}
		}
	}
	e.shown = true
	return ""
}

scale_editor :: proc(inst: ^Instance, scale: f64) {
	when ODIN_OS != .Darwin {
		if g := inst.editor.gui; g.scale != nil && scale > 0 {_ = g.scale(inst.plugin, scale)}
	}
}

service_editor :: proc(
	inst: ^Instance,
	now_ms: u64,
	saving := false,
) -> (
	closed: bool,
	problem: string,
) {
	e, p := inst.editor, inst.plugin
	if intrinsics.atomic_load(&e.closed) != 0 {return true, ""}
	e.now = now_ms
	if !saving && e.fd != nil && e.fd.on_fd != nil {
		eventloop.poll(&e.files)
		for w in e.files {if w.ready != 0 {e.fd.on_fd(p, w.fd, w.ready)}}
	}
	if !saving && e.timer != nil && e.timer.tick != nil {
		for &t, i in e.timers {
			if t.period > 0 && t.next <= e.now {
				t.next = e.now + t.period
				e.timer.tick(p, Id(i))
			}
		}
	}
	req := take_host_requests(inst)
	when #config(SIG_WINDOW_FIXTURE, false) {
		if requires_reopen(req) {return false, "CLAP editor requested a structural restart"}
	}
	if req.callback_requested && dispatch_main_thread_callback(inst) != .None {
		return false, "cannot service CLAP editor callback"
	}
	if (saving && inst.params != nil) || req.params_flush_requested {
		if _, _, err := flush_params(inst, nil);
		   err != .None {return false, "cannot flush CLAP editor controls"}
	}
	if intrinsics.atomic_load(&e.closed) != 0 {return true, ""}
	if size := intrinsics.atomic_exchange(&e.pending, 0); size != 0 {
		w, h := u32(size >> 32), u32(size)
		if e.resize(e.owner, w, h) {
			e.w, e.h = w, h
		} else if e.gui.set_size == nil || !e.gui.set_size(p, e.w, e.h) {
			return false, "cannot resize CLAP editor"
		}
	}
	when #config(SIG_WINDOW_FIXTURE, false) {
		if intrinsics.atomic_load(&inst.req_restart) != 0 ||
		   intrinsics.atomic_load(&inst.req_params_rescan) & PARAM_RESCAN_ALL != 0 {
			return false, "CLAP editor requested a structural restart"
		}
	} else {
		_ = intrinsics.atomic_exchange(&inst.req_restart, 0)
		_ = intrinsics.atomic_exchange(&inst.req_params_rescan, 0)
	}
	return false, ""
}

detach_editor :: proc(inst: ^Instance) {
	e := inst.editor
	if e == nil || !e.created {return}
	if e.shown && intrinsics.atomic_load(&e.closed) & 2 == 0 {_ = e.gui.hide(inst.plugin)}
	e.gui.destroy(inst.plugin)
	e.created, e.shown = false, false
}
