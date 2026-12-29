// Explicit desktop-only action. The main editor never initializes the plug-in
// library. Its worker thread owns the child, mailbox and private staged files.
package main

import "../../src/files"
import m "../../src/monitor"
import "../../src/pluginstate"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

Window_Status :: enum u32 {
	Opening,
	Editing,
	Saving,
	Restoring,
}

@(private)
plugin_open_window :: proc(e: ^Editor) {
	b := &e.plugin
	if !b.active || b.job != nil || b.choosing || !plugin_ready(b) {return}
	if e.monitor.job != nil {
		notice(&b.status, "Stop live before opening the plug-in editor", true)
		return
	}
	job := plugin_configure(b, .Window)
	if job == nil {return}
	when !#config(SIG_PLUGIN_TEST, false) {
		job.monitor_port = &e.rt.monitor
		if e.device {job.audition_port = &e.rt.audition}
		job.monitor_lead = clamp(monitor_burst(&e.outputs) + m.BLOCK, m.BLOCK, m.CAPACITY / 2)
		if e.current != nil && e.current.project != nil {
			job.monitor_tempo = e.current.project.tempo_milli
		}
	}
	b.window_status = .Opening
	plugin_launch(e, job)
}

@(private)
plugin_window_run :: proc(job: ^Plugin_Job, input: string) -> string {
	if sync.atomic_load(&job.cancel) {return "Cancelled"}
	executable, why := os.get_executable_path(context.allocator)
	if why != nil {return "Cannot locate Sig editor"}
	when #config(SIG_PLUGIN_TEST, false) {
		executable = #config(SIG_TEST_WINDOW_CHILD, "")
	}
	if !os.is_absolute_path(executable) {return "Invalid Sig editor path"}
	lead := max(m.BLOCK, job.monitor_lead)
	tempo :=
		job.monitor_tempo if job.monitor_tempo >= 20_000 && job.monitor_tempo <= 400_000 else 120_000
	region, ok := m.create(lead, tempo, job.window_controls)
	if !ok {return "Cannot prepare plug-in editor"}
	defer {
		if job.monitor_port != nil {m.connect(job.monitor_port, nil)}
		if job.audition_port != nil {m.connect(job.audition_port, nil)}
		for (job.monitor_port != nil && !m.quiescent(job.monitor_port)) ||
		    (job.audition_port != nil && !m.quiescent(job.audition_port)) {
			time.sleep(1 * time.Millisecond)
		}
		m.close(&region)
	}
	staged := fmt.aprintf("%s/edited.sigstate", job.dir)
	args := [8]string {
		executable,
		"--plugin-window",
		m.name(&region),
		job.format,
		job.path,
		job.id,
		staged,
		input,
	}
	sync.atomic_store(&region.page.window, .Requested)
	child, err := os.process_start({command = args[:7] if input == "" else args[:]})
	if err != nil {return "Cannot start plug-in editor"}
	if problem := plugin_window_wait(job, &region, child); problem != "" {return problem}
	if sync.atomic_load(&job.cancel) {return "Cancelled"}
	sync.atomic_store(&job.window_status, .Restoring)
	data, problem := files.read(staged, PLUGIN_STATE_LIMIT)
	if problem != "" {return "Cannot read edited plug-in state"}
	if _, problem = pluginstate.decode(job.format, job.id, data); problem != "" {return problem}
	// The job must own the new bytes before the previous page is released.
	// Re-inspect a fresh copy in another child before making this page active.
	job.state = data
	return ""
}

@(private)
plugin_window_wait :: proc(job: ^Plugin_Job, region: ^m.Mapping, child: os.Process) -> string {
	p := region.page
	editing, saving, cancelling, live_connected := false, false, false, false
	since := time.tick_now()
	progress: u32
	for {
		state, err := os.process_wait(child, 0)
		if err == nil {
			if live_connected {
				if job.monitor_port != nil {m.connect(job.monitor_port, nil)}
				if job.audition_port != nil {m.connect(job.audition_port, nil)}
				live_connected = false
			}
			if sync.atomic_load(&job.cancel) {return "Cancelled"}
			phase := sync.atomic_load(&p.phase)
			if phase == .Failed {
				if detail := strings.trim_right(string(p.error[:]), "\x00");
				   detail != "" {return strings.clone(detail)}
			}
			if !state.success || state.exit_code != 0 {return "Plug-in editor exited unexpectedly"}
			if phase == .Stopped {
				sync.atomic_store(&job.cancel, true)
				return "Cancelled"
			}
			when #config(SIG_PLUGIN_TEST, false) {
				if !saving || phase != .Captured {return "Plug-in editor exited without saving"}
			} else {
				// Accepting .Captured directly allows musicians to close the plug-in's
				// native X button and automatically keep their loaded patch/edits.
				if phase != .Captured {return "Plug-in editor exited without saving"}
			}
			return ""
		}
		why := ""
		if err != .Timeout {why = "Lost the plug-in editor"}
		sync.atomic_add(&p.heart, 1)
		if !cancelling && sync.atomic_load(&job.cancel) {
			cancelling, since = true, time.tick_now()
			sync.atomic_store(&p.stop, true)
		}
		if cancelling {
			if time.tick_since(since) > 250 * time.Millisecond {why = "Cancelled"}
		} else if saving {
			timeout :: time.Second when #config(SIG_PLUGIN_TEST, false) else 30 * time.Second
			if time.tick_since(since) > timeout {why = "Saving plug-in editor changes timed out"}
		} else {
			mode := sync.atomic_load(&p.window)
			if mode == .Attached {
				m.unlink(region)
				sync.atomic_store(&p.window, .Authorized)
			}
			// Give pending startup events (timers, posted callbacks, close)
			// two complete service passes before enabling Use edits.
			if mode == .Shown && !editing && sync.atomic_load(&p.progress) >= 3 {
				editing, since = true, time.tick_now()
				sync.atomic_store(&job.window_status, .Editing)
			}
			// Route hardware MIDI controller & live audio straight to/from the open native GUI!
			when !#config(SIG_PLUGIN_TEST, false) {
				if !live_connected && sync.atomic_load(&p.phase) == .Playing {
					if job.monitor_port != nil {m.connect(job.monitor_port, p)}
					if job.audition_port != nil {m.connect(job.audition_port, p)}
					live_connected = true
				}
			}
			if next := sync.atomic_load(&p.progress);
			   next != progress {progress, since = next, time.tick_now()}
			if time.tick_since(since) >
			   30 * time.Second {why = "Plug-in editor stopped responding"}
			if editing && sync.atomic_load(&job.window_apply) {
				saving, since = true, time.tick_now()
				sync.atomic_store(&job.window_status, .Saving)
				p.capture = true
				sync.atomic_store(&p.stop, true)
			}
		}
		if why != "" {
			_ = os.process_kill(child)
			_, _ = os.process_wait(child, 2 * time.Second)
			return why
		}
		time.sleep(10 * time.Millisecond)
	}
}

@(private)
plugin_launch_pending_slot :: proc(e: ^Editor) {
	b := &e.plugin
	if b.catalog == nil || b.pending_slot_path_len == 0 {return}
	want_path := string(b.pending_slot_path[:b.pending_slot_path_len])
	want_class := string(b.pending_slot_class[:b.pending_slot_class_len])
	b.pending_slot_path_len = 0
	b.pending_slot_class_len = 0
	// Find the matching catalog entry by module path or basename.
	for row in 0 ..< b.files.count {
		idx := b.files.matches[row]
		item := b.catalog.catalog.items[idx]
		if item.path == want_path ||
		   (want_path != "" && strings.has_suffix(item.path, want_path)) {
			plugin_select(b, false, row, true)
			b.auto_open_editor = true
			if plugin_ready(b) && (want_class == "" || b.page.reply.id == want_class) {
				b.auto_open_editor = false
				when !#config(SIG_PLUGIN_TEST, false) {
					plugin_open_window(e)
				}
			} else {
				plugin_inspect(e, want_class)
			}
			return
		}
	}
}

@(private)
plugin_open_for_slot :: proc(e: ^Editor, module_path, class_id: string) {
	plugin_open(e, false)
	b := &e.plugin
	if !b.active {return}
	b.pending_slot_path_len = copy(b.pending_slot_path[:], module_path)
	b.pending_slot_class_len = copy(b.pending_slot_class[:], class_id)
	if b.catalog != nil && b.job == nil {
		plugin_launch_pending_slot(e)
	}
}
