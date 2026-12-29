// One modal plug-in editor. The left list is filesystem metadata only.
// Loaded controls are scoped to one exact path and class ID.
package main

import "../../src/api"
import lib "../../src/library"
import "../../src/model"
import m "../../src/monitor"
import "../../src/plugins"
import "core:fmt"
import "core:math"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import s "vendor:sdl3"

PLUGIN_ROWS :: 13
PLUGIN_CONTROLS :: 9

Plugin_Filter :: struct {
	viewport:          List_Scroll,
	query:             Rename,
	matches:           []int,
	count, row, first: int,
}

Plugin_Input :: enum {
	Sample,
	Note,
	Lane,
	Pattern,
	Track,
	Song,
}

Track_Scope :: enum {
	Solo,
	InMix,
	Source,
}

Plugin_Browser :: struct {
	bank:                       Preset_Bank,
	window_status:              Window_Status,
	active, dragging, controls: bool,
	dialog:                     Dialog_Kind,
	choosing:                   bool,
	chosen_live:                [32]byte, // shared region identity while the chooser is open
	catalog, page, job, staged: ^Plugin_Job,
	worker:                     ^thread.Thread,
	files, params:              Plugin_Filter,
	values:                     []f64,
	parameter_serial:           u64,
	overrides:                  int,
	number:                     Rename,
	key, duration:              int,
	source:                     [64]byte,
	source_len:                 int,
	virtual_source:             bool,
	clip:                       [64]byte,
	clip_len, revision:         int,
	track:                      Mixer_Id,
	song_track:                 Mixer_Id, // clip destination, independent of mixer focus
	track_count:                int,
	scope:                      Track_Scope,
	inode:                      u128,
	modified:                   time.Time,
	input:                      Plugin_Input,
	status:                     Report,
	auto_open_editor:           bool,
	pending_slot_path:          [260]byte,
	pending_slot_path_len:      int,
	pending_slot_class:         [128]byte,
	pending_slot_class_len:     int,
}

@(private)
plugin_index :: proc(list: ^Plugin_Filter) -> int {
	if list.row < 0 || list.row >= list.count {return -1}
	return list.matches[list.row]
}

@(private)
plugin_select :: proc(b: ^Plugin_Browser, controls: bool, row: int, reveal := true) {
	list := &b.params if controls else &b.files
	list.row = clamp(row, 0, max(0, list.count - 1))
	if reveal {rows_reveal(plugin_rows({}, b, controls), list.row)}
}

@(private)
plugin_filter :: proc(b: ^Plugin_Browser, controls: bool) {
	list := &b.params if controls else &b.files
	list.viewport = {}
	list.first, list.count, list.row = 0, 0, 0
	query := rename_text(&list.query)
	if controls {
		if b.page == nil {return}
		for p, i in b.page.reply.parameters {
			if lib.matches({path = p.name}, query) {
				list.matches[list.count] = i
				list.count += 1
			}
		}
	} else {
		if b.catalog == nil {return}
		for item, i in b.catalog.catalog.items {
			if lib.matches({path = item.basename}, query) {
				list.matches[list.count] = i
				list.count += 1
			}
		}
	}
}

@(private)
plugin_item :: proc(b: ^Plugin_Browser) -> ^plugins.Descriptor {
	i := plugin_index(&b.files)
	if i < 0 || b.catalog == nil {return nil}
	return &b.catalog.catalog.items[i]
}

@(private)
plugin_ready :: proc(b: ^Plugin_Browser) -> bool {
	item := plugin_item(b)
	return item != nil && b.page != nil && item.path == b.page.path
}

@(private)
plugin_source :: proc(e: ^Editor) -> int {
	b := &e.plugin
	if e.current == nil || b.source_len == 0 {return -1}
	return model.index(e.current.project.samples, string(b.source[:b.source_len]))
}

@(private)
plugin_launch :: proc(e: ^Editor, job: ^Plugin_Job) {
	// A scan or inspection can retire the current page. Never let a live
	// instance borrow it across a job, including a change of class or state.
	monitor_stop(e)
	b := &e.plugin
	if job.track != "" || job.preset.id != "" {
		// Pin the exact manifest for both checks on the worker.
		job.base = e.current
		sync.atomic_add(&job.base.borrows, 1)
	}
	b.status = {}
	b.dragging = false
	b.worker = thread.create_and_start_with_poly_data(job, plugin_worker)
	if b.worker == nil {
		plugin_release(job)
		notice(&b.status, "Cannot start plug-in worker", true)
	} else {b.job = job}
}

@(private)
plugin_scan :: proc(e: ^Editor) {
	b := &e.plugin
	if b.job != nil {return}
	job := new(Plugin_Job)
	job.task = .Scan
	plugin_launch(e, job)
}

plugin_open :: proc(e: ^Editor, from_sound := false) {
	if e.plugin.active || e.swap.active || e.rename.active || e.drag.action.op != .None {return}
	cancel_lists(e)
	browser_blur(e)
	close_commands(e)
	dismiss_layouts(e)
	end_typing(e)
	e.menu = false
	b := &e.plugin
	b^ = {
		active   = true,
		key      = 60,
		duration = 500,
	}
	if e.current != nil {
		b.revision, b.inode, b.modified = e.current.revision, e.inode, e.modified
		b.track_count = len(e.current.project.tracks)
		b.track = mix_id(mix_channel(e).id)
		if e.space.focus == .Mixer && b.track_count > 0 {b.input = .Track}
		if e.grid.clip != nil {b.clip_len = copy(b.clip[:], e.grid.clip.id)}
	}
	if e.current != nil && e.grid.row >= 0 && e.grid.row < len(e.current.project.samples) {
		sound := e.current.project.samples[e.grid.row]
		b.source_len = copy(b.source[:], sound.id)
		b.virtual_source = sound.kind != ""
		if sound.kind == model.SOUND_MIDI && e.grid.clip != nil {
			b.song_track = mix_id(e.grid.clip.track)
		}
		if from_sound && sound.kind == model.SOUND_MIDI && sound.preset != "" {
			preset_browse(e)
		}
	}
	if e.window != nil {_ = s.StartTextInput(e.window)}
	plugin_scan(e)
}

plugin_close :: proc(e: ^Editor) {
	b := &e.plugin
	if !b.active {return}
	monitor_stop(e)
	if b.job != nil {sync.atomic_store(&b.job.cancel, true)}
	// A live save is owned by the instrument supervisor until monitor_reap.
	if b.worker != nil {
		thread.join(b.worker)
		thread.destroy(b.worker)
		plugin_release(b.job)
	}
	plugin_release(b.catalog)
	plugin_release(b.page)
	plugin_unstage(b)
	if e.window != nil {_ = s.StopTextInput(e.window)}
	b^ = {}
}

@(private)
plugin_inspect :: proc(
	e: ^Editor,
	id := "",
	state_path := "",
	preset: ^model.Plugin_Preset = nil,
) {
	b := &e.plugin
	item := plugin_item(b)
	if item == nil || b.job != nil || !os.is_absolute_path(item.path) {return}
	if preset != nil {
		row := -1
		if plugin_current(e) {row = model.index(e.current.project.plugin_presets, preset.id)}
		if row < 0 || e.current.project.plugin_presets[row] != preset^ {
			notice(&b.status, PRESET_CHANGED, true)
			return
		}
		if preset.class_id != id || preset.format != plugins.format_name(item.format) {
			notice(&b.status, "Select a matching plug-in on the left", true)
			return
		}
	}
	job := new(Plugin_Job)
	alloc := vm.arena_allocator(&job.arena)
	job.task = .Inspect
	job.format = plugins.format_name(item.format)
	job.path = strings.clone(item.path, alloc)
	job.id = strings.clone(id, alloc)
	job.state_path = strings.clone(state_path, alloc)
	if preset != nil {
		job.inode, job.modified = b.inode, b.modified
		job.root = strings.clone(e.root, alloc)
		job.preset = {
			id       = strings.clone(preset.id, alloc),
			name     = strings.clone(preset.name, alloc),
			class_id = job.id,
			format   = job.format,
			sha256   = strings.clone(preset.sha256, alloc),
			bytes    = preset.bytes,
		}
	}
	plugin_launch(e, job)
}

@(private)
plugin_unstage :: proc(b: ^Plugin_Browser) {
	plugin_release(b.staged)
	b.staged = nil
}

@(private)
plugin_input_available :: proc(b: ^Plugin_Browser, input: Plugin_Input) -> bool {
	if !plugin_ready(b) {return false}
	r := &b.page.reply
	switch input {
	case .Sample:
		return r.has_audio_input && b.source_len > 0 && !b.virtual_source
	case .Note:
		return r.has_note_input
	case .Lane:
		return r.has_note_input && b.clip_len > 0 && b.source_len > 0
	case .Pattern:
		return r.has_note_input && b.clip_len > 0
	case .Track:
		return r.has_audio_input && b.track_count > 0
	case .Song:
		return(
			b.song_track.n > 0 &&
			b.source_len > 0 &&
			r.has_note_input &&
			(r.format == "clap" || r.format == "vst3") \
		)
	}
	return false
}

@(private)
plugin_input :: proc(e: ^Editor, input: Plugin_Input, scope: Track_Scope = .Solo) {
	b := &e.plugin
	next := scope if input == .Track else Track_Scope.InMix if input == .Song else Track_Scope.Solo
	if !plugin_input_available(b, input) || b.input == input && b.scope == next {return}
	// A finite pass belongs to one exact position in the signal path.
	if b.scope != .Solo || next != .Solo {monitor_stop(e)}
	plugin_unstage(b)
	b.input, b.scope = input, next
	b.status = {}
}

@(private)
plugin_current :: proc(e: ^Editor) -> bool {
	b := &e.plugin
	return(
		e.current != nil &&
		e.current.revision == b.revision &&
		e.inode == b.inode &&
		e.modified == b.modified \
	)
}

// Rendering and saving must use the same control values and the identical
// immutable state bytes, even if the originally selected file has changed.
@(private)
plugin_configure :: proc(b: ^Plugin_Browser, task: Plugin_Task) -> ^Plugin_Job {
	r := &b.page.reply
	job := new(Plugin_Job)
	alloc := vm.arena_allocator(&job.arena)
	job.task = task
	job.format = strings.clone(r.format, alloc)
	job.path = strings.clone(b.page.path, alloc)
	job.id = strings.clone(r.id, alloc)
	job.state = b.page.state
	settings := strings.builder_make(alloc)
	if task == .Window {job.window_controls = make([]m.Control, m.MAX_PARAMS, alloc)}
	count := 0
	for p, i in r.parameters {
		if !p.writable || b.values[i] == p.value {continue}
		if count == 512 {
			notice(&b.status, "Up to 512 parameter changes are supported", true)
			plugin_release(job)
			return nil
		}
		if task == .Window {
			job.window_controls[count] = {p.id, b.values[i]}
			count += 1
			continue
		}
		if count != 0 {strings.write_byte(&settings, ',')}
		strings.write_string(&settings, fmt.tprintf("%d=%.17g", p.id, b.values[i]))
		count += 1
	}
	if task == .Window {job.window_controls = job.window_controls[:count]}
	job.settings = strings.to_string(settings)
	return job
}

@(private)
plugin_choose_state :: proc(e: ^Editor, kind: Dialog_Kind) {
	if !plugin_begin_choice(e, kind) {return}
	if !show_dialog(e.window, kind) {
		e.plugin.choosing = false
		notice(&e.plugin.status, "Cannot open the file chooser", true)
	}
}

@(private)
plugin_begin_choice :: proc(e: ^Editor, kind: Dialog_Kind) -> bool {
	b := &e.plugin
	if !plugin_ready(b) || b.job != nil || b.choosing {return false}
	b.chosen_live = {}
	if kind == .PluginSave && monitor_view(e).active {
		if monitor_view(e).audition {plugin_listen_save_hint(b); return false}
		if !e.monitor.ready {
			notice(&b.status, "Wait for the instrument to start before saving", true)
			return false
		}
		monitor_panic(e)
		b.chosen_live = e.monitor.job.region.name
	} else {monitor_stop(e)}
	b.dialog, b.choosing = kind, true
	return true
}

plugin_dialog :: proc(e: ^Editor, kind: Dialog_Kind, path: string) {
	b := &e.plugin
	if !b.active || !b.choosing || b.dialog != kind {return}
	b.choosing = false
	live := b.chosen_live
	b.chosen_live = {}
	if path == "" || !plugin_ready(b) || b.job != nil {return}
	if !os.is_absolute_path(path) {
		notice(&b.status, "Choose an absolute path for plug-in state", true)
		return
	}
	if kind == .PluginLoad {
		plugin_inspect(e, b.page.reply.id, path)
		return
	}
	destination := path
	if !strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".sigstate") {
		destination = fmt.tprintf("%s.sigstate", path)
	}
	if live != {} {
		if why := monitor_save(e, live, destination); why != "" {notice(&b.status, why, true)}
		return
	}
	job := plugin_configure(b, .Save)
	if job == nil {return}
	job.state_path = strings.clone(destination, vm.arena_allocator(&job.arena))
	plugin_launch(e, job)
}

@(private)
plugin_render :: proc(e: ^Editor, task: Plugin_Task, source_print := false) {
	b := &e.plugin
	if !plugin_ready(b) || b.job != nil || e.current == nil {return}
	if b.input == .Track && b.scope == .Source && !source_print {
		if task == .Preview {plugin_listen_toggle(e)} else {
			notice(
				&b.status,
				"Use " + PRIMARY + "Shift F to print the source. Choose Solo for WAV or sample.",
			)
		}
		return
	}
	if task == .Preview && !e.device {notice(&b.status, "No audio output available", true); return}
	r := &b.page.reply
	source := plugin_source(e)
	if !plugin_current(e) {
		notice(&b.status, "Project changed. Reopen Plug-ins to use the new revision.", true)
		return
	}
	if source_print {
		if task != .Print || !plugin_number_done(b) {return}
		if why := source_problem(e); why != "" {notice(&b.status, why, true); return}
	}
	if b.input == .Song {
		if task == .Preview {plugin_listen_toggle(e)} else {
			plugin_song_print(e, .Mix if task == .Print else .Place)
		}
		return
	}
	if task == .Print && b.input != .Track {return}
	if b.input == .Track && !source_print {
		if why := plugin_track_problem(e, task); why != "" {
			notice(&b.status, why, b.scope != .InMix || task != .Add)
			return
		}
	}
	if !plugin_input_available(b, b.input) ||
	   ((b.input == .Sample || b.input == .Lane) && source < 0) {
		notice(&b.status, "Select a project sound before opening this effect", true)
		return
	}
	if monitor_view(e).audition {monitor_stop(e)}
	job := plugin_configure(b, task)
	if job == nil {return}
	{
		context.allocator = vm.arena_allocator(&job.arena)
		job.root = strings.clone(e.root)
		job.revision = e.current.revision
		#partial switch b.input {
		case .Track:
			job.track = strings.clone(listen_id(&b.track))
			if source_print {
				job.source_print, job.parameter_serial, job.preset =
					true, b.parameter_serial, b.page.preset
				if job.settings != "" {job.err = PRINT_CHANGED}
			}
			job.in_mix = b.scope == .InMix
			job.inode, job.modified = b.inode, b.modified
			track := e.current.project.tracks[model.index(e.current.project.tracks, job.track)]
			job.filename = plugin_filename(track.name, r.name)
			if job.in_mix {job.filename = fmt.aprintf("mix-%s", job.filename)}
		case .Lane, .Pattern:
			job.clip = strings.clone(string(b.clip[:b.clip_len]))
			if b.input == .Lane {job.lane = strings.clone(e.current.project.samples[source].id)}
			job.score, job.err = api.score_bytes(
				e.current.project,
				job.revision,
				job.clip,
				job.lane,
				b.input == .Pattern,
			)
			job.filename = plugin_filename(job.clip, r.name)
		case .Sample:
			sample := e.current.project.samples[source]
			job.source_id = strings.clone(sample.id)
			job.filename = plugin_filename(sample.name, r.name)
		case .Note:
			job.key, job.duration = b.key, b.duration
			job.filename = plugin_filename("", r.name)
		}
	}
	if job.err != "" {
		notice(&b.status, job.err, true)
		plugin_release(job)
		return
	}
	// Reuse the exact auditioned take, including any randomized synthesis.
	if prior := b.staged;
	   prior != nil &&
	   !source_print &&
	   (task == .Add || task == .Print) &&
	   prior.root == job.root &&
	   prior.revision == job.revision &&
	   prior.track == job.track &&
	   prior.in_mix == job.in_mix &&
	   prior.path == job.path &&
	   prior.id == job.id &&
	   prior.settings == job.settings &&
	   string(prior.score) == string(job.score) {
		if task == .Print {
			// The preview owns this private directory. It outlives the worker
			// even when the user closes the browser while printing.
			job.output = prior.output
			job.reply = prior.reply
			plugin_launch(e, job)
			return
		}
		plugin_release(job)
		monitor_stop(e)
		if plugin_commit(e, prior) {plugin_close(e)}
		return
	}
	plugin_unstage(b)
	plugin_launch(e, job)
}

@(private)
plugin_commit :: proc(e: ^Editor, job: ^Plugin_Job) -> bool {
	if job.in_mix {return false}
	id := fresh_id(e.current.project.samples, "bounce", job.revision)
	args := encode(struct {
		path, id:          string,
		expected_revision: int,
	}{job.output, id, job.revision})
	method := "import"
	if job.clip != "" {
		method = "clip_freeze"
		p := e.current.project
		for i := 0;; i += 1 {
			id = fmt.tprintf("freeze-%d", job.revision + 1 + i)
			if model.index(p.patterns, id) < 0 && model.index(p.samples, id) < 0 {break}
		}
		if job.lane == "" {
			args = encode(struct {
				path, id, clip:    string,
				whole_pattern:     bool,
				expected_revision: int,
			}{job.output, id, job.clip, true, job.revision})
		} else {
			args = encode(struct {
				path, id, clip, sample: string,
				expected_revision:      int,
			}{job.output, id, job.clip, job.lane, job.revision})
		}
	}
	if !commit(e, method, args) {
		e.plugin.status = e.report
		return false
	}
	e.grid.row = max(0, len(e.grid.rows) - 1)
	e.first_sound = max(0, e.grid.row - max(1, e.sound_rows) + 1)
	browser_blur(e)
	e.browser.library = false
	if job.clip != "" {
		notice(e, fmt.tprintf("Froze %s to %s", job.clip, job.filename))
	} else {notice(e, fmt.tprintf("Added %s", job.filename))}
	return true
}

plugin_poll :: proc(e: ^Editor) -> bool {
	b := &e.plugin
	if b.worker == nil {return false}
	// All disk checks run on the worker. Also reject a result queued for
	// an earlier editor snapshot even if its revision and file stamp match.
	stale_preset :=
		b.job.preset.id != "" &&
		(!plugin_current(e) || e.root != b.job.root || e.current != b.job.base)
	if !thread.is_done(b.worker) {
		if stale_preset || b.job.track != "" && (!plugin_current(e) || e.root != b.job.root) {
			sync.atomic_store(&b.job.cancel, true)
		}
		if b.job.task == .Window {
			next := sync.atomic_load(&b.job.window_status)
			if next != b.window_status {b.window_status = next; return true}
		}
		return false
	}
	thread.join(b.worker)
	thread.destroy(b.worker)
	job := b.job
	b.job, b.worker = nil, nil
	if stale_preset {
		notice(&b.status, PRESET_CHANGED, true)
		plugin_release(job)
		return true
	}
	plugin_drop_base(job)
	if job.track != "" && job.saved == "" && (!plugin_current(e) || e.root != job.root) {
		notice(&b.status, "Project changed during rendering. Reopen Plug-ins.", true)
		plugin_release(job)
		return true
	}
	if job.err != "" || (sync.atomic_load(&job.cancel) && job.task != .Save && job.saved == "") {
		if !sync.atomic_load(
			&job.cancel,
		) {notice(&b.status, job.err, true)} else if job.task == .Window {
			notice(&b.status, "Editor closed · Previous sound kept")
		}
		plugin_release(job)
		return true
	}
	switch job.task {
	case .Scan:
		plugin_unstage(b)
		plugin_release(b.catalog)
		plugin_release(b.page)
		b.page, b.values, b.params, b.controls = nil, nil, {}, false
		b.catalog = job
		b.files = {
			query = {active = true},
			matches = make([]int, len(job.catalog.items), vm.arena_allocator(&job.arena)),
		}
		plugin_filter(b, false)
		if b.bank.mode == .Browse {b.controls = true}
		if b.pending_slot_path_len > 0 {
			plugin_launch_pending_slot(e)
		}
	case .Inspect, .Window:
		if job.preset.id != "" {
			b.bank = {}
			notice(&b.status, fmt.tprintf("Recalled %s", job.preset.name))
		}
		if job.task == .Window {
			job.state_path = "Edited sound · unsaved"
			notice(
				&b.status,
				"Edited sound ready · Save state to keep it" if job.reply.state_kind == "native" else "Writable parameters only · Save state to keep them",
			)
		}
		plugin_unstage(b)
		plugin_release(b.page)
		b.page = job
		if (len(job.state) == 0 && b.input != .Track && b.input != .Song) ||
		   !plugin_input_available(b, b.input) {
			b.scope = .Solo
			b.input = .Sample
			if plugin_input_available(b, .Song) {
				b.input, b.scope = .Song, .InMix
			} else if !plugin_input_available(b, .Sample) {
				if plugin_input_available(
					b,
					.Note,
				) {b.input = .Note} else if plugin_input_available(b, .Track) {b.input = .Track}
			}
		}
		alloc := vm.arena_allocator(&job.arena)
		n := len(job.reply.parameters)
		b.params = {
			query = {active = true},
			matches = make([]int, n, alloc),
		}
		b.overrides = 0
		b.values = make([]f64, n, alloc)
		for p, i in job.reply.parameters {b.values[i] = p.value}
		b.controls = true
		plugin_filter(b, true)
		if job.task == .Inspect && b.auto_open_editor {
			b.auto_open_editor = false
			when !#config(SIG_PLUGIN_TEST, false) {
				if e.monitor.job == nil {plugin_open_window(e)}
			}
		}
	case .Save:
		if job.capture != nil {
			preset_store(e, job)
			plugin_release(job)
			return true
		}
		notice(
			&b.status,
			"Saved plug-in state" if job.reply.state_kind == "native" else "Saved writable parameters only",
		)
		plugin_release(job)
	case .Print:
		if job.source_print {
			attach_source(e, job)
			plugin_release(job)
			return true
		}
		if job.place_lane {
			plugin_song_place(e, job)
			plugin_release(job)
			return true
		}
		if n := job.reply.clipped_frames; n > 0 {
			notice(&b.status, fmt.tprintf("%d clipped  ·  %s", n, job.saved), true)
		} else {
			notice(&b.status, fmt.tprintf("Printed %s", job.saved))
		}
		plugin_release(job)
	case .Preview, .Add:
		defer if b.staged != job {plugin_release(job)}
		if !plugin_current(e) || job.revision != e.current.revision || e.root != job.root {
			notice(&b.status, "Project changed during rendering. Try again.", true)
			return true
		}
		if job.task == .Add {
			if plugin_commit(e, job) {plugin_close(e)}
		} else if e.device && job.preview.plan != nil {
			e.preview_row = -1
			slot := vacant_preview(&e.rt.preview_slots)
			vm.arena_destroy(&slot.arena)
			slot.plan, slot.arena = job.preview.plan, job.preview.arena
			job.preview = {}
			publish_preview(&e.rt, slot)
			if job.clip != "" || job.track != "" {b.staged = job}
			if job.reply.clipped_frames > 0 {
				notice(
					&b.status,
					fmt.tprintf("Preview clipped on %d frames", job.reply.clipped_frames),
					true,
				)
			}
		}
	}
	return true
}

@(private)
plugin_set :: proc(b: ^Plugin_Browser, i: int, value: f64) {
	if !plugin_ready(b) ||
	   i < 0 ||
	   i >= len(b.values) ||
	   math.is_inf(value) ||
	   math.is_nan(value) {return}
	p := b.page.reply.parameters[i]
	if !p.writable {return}
	v := clamp(value, p.min, p.max)
	if p.stepped {v = clamp(p.min + math.round((v - p.min) / p.step) * p.step, p.min, p.max)}
	if b.values[i] != v {
		plugin_unstage(b)
		b.parameter_serial += 1
		b.overrides += int(v != p.value) - int(b.values[i] != p.value)
	}
	b.values[i] = v
	b.status = {}
}
