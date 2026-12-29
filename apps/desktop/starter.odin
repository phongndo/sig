// A template is an independent project snapshot. The native chooser invokes
// the same versioned project operations as the CLI and owns no musical data.
package main

import "../../src/api"
import "../../src/audio"
import "../../src/library"
import pref "../../src/preferences"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import s "vendor:sdl3"

STARTER_ROWS :: 8
Starter_Mode :: enum {
	Browse,
	Recent,
	Save,
	Recording,
}
Starter_Op :: enum {
	Cancel,
	Forget,
	Select,
	Setup,
	Full,
	Submit,
	Clear,
	Save,
	Browse,
}
Starter_Task :: enum {
	Catalog,
	Capture,
	Create,
	Import,
}

Starter :: struct {
	viewport:                     List_Scroll,
	active, choosing, setup_only: bool,
	mode:                         Starter_Mode,
	entry:                        Rename,
	source, selected_name:        string,
	revision, first, row, count:  int,
	matches:                      []int,
	catalog, job:                 ^Starter_Job,
	worker:                       ^thread.Thread,
	status:                       Report,
}

Starter_Job :: struct {
	memory:                          vm.Arena,
	task:                            Starter_Task,
	home, source, destination, name: string,
	revision:                        int,
	setup_only:                      bool,
	cancel_scan:                     bool,
	items:                           []api.Template_Info,
	recent:                          ^pref.Recent_Projects,
	error:                           string,
}

@(private)
run_starter :: proc(job: ^Starter_Job) {
	context.allocator = vm.arena_allocator(&job.memory)
	switch job.task {
	case .Catalog:
		if sync.atomic_load(&job.cancel_scan) {return}
		if job.recent != nil {
			// The chooser reads one small local file. It never scans
			// disconnected volumes, inspects plug-ins or opens projects.
			if job.name != "" {
				if why := pref.change_recent(job.home, job.name, true);
				   why != "" {job.error = why; return}
			}
			job.error = pref.load_recent(job.home, job.recent)
			return
		}
		names, why := api.template_list(job.home)
		if why != "" {job.error = why; return}
		job.items = make([]api.Template_Info, len(names))
		for name, i in names {
			if sync.atomic_load(&job.cancel_scan) {return}
			job.items[i] = api.template_info(job.home, name)
		}
	case .Capture:
		job.error = api.template_save(
			job.home,
			job.source,
			job.name,
			!job.setup_only,
			job.revision,
		)
	case .Create:
		job.error = api.template_new(job.home, job.name, job.destination)
	case .Import:
		job.error = api.reference(
			job.source,
			job.destination,
			120_000,
			origin = "desktop",
			linear = true,
		)
	}
}

@(private)
starter_release :: proc(job: ^Starter_Job) {
	if job == nil {return}
	vm.arena_destroy(&job.memory)
	free(job)
}

@(private)
starter_join :: proc(st: ^Starter) {
	if st.worker == nil {return}
	thread.join(st.worker)
	thread.destroy(st.worker)
	st.worker = nil
}

starter_close :: proc(e: ^Editor) {
	st := &e.starter
	if !st.active && st.worker == nil {return}
	if st.active && e.window != nil {_ = s.StopTextInput(e.window)}
	if st.job != nil && st.job.task == .Catalog {sync.atomic_store(&st.job.cancel_scan, true)}
	starter_join(st)
	starter_release(st.job)
	starter_release(st.catalog)
	delete(st.matches)
	delete(st.source)
	st^ = {}
}

// The job owns every byte the worker can read, including the name and the
// destination selected by the native dialog. No mutable editor pointers.
@(private)
starter_launch :: proc(e: ^Editor, task: Starter_Task, destination := "") {
	st := &e.starter
	if st.job != nil {return}
	job := new(Starter_Job)
	job.task = task
	job.setup_only = st.setup_only
	job.revision = st.revision
	{
		context.allocator = vm.arena_allocator(&job.memory)
		if st.mode == .Recent {job.recent = new(pref.Recent_Projects)}
		job.home = pref.settings_dir()
		if e.space.loader.home != "" {job.home = strings.clone(e.space.loader.home)}
		job.source = strings.clone(st.source if task == .Import else e.root)
		job.name = strings.clone(rename_text(&st.entry) if task == .Capture else st.selected_name)
		if destination != "" {
			path := strings.trim_suffix(destination, "/")
			job.destination =
				strings.clone(path) if strings.has_suffix(path, ".sigproj") else fmt.aprintf("%s.sigproj", path)
		}
	}
	st.status = {}
	st.worker = thread.create_and_start_with_poly_data(job, run_starter)
	if st.worker ==
	   nil {starter_release(job); notice(&st.status, "Could not start a file operation", true); return}
	st.job = job
}

@(private)
starter_filter :: proc(st: ^Starter) {
	st.viewport = {}
	st.row, st.first, st.count = 0, 0, 0
	if st.catalog == nil {return}
	query := rename_text(&st.entry)
	if st.mode == .Recent {
		for i in 0 ..< st.catalog.recent.count {
			path := pref.recent_path(st.catalog.recent, i)
			if library.matches({path = path}, query) {st.matches[st.count] = i; st.count += 1}
		}
		return
	}
	for item, i in st.catalog.items {
		if library.matches({path = item.name}, query) {
			st.matches[st.count] = i
			st.count += 1
		}
	}
}

@(private)
starter_ready :: proc(st: ^Starter) -> bool {
	if st.job != nil || st.choosing {return false}
	switch st.mode {
	case .Recent:
		return st.count > 0
	case .Browse:
		return st.count > 0 && st.catalog.items[st.matches[st.row]].error == ""
	case .Save:
		return api.valid_template_name(rename_text(&st.entry))
	case .Recording:
		return st.source != ""
	}
	return false
}

starter_poll :: proc(e: ^Editor, wait := false) -> bool {
	st := &e.starter
	if st.worker == nil || !wait && !thread.is_done(st.worker) {return false}
	if !st.active {starter_close(e); return true}
	starter_join(st)
	job := st.job
	st.job = nil
	if job.error != "" {
		notice(&st.status, job.error, true)
		starter_release(job)
		return true
	}
	if job.task == .Catalog {
		st.selected_name = ""
		starter_release(st.catalog)
		delete(st.matches)
		st.catalog = job
		count := job.recent.count if job.recent != nil else len(job.items)
		st.matches = make([]int, count)
		starter_filter(st)
		return true
	}
	defer starter_release(job)
	starter_close(e)
	if job.task == .Capture {
		notice(e, fmt.tprintf("Saved template   %s", job.name))
	} else {
		switch_project(e, job.destination, false)
	}
	return true
}

@(private)
starter_page :: proc(e: ^Editor, mode: Starter_Mode) {
	st := &e.starter
	st.viewport = {}
	st.mode = mode
	st.entry = {
		active = true,
	}
	st.status = {}
	st.revision = e.current.revision
	if mode == .Save {
		rename_input(&st.entry, e.current.project.name)
		st.entry.selected = true
	}
	if mode == .Browse || mode == .Recent {
		if st.catalog == nil {starter_launch(e, .Catalog)} else {starter_filter(st)}
	}
}

starter_open :: proc(e: ^Editor, mode: Starter_Mode, source := "") {
	if record_busy(e) ||
	   e.starter.active ||
	   e.job.worker != nil ||
	   e.drag.action.op != .None ||
	   e.rename.active ||
	   e.swap.active {return}
	if e.starter.worker != nil && !starter_poll(e) {
		notice(e, "Finishing the previous template search")
		return
	}
	cancel_lists(e)
	browser_blur(e)
	close_commands(e)
	dismiss_layouts(e)
	end_typing(e)
	navigation_cancel(e)
	e.roll.menu = .Closed
	e.menu = false
	e.starter = {
		active = true,
		source = strings.clone(source),
	}
	starter_page(e, mode)
	if mode != .Recording && e.window != nil && !s.StartTextInput(e.window) {
		starter_close(e)
		notice(e, "Text input is unavailable", true)
	}
}

// The destination callback can be cancelled. Retain the original selection
// and keep the input text intact so the musician can try another location.
starter_destination :: proc(e: ^Editor, path: string) {
	st := &e.starter
	if !st.active || !st.choosing {return}
	st.choosing = false
	if path == "" {return}
	starter_launch(e, .Import if st.mode == .Recording else .Create, path)
}

starter_rows :: proc(st: ^Starter, b: Box) -> List_Rows {
	return {
		{b.x + 16, b.y + 120, b.w - 32, STARTER_ROWS * 32},
		32,
		st.count,
		&st.first,
		&st.viewport,
	}
}

starter_pointer_rows :: proc(c: ^Canvas, st: ^Starter) -> List_Rows {
	if !st.active ||
	   (st.mode != .Browse && st.mode != .Recent) ||
	   st.job != nil ||
	   st.choosing {return {}}
	return starter_rows(st, starter_bounds(c, st))
}

starter_scroll :: proc(c: ^Canvas, e: ^Editor, dir: int, dy: f64) {
	rows_wheel(c, starter_pointer_rows(c, &e.starter), dy if dy != 0 else f64(dir), s.GetTicks())
}

starter_scroll_press :: proc(c: ^Canvas, e: ^Editor) -> bool {
	return rows_press(c, starter_pointer_rows(c, &e.starter))
}

starter_scroll_motion :: proc(c: ^Canvas, e: ^Editor) {
	st := &e.starter
	if st.viewport.dragging &&
	   !rows_motion(c, starter_pointer_rows(c, st)) {st.viewport.dragging = false}
}

starter_move :: proc(st: ^Starter, row: int, reveal := true) {
	if (st.mode != .Browse && st.mode != .Recent) || st.job != nil || st.choosing {return}
	st.row = clamp(row, 0, max(0, st.count - 1))
	if reveal {rows_reveal(starter_rows(st, {}), st.row)}
}

starter_action :: proc(e: ^Editor, op: Starter_Op, row := 0) {
	st := &e.starter
	if !st.active || st.choosing {return}
	if st.job != nil {
		if st.job.task == .Catalog && op == .Cancel {
			// Dismiss now. Polling will release the job as soon as the current
			// manifest read ends. Never wait for disk on Escape.
			sync.atomic_store(&st.job.cancel_scan, true)
			st.active = false
			if e.window != nil {_ = s.StopTextInput(e.window)}
		}
		return
	}
	switch op {
	case .Cancel:
		starter_close(e)
	case .Forget:
		if st.mode != .Recent || !starter_ready(st) {return}
		st.selected_name = pref.recent_path(st.catalog.recent, st.matches[st.row])
		starter_launch(e, .Catalog)
	case .Save:
		starter_page(e, .Save)
	case .Browse:
		starter_page(e, .Browse)
	case .Setup, .Full:
		st.setup_only = op == .Setup
	case .Select:
		starter_move(st, row, false)
	case .Clear:
		st.entry = {
			active = true,
		}
		st.status = {}
		starter_filter(st)
	case .Submit:
		if !starter_ready(st) {return}
		if st.mode == .Recent {
			path := pref.recent_path(st.catalog.recent, st.matches[st.row])
			if switch_project(e, path, false) {
				starter_close(e)
			} else {
				notice(&st.status, string(e.hint[:e.hint_size]), true)
			}
			return
		}
		if st.mode == .Save {
			starter_launch(e, .Capture)
			return
		}
		if st.mode == .Browse {st.selected_name = st.catalog.items[st.matches[st.row]].name}
		if show_dialog(
			e.window,
			.Destination,
		) {st.choosing = true} else {notice(&st.status, "Cannot open project destination", true)}
	}
}

starter_text :: proc(st: ^Starter, text: string) {
	if st.choosing || st.mode == .Recording || st.job != nil && st.job.task != .Catalog {return}
	rename_input(&st.entry, text)
	st.status = {}
	if st.mode == .Browse || st.mode == .Recent {starter_filter(st)}
}

starter_key :: proc(e: ^Editor, event: s.KeyboardEvent) {
	st := &e.starter
	if st.choosing || st.job != nil && st.job.task != .Catalog {return}
	if event.mod & (s.KMOD_GUI | s.KMOD_CTRL) != {} {
		if st.mode == .Recent &&
		   event.key == s.K_BACKSPACE &&
		   !event.repeat {starter_action(e, .Forget); return}
		if event.key == s.K_A {st.entry.selected = true}
		if event.key == s.K_V && !event.repeat && e.window != nil {
			if text := s.GetClipboardText(); text != nil {
				defer s.free(text)
				starter_text(st, string(cstring(text)))
			}
		}
		return
	}
	switch event.key {
	case s.K_ESCAPE:
		if !event.repeat {starter_action(e, .Cancel)}
	case s.K_RETURN, s.K_KP_ENTER:
		if !event.repeat {starter_action(e, .Submit)}
	case s.K_BACKSPACE:
		rename_backspace(&st.entry)
		starter_text(st, "")
	case s.K_UP, s.K_DOWN, s.K_PAGEUP, s.K_PAGEDOWN:
		delta := 1 if event.key == s.K_DOWN || event.key == s.K_PAGEDOWN else -1
		if event.key == s.K_PAGEUP || event.key == s.K_PAGEDOWN {delta *= STARTER_ROWS}
		starter_move(st, rows_key_target(starter_rows(st, {}), st.row, delta))
	case s.K_HOME:
		starter_move(st, 0)
	case s.K_END:
		starter_move(st, st.count - 1)
	case s.K_TAB, s.K_RIGHT, s.K_LEFT:
		if st.mode == .Save && !event.repeat {st.setup_only = !st.setup_only}
	}
}

drop_recording :: proc(path: string) -> bool {
	name := strings.to_lower(path, context.temp_allocator)
	if strings.has_suffix(name, ".mp3") || strings.has_suffix(name, ".flac") {return true}
	if !strings.has_suffix(name, ".wav") {return false}
	info, why := os.lstat(path, context.temp_allocator)
	return why == nil && info.type == .Regular && info.size > audio.MAX_FILE_BYTES
}
