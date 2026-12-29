package main

import "../../src/files"
import "../../src/model"
import ws "../../src/workspace"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"
import s "vendor:sdl3"

// Development builds only. The parent process stages the next binary and
// requests a cooperative handoff. Normal editors have no reload channel.
WATCH_BUILD :: #config(SIG_WATCH, false)
WATCH_RELOAD :: 75
WATCH_LIMIT :: 16 << 10
Watch_State :: struct {
	x, y, w, h:                                               i32,
	start, bars, first_track, first_sound, base, page, frame: int,
	clip, sample:                                             string,

	// Version zero is the original whole-bar handoff, without a project.
	protocol:                                                 int,
	project:                                                  string,
	timeline, piano:                                          Time_Window,
	track_frac, key_frac:                                     f64,
	editor, focus, visible_keys, roll_zoom, column:           int,
	expanded, maximized, once:                                bool,
	section:                                                  Section,
}

watch_path :: proc(path: string) -> bool {
	if len(path) == 0 ||
	   len(path) > 4096 ||
	   !utf8.valid_string(path) ||
	   !os.is_absolute_path(path) {return false}
	for ch in path {if ch < ' ' || ch == 127 {return false}}
	name := path
	when ODIN_OS == .Windows {name, _ = strings.replace_all(path, "\\", "/", context.temp_allocator)}
	return(
		!strings.contains(name, "/../") &&
		!strings.contains(name, "/./") &&
		!strings.has_suffix(name, "/..") &&
		!strings.has_suffix(name, "/.") \
	)
}

watch_root :: proc(path: string) -> string {
	when ODIN_OS == .Windows {
		normalized, _ := strings.replace_all(path, "/", "\\", context.temp_allocator)
		return normalized
	}
	return path
}

// Persist row units, never device geometry, timestamps or an in-flight
// animation. The first layout converts this anchor to its actual row size.
watch_fraction :: proc(axis: ^Row_Axis, first: int) -> f64 {
	if axis.step <= 0 || row_goal(axis) != first {return 0}
	return stable_tick(axis.motion.goal / f64(axis.step)) - f64(first)
}

watch_rows :: proc(axis: ^Row_Axis, first: int, fraction: f64) {
	if first < 0 || !(fraction >= 0 && fraction < 1) {return}
	axis.step = 1
	scroll_direct(&axis.motion, f64(first) + fraction, first + 1)
}

watch_read :: proc(e: ^Editor, dir: string) -> bool {
	if !watch_path(dir) {return false}
	v: Watch_State
	{
		context.allocator = context.temp_allocator
		raw, err := files.read_child(dir, "view.json", WATCH_LIMIT)
		if err != "" ||
		   json.unmarshal(
			   raw,
			   &v,
			   .JSON,
			   flags = {.Disallow_Unknown_Fields, .Disallow_Integer_Wrap},
		   ) !=
			   nil {return false}
	}
	if v.protocol == 2 {
		// Only the parent chooses a project. This file cannot open a different
		// path or execute commands in an already running editor.
		if !watch_path(v.project) || v.project != watch_root(e.root) {return false}
	} else if v.protocol != 0 || v.project != "" {return false}
	if e.window != nil && v.w >= 1060 && v.h >= 680 && v.w <= 16384 && v.h <= 16384 {
		s.SetWindowSize(e.window, v.w, v.h)
		if abs(i64(v.x)) <= 65536 &&
		   abs(i64(v.y)) <= 65536 {s.SetWindowPosition(e.window, v.x, v.y)}
	}
	p := e.current.project
	if i := model.index(p.clips, v.clip); i >= 0 {select_clip(e, i)}
	if i := model.index(p.samples, v.sample); i >= 0 {e.grid.row = i}
	bar := model.bar_ticks(p.meter)
	e.bars = clamp(v.bars, 1, 64)
	e.start = clamp(v.start, 0, max(0, arrangement_bar(e, model.MAX_TICK).number - 65))
	e.first_track = clamp(v.first_track, 0, max(0, len(p.tracks) - 1))
	e.first_sound = clamp(v.first_sound, 0, max(0, len(p.samples) - 1))
	e.nav = {}
	if v.protocol == 2 {
		if v.timeline.first >= 0 &&
		   v.timeline.first <= model.MAX_TICK &&
		   v.timeline.span >= timeline_minimum(e) &&
		   v.timeline.span <= model.MAX_TICK {
			set_timeline(e, v.timeline)
		}
		e.roll.zoom = clamp(v.roll_zoom, 0, 2)
		e.grid.column = clamp(v.column, 0, bar / STEP - 1)
		if v.editor >= 0 && v.editor <= int(View.Mixer) {
			e.view = View(v.editor)
			e.space.view = e.view
			if e.space.ready {
				// Activate existing tabs in memory. Never persist a replacement
				// layout over a profile changed during the rebuild.
				focus := view_panel(e.view)
				ws.activate(&e.space.tree, focus)
				if v.focus >= 0 && v.focus < ws.PANEL_COUNT {focus = ws.Panel(v.focus)}
				if ws.activate(&e.space.tree, focus) {
					e.space.focus = focus
					e.space.maximized = v.maximized
					e.roll.expanded = v.expanded && e.view == .Roll
				}
			}
		}
		e.visible_keys = clamp(v.visible_keys, 0, 128)
		if v.piano.first >= 0 &&
		   v.piano.first <= model.MAX_TICK &&
		   v.piano.span >= f64(min(model.PPQ, model.beat_ticks(p.meter))) &&
		   v.piano.span <= f64(4 * bar) {
			set_roll_window(e, v.piano)
		}
		sec := v.section
		clear_section(&e.rt)
		if sec.first >= 0 && sec.last > sec.first && sec.last <= song_end(p) {
			sync.atomic_store(&e.rt.loop_ticks, u64(sec.first) << 32 | u64(sec.last))
		}
		sync.atomic_store(&e.rt.once, v.once)
	}
	if e.nav.piano.span == 0 {
		e.grid.page = clamp(v.page, 0, max(0, pages(&e.grid) - 1))
		reindex(&e.grid, p)
		limit_page(e)
	}
	e.grid.column = min(e.grid.column, max(0, page_steps(&e.grid) - 1))
	e.roll.center = false
	e.base = clamp(v.base, 0, 127)
	if v.protocol == 2 {
		watch_rows(&e.nav.tracks, e.first_track, v.track_frac)
		if e.visible_keys > 0 {watch_rows(&e.nav.keys, 128 - e.visible_keys - e.base, v.key_frac)}
	}
	if plan := e.current.plan; plan != nil {
		limit := plan.frames if sync.atomic_load(&e.rt.once) else plan.length
		if limit > 0 {transport_seek(&e.rt, clamp(v.frame, 0, limit - 1))}
	}
	return true
}

watch_restore :: proc(e: ^Editor) {
	watch_read(e, os.get_env("SIG_WATCH_DIR", context.temp_allocator))
}

watch_can_switch :: proc(e: ^Editor, protocol: string) -> bool {
	if e.owned_root && protocol != "2" ||
	   e.drag.action.op != .None ||
	   e.rename.active ||
	   e.job.worker != nil ||
	   edit_busy(e) ||
	   record_busy(e) ||
	   transport_running(&e.rt) ||
	   e.nav.pinching ||
	   dialog_pending() ||
	   e.typing ||
	   e.take.count > 0 ||
	   e.swap.active ||
	   e.palette.active ||
	   e.plugin.active ||
	   e.plugin.worker != nil ||
	   e.settings.active ||
	   e.starter.active ||
	   e.starter.worker != nil ||
	   e.starter.choosing ||
	   e.space.colors.active ||
	   e.space.menu ||
	   e.space.naming ||
	   e.browser.searching ||
	   e.browser.worker != nil ||
	   picker_open(e) ||
	   e.midi.input.active ||
	   e.menu ||
	   e.roll.menu != .Closed {return false}
	for &slot in e.rt.preview_slots {if sync.atomic_load(&slot.borrowed) {return false}}
	return true
}

watch_save :: proc(e: ^Editor, dir, protocol: string) -> bool {
	if !watch_can_switch(e, protocol) || !watch_path(dir) {return false}
	context.allocator = context.temp_allocator
	signal, why := os.lstat(fmt.tprintf("%s/reload", dir), context.allocator)
	if why != nil || signal.type != .Regular {return false}

	// A missing or externally changed manifest must go through refresh()
	// before we ask the launcher to replace this instance.
	if !watch_path(e.root) ||
	   !files.real_dir(e.root) ||
	   (e.owned_root && !strings.has_suffix(e.root, ".sigproj")) {return false}
	info, err := os.lstat(e.manifest, context.allocator)
	if err != nil ||
	   info.type != .Regular ||
	   info.size <= 0 ||
	   info.size > 16 << 20 ||
	   info.inode != e.inode ||
	   info.modification_time != e.modified {return false}
	v := Watch_State {
		protocol     = 2,
		project      = watch_root(e.root),
		start        = e.start,
		bars         = e.bars,
		first_track  = e.first_track,
		first_sound  = e.first_sound,
		base         = e.base,
		page         = e.grid.page,
		frame        = display_frame(e),
		track_frac   = watch_fraction(&e.nav.tracks, e.first_track),
		key_frac     = watch_fraction(&e.nav.keys, 128 - e.visible_keys - e.base),
		timeline     = e.nav.timeline,
		piano        = e.nav.piano,
		editor       = int(e.view),
		focus        = int(e.space.focus),
		visible_keys = e.visible_keys,
		roll_zoom    = e.roll.zoom,
		column       = e.grid.column,
		expanded     = e.roll.expanded,
		maximized    = e.space.maximized,
		once         = sync.atomic_load(&e.rt.once),
		section      = selection(&e.rt),
	}
	if e.window !=
	   nil {s.GetWindowPosition(e.window, &v.x, &v.y); s.GetWindowSize(e.window, &v.w, &v.h)}
	if e.grid.clip != nil {v.clip = e.grid.clip.id}
	p := e.current.project
	if e.grid.row >= 0 && e.grid.row < len(p.samples) {v.sample = p.samples[e.grid.row].id}
	raw, encode_err := json.marshal(v, {spec = .JSON})
	if encode_err != nil || len(raw) > WATCH_LIMIT {return false}
	fd, open_err := files.open_dir(dir)
	if open_err != "" {return false}
	defer files.close(fd)
	// An unsuccessful save leaves both the running editor and the pending
	// request in place. The next idle poll can retry.
	return files.publish_leaf(fd, "view.json", raw, true) == ""
}

watch_handoff :: proc(e: ^Editor) -> bool {
	return watch_save(
		e,
		os.get_env("SIG_WATCH_DIR", context.temp_allocator),
		os.get_env("SIG_WATCH_PROTOCOL", context.temp_allocator),
	)
}
