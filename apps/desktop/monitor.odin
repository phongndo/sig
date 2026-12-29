// Live rehearsal is scoped to one explicitly opened class. Never instantiate
// third-party code as a side effect of loading a project or a Lua profile.
package main

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import bridge "../../src/monitor"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import s "vendor:sdl3"

Monitor :: struct {
	job:                ^Monitor_Job,
	thread:             ^thread.Thread,
	source:             ^Plugin_Job, // UI identity only
	retiring:           ^Snapshot, // previous armed plan during a take transition
	stopping, ready:    bool,
	replay:             bool, // at most one explicit Listen while the last pass retires
	serial:             u64,
	sent:               []f64,
	touched:            []bool,
	held:               [128]s.Keycode,
	dropped, underruns: u32,
	held_notes:         u32,
	peak:               f32,
	reading:            Level_Reading,
	position:           int, // last displayed audition frame
}

Monitor_View :: struct {
	active, ready, audition, bypassed: bool,
	position, frames:                  int,
	underruns, latency:                int,
}

Monitor_Job :: struct {
	arena:            vm.Arena,
	region:           bridge.Mapping,
	audition:         bool, // the child owns both cursors, never an armed slot
	format, path, id: string,
	state:            []byte,
	problem:          string,
	finished:         bool,
	capture:          ^Plugin_Job, // published once by the UI, released after join
	// The worker owns the armed slot until the Playing transition.
	// Both slots keep a borrow until the supervisor and inputs have stopped.
	base, armed:      ^Snapshot,
	root, track:      string,
	lane:             string, // nonempty only for a scheduled MIDI instrument
	preinsert:        bool, // compare against the original channel source
	listen:           Listen_State,
}

monitor_view :: proc(e: ^Editor) -> Monitor_View {
	m := &e.monitor
	if m.replay {return {active = true, audition = true}}
	if m.job == nil || m.stopping {return {}}
	p := m.job.region.page
	return {
		active = true,
		ready = m.ready,
		audition = m.job.audition,
		bypassed = m.job.audition && sync.atomic_load(&p.wet) == 0,
		position = m.position,
		frames = int(sync.atomic_load(&p.total)),
		underruns = int(sync.atomic_load(&p.underruns)),
		latency = int(sync.atomic_load(&p.latency)),
	}
}

monitor_held :: proc(e: ^Editor) -> (pitch, count: int) {
	held := e.monitor.held_notes
	if !e.monitor.ready || held == 0 {return -1, 0}
	return int(held & 255), int(held >> 8)
}

monitor_toggle :: proc(e: ^Editor) {monitor_start_or_stop(e, false)}

audition_toggle :: proc(e: ^Editor) {monitor_start_or_stop(e, true)}

audition_bypass :: proc(e: ^Editor) {
	m := &e.monitor
	if m.stopping || m.job == nil || !m.job.audition {return}
	p := m.job.region.page
	sync.atomic_store(&p.wet, u32(1000) if sync.atomic_load(&p.wet) == 0 else 0)
}

@(private)
monitor_burst :: proc(d: ^Audio_Devices) -> int {
	return bridge.output_burst(d.frames, d.actual_frames, d.actual_rate)
}

// A system reroute can outgrow the worker's immutable lookahead. Stop
// once and keep the loaded controls available for an explicit restart.
monitor_rerouted :: proc(e: ^Editor) {
	m := &e.monitor
	if m.job == nil || m.stopping {return}
	if monitor_burst(&e.outputs) + bridge.BLOCK > m.job.region.page.lead {
		instrument_capture_interrupt(&e.recorder.input)
		monitor_stop(e)
		notice(&e.plugin.status, "Output buffer increased · restart plug-in playback", true)
	}
}

// Supply the current position even when a slow library opens mid-song.
// After the first queue is ready the callback owns the anchor exclusively.
@(private)
monitor_seed_motion :: proc(e: ^Editor, p: ^bridge.Page) {
	rt := &e.rt
	once := sync.atomic_load(&rt.once)
	window := playback_window(rt, e.current, once)
	if e.current.plan != nil {window = live_window(e.current.plan, window, !once)}
	motion := instrument_motion(e.current, transport_position(rt), window, transport_running(rt))
	bridge.publish_motion(p, 0, motion)
}

// The request is scoped to this exact song, lane and inspected class. A
// change to any of these invalidates both a running pass and a queued replay.
@(private)
audition_current :: proc(e: ^Editor, job: ^Monitor_Job) -> bool {
	b := &e.plugin
	return(
		e.device &&
		b.active &&
		b.job == nil &&
		b.bank.mode == .Closed &&
		e.current == job.base &&
		plugin_current(e) &&
		e.root == job.root &&
		!transport_running(&e.rt) &&
		!record_busy(e) &&
		plugin_can_listen(b) &&
		b.page.path == job.path &&
		b.page.reply.id == job.id &&
		b.page.reply.format == job.format &&
		plugin_audition_track(b) == job.track &&
		(b.scope == .Source) == job.preinsert &&
		plugin_audition_lane(b) == job.lane \
	)
}

@(private)
monitor_start_or_stop :: proc(e: ^Editor, audition: bool) {
	b, m := &e.plugin, &e.monitor
	if m.replay {m.replay = false; return}
	if m.stopping {monitor_reap(e, false)}
	if m.job != nil {
		// The last samples can be consumed a few milliseconds before the
		// worker exits. Honor a quick replay without joining on the UI thread.
		if m.stopping && audition && m.job.audition && audition_current(e, m.job) {
			m.replay = true
			return
		}
		if m.stopping {notice(&b.status, "Previous plug-in is closing", true)} else {monitor_stop(e)}
		return
	}
	if !plugin_ready(b) || b.job != nil {return}
	if record_busy(e) {notice(&b.status, "Finish the current take first", true); return}
	if audition {
		if !plugin_can_listen(b) {return}
		if !plugin_current(e) ||
		   e.current.project == nil ||
		   len(e.current.validated.manifest) == 0 {
			notice(&b.status, "Project changed. Reopen Plug-ins to listen.", true)
			return
		}
		if edit_busy(e) || e.swap.active {
			notice(&b.status, "Finish the current take or edit first", true)
			return
		}
		if why := plugin_track_problem(e, .Print); why != "" {
			notice(&b.status, why, true)
			return
		}
	} else if !b.page.reply.has_note_input {return}
	if !e.device || e.current == nil || e.current.project == nil {
		notice(&b.status, "Choose an audio output to play live", true)
		return
	}
	if !audition && e.grid.track == nil && len(e.current.project.tracks) != 0 {
		notice(&b.status, "Select a destination track to play this instrument", true)
		return
	}
	initial: [bridge.MAX_PARAMS]bridge.Control
	count := 0
	for param, i in b.page.reply.parameters {
		if !param.writable || b.values[i] == param.value {continue}
		if count >= len(initial) {
			notice(&b.status, "Up to 512 initial parameter changes are supported", true)
			return
		}
		initial[count] = {param.id, b.values[i]}
		count += 1
	}
	size := monitor_burst(&e.outputs)
	if size > bridge.MAX_BURST {
		notice(
			&b.status,
			"Output period too long for live playback · choose another output or use Preview",
			true,
		)
		return
	}
	meter := model.resolved_meter(e.current.project.meter)
	#assert(bridge.MAX_TEMPOS == model.MAX_TEMPO_POINTS)
	points := e.current.project.tempo_points
	tempos: [][2]u32
	if !audition && len(points) > 0 {
		tempos = make([][2]u32, len(points), context.temp_allocator)
		for p, i in points {tempos[i] = {u32(p.tick), u32(p.tempo_milli)}}
	}
	#assert(bridge.MAX_METERS == model.MAX_METER_POINTS)
	meters: [][2]u32
	if changes := e.current.project.meter_points; !audition && len(changes) > 0 {
		meters = make([][2]u32, len(changes), context.temp_allocator)
		for p, i in changes {meters[i] = {u32(p.tick), u32(p.numerator) << 16 | u32(p.denominator)}}
	}
	region, ok := bridge.create(
		size,
		e.current.project.tempo_milli,
		initial[:count],
		audition,
		{meter.numerator, meter.denominator},
		tempos,
		meters,
	)
	if !ok {
		notice(&b.status, "Cannot prepare plug-in audio", true)
		return
	}
	if !audition {monitor_seed_motion(e, region.page)}
	job := new(Monitor_Job)
	job.region = region
	job.audition = audition
	alloc := vm.arena_allocator(&job.arena)
	job.root = strings.clone(e.root, alloc)
	job.base = e.current
	sync.atomic_add(&job.base.borrows, 1)
	if audition {
		job.track = strings.clone(plugin_audition_track(b), alloc)
		job.lane = strings.clone(plugin_audition_lane(b), alloc)
		job.preinsert = b.scope == .Source
	} else {
		job.armed = vacant(snapshot_pool(e), e.current, e.swap.variant)
		sync.atomic_add(&job.armed.borrows, 1)
		job.armed.input, job.armed.tap = {}, {}
		if e.grid.track != nil {job.track = e.grid.track.id}
		job.listen.bus = e.listen.bus
		if len(e.listen.lanes) > 0 {
			job.listen.lanes = make([dynamic]Listen_Row, len(e.listen.lanes), alloc)
			copy(job.listen.lanes[:], e.listen.lanes[:])
		}
	}
	job.path = strings.clone(b.page.path, alloc)
	job.format = strings.clone(b.page.reply.format, alloc)
	job.id = strings.clone(b.page.reply.id, alloc)
	job.state = slice.clone(b.page.state, alloc)
	m.sent = slice.clone(b.values, alloc)
	m.touched = make([]bool, len(b.values), alloc)
	for param, i in b.page.reply.parameters {m.touched[i] = b.values[i] != param.value}
	m.serial = b.parameter_serial
	m.source = b.page
	m.job = job
	b.status = {}
	m.thread = thread.create_and_start_with_poly_data(job, monitor_worker)
	if m.thread == nil {
		monitor_stop(e)
		monitor_reap(e, false)
		notice(&b.status, "Cannot start plug-in supervisor", true)
	} else if audition {
		// Pause in place. A nil preview plan fades out an earlier print,
		// without retiring the old slot until the callback is done.
		if transport_running(&e.rt) {transport_pause(&e.rt)}
		publish_preview(&e.rt, vacant_preview(&e.rt.preview_slots))
		e.preview_row = -1
	}
}

// Only a confirmed Save dialog can issue this request. Record resets as
// well as edits, since the last change may still be queued in the child.
@(private)
monitor_save :: proc(e: ^Editor, name: [32]byte, path: string, project := false) -> string {
	b, m := &e.plugin, &e.monitor
	if !m.ready ||
	   m.stopping ||
	   m.job == nil ||
	   m.job.audition ||
	   m.job.region.name != name ||
	   m.source != b.page ||
	   e.current != m.job.base ||
	   sync.atomic_load(&m.job.region.page.phase) != .Playing ||
	   sync.atomic_load(&m.job.finished) {return "Live instrument is no longer available"}
	p := m.job.region.page
	n := 0
	for param, i in b.page.reply.parameters {
		if !param.writable || (!m.touched[i] && b.values[i] == param.value) {continue}
		if n == len(p.final) {return "Cannot save more than 512 edited controls"}
		p.final[n] = {param.id, b.values[i]}
		n += 1
	}
	save := new(Plugin_Job)
	save.task = .Save
	if project {save.capture = new_capture()}
	alloc := vm.arena_allocator(&save.arena)
	save.format = strings.clone(m.job.format, alloc)
	save.id = strings.clone(m.job.id, alloc)
	save.state_path = strings.clone(path, alloc)
	save.expected = make(map[u32]Saved_Control, len(b.values), alloc)
	for param, i in b.page.reply.parameters {
		if param.writable {
			save.expected[param.id] = {b.values[i], m.touched[i] || b.values[i] != param.value}
		}
	}
	b.job, b.status, b.dragging = save, {}, false
	p.final_count, p.capture = n, true
	sync.atomic_store(&m.job.capture, save)
	monitor_stop(e)
	return ""
}

monitor_panic :: proc(e: ^Editor) {
	m := &e.monitor
	if m.job == nil || m.stopping || m.job.audition {return}
	m.held = {}
	bridge.request_panic(m.job.region.page)
}

// Store the pitch on key-down. Changing octave or keyboard layout while a
// key is held must release the original note, including after a focus change.
monitor_key :: proc(e: ^Editor, code: s.Keycode, pitch: int, down: bool) -> bool {
	m := &e.monitor
	if !m.ready || code == 0 || m.job.audition {return false}
	p := m.job.region.page
	for &key, i in m.held {
		if key != code {continue}
		if down {return true}
		key = 0
		return bridge.push(p, &p.keyboard, 0x80 | (u32(i) << 8))
	}
	if !down || pitch < 0 || pitch >= len(m.held) || m.held[pitch] != 0 {return false}
	if !bridge.push(p, &p.keyboard, 0x90 | (u32(pitch) << 8) | (100 << 16)) {return false}
	m.held[pitch] = code
	return true
}

// Detachment never waits for a module to return. The worker owns a deep
// copy of its launch data, so the page and selection can change immediately.
monitor_stop :: proc(e: ^Editor) {
	m := &e.monitor
	m.replay = false
	if m.job == nil || m.stopping {return}
	if e.recorder.instrument {record_stop(e)}
	if m.retiring != nil {bridge.connect(&m.retiring.input, nil)}
	if m.ready && m.job.audition {
		bridge.connect(&e.rt.audition, nil)
	} else if m.ready {
		bridge.connect(&m.job.armed.input, nil)
		bridge.connect(&e.rt.monitor, nil)
		// A project refresh already published its replacement.
		if e.current == m.job.base {publish(&e.rt, m.job.base)}
	}
	m.stopping, m.ready, m.source = true, false, nil
	sync.atomic_store(&m.job.region.page.stop, true)
}

// At shutdown the device and MIDI producer have both already joined.
monitor_reap :: proc(e: ^Editor, shutdown: bool) {
	m := &e.monitor
	if m.job == nil {return}
	if shutdown {
		if save := sync.atomic_load(&m.job.capture);
		   save != nil {sync.atomic_store(&save.cancel, true)}
		monitor_stop(e)
	}
	if !m.stopping {return}
	if !instrument_retire(m) {return}
	if m.job.audition {
		if !bridge.quiescent(&e.rt.audition) {return}
	} else if !bridge.quiescent(&e.rt.monitor) || !bridge.quiescent(&m.job.armed.input) {return}
	if m.thread != nil {
		if !shutdown && !thread.is_done(m.thread) {return}
		thread.join(m.thread)
		thread.destroy(m.thread)
	}
	sync.atomic_sub(&m.job.base.borrows, 1)
	if m.job.armed != nil {sync.atomic_sub(&m.job.armed.borrows, 1)}
	if save := sync.atomic_load(&m.job.capture); save != nil {
		b := &e.plugin
		if b.job == save {
			b.job = nil
			if save.capture != nil &&
			   (m.job.problem != "" ||
					   save.reply.state_kind == "" ||
					   sync.atomic_load(&save.cancel)) {
				// Stop & save is one-way. Never retry against a dead child or
				// substitute the previous page state for a failed live capture.
				preset_back(b)
			}
			if m.job.problem != "" {
				notice(&b.status, m.job.problem, m.job.problem != "Cancelled")
			} else if save.reply.state_kind == "" {
				notice(&b.status, "Instrument exited without saving state", true)
			} else if save.capture != nil {
				preset_store(e, save)
			} else {
				notice(
					&b.status,
					"Saved live instrument state" if save.reply.state_kind == "native" else "Saved writable parameters only",
				)
			}
		}
		plugin_release(save)
	}
	bridge.close(&m.job.region)
	vm.arena_destroy(&m.job.arena)
	free(m.job)
	m^ = {}
}

monitor_update :: proc(e: ^Editor) -> bool {
	b, m := &e.plugin, &e.monitor
	if m.job == nil {return false}
	retired := !m.stopping && m.retiring != nil && instrument_retire(m)
	if !m.stopping &&
	   (!e.device ||
			   !b.active ||
			   b.page != m.source ||
			   !plugin_ready(b) ||
			   e.current != m.job.base ||
			   (m.job.audition && !audition_current(e, m.job))) {
		if !e.device || e.current != m.job.base {instrument_capture_interrupt(&e.recorder.input)}
		monitor_stop(e)
	}
	if m.stopping {
		m.replay = m.replay && audition_current(e, m.job)
		replay := m.replay
		monitor_reap(e, false)
		if m.job != nil {return false}
		if replay {monitor_start_or_stop(e, true)}
		return true
	}
	p := m.job.region.page
	finished := sync.atomic_load(&m.job.finished)
	phase := sync.atomic_load(&p.phase)
	if m.job.audition &&
	   phase == .Stopped &&
	   sync.atomic_load(&p.read) == sync.atomic_load(&p.total) {
		if n := sync.atomic_load(&p.underruns); n > 0 {
			notice(&b.status, fmt.tprintf("Listen ended · %d buffer underruns", n), true)
		} else {notice(&b.status, "Listen ended")}
		monitor_stop(e)
		monitor_reap(e, false)
		return true
	}
	if phase == .Failed || finished {
		message := "Plug-in disconnected"
		if phase == .Failed {
			message = strings.string_from_ptr(&p.error[0], len(p.error))
			message = strings.trim_right(message, "\x00")
		} else if m.job.problem != "" {
			message = m.job.problem
		}
		notice(&b.status, message, true)
		instrument_capture_interrupt(&e.recorder.input)
		monitor_stop(e)
		monitor_reap(e, false)
		return true
	}
	if phase != .Playing {
		if !m.ready &&
		   !m.job.audition &&
		   sync.atomic_load(&p.write) == 0 {monitor_seed_motion(e, p)}
		return false
	}
	refresh := !m.ready || retired
	if m.job.audition {
		if !m.ready {
			if n := sync.atomic_load(&p.total); n == 0 || n > RATE * audio.MAX_STEM_SECONDS {
				notice(&b.status, "Invalid mix duration", true)
				monitor_stop(e)
				return true
			}
			bridge.connect(&e.rt.audition, p)
			m.ready = true
		}
		if r := int(sync.atomic_load(&p.read)); r != m.position {
			refresh = true
			m.position = r
		}
	} else if !m.ready {
		bridge.connect(&m.job.armed.input, p)
		publish(&e.rt, m.job.armed)
		bridge.connect(&e.rt.monitor, p)
		// Leave the sampler empty while the live route owns MIDI. An
		// in-flight note during detachment must never hit a stale bank.
		audio.controller_handoff(e.rt.controller)
		if e.rt.controller != nil {
			_ = audio.bind_controller(e.rt.controller, "", "", RATE, 0, 0)
			e.midi.bound = false
		}
		m.ready = true
	}
	if m.job.armed != nil && sync.atomic_load(&m.job.armed.tap.peak) > 0 {refresh = true}
	if b.parameter_serial != m.serial {
		// Retry the unsent suffix at the next UI tick on backpressure.
		for v, i in b.values {
			if v == m.sent[i] {continue}
			if !bridge.send_control(p, {b.page.reply.parameters[i].id, v}) {return true}
			m.sent[i] = v
			m.touched[i] = true
		}
		m.serial = b.parameter_serial
	}
	dropped := sync.atomic_load(&p.dropped)
	if dropped != m.dropped {
		m.dropped = dropped
		// The child may already have recovered and accepted newer keys.
		// Keep physical bindings until key-up so their releases still arrive.
		notice(&b.status, "Live MIDI overflow · check held notes and controllers", true)
		refresh = true
	}
	if held := sync.atomic_load(&p.held); held != m.held_notes {
		m.held_notes = held
		refresh = true
	}
	underruns := sync.atomic_load(&p.underruns)
	if underruns != m.underruns {
		m.underruns = underruns
		refresh = true
	}
	return refresh
}

@(private)
monitor_worker :: proc(job: ^Monitor_Job) {
	context.allocator = vm.arena_allocator(&job.arena)
	defer sync.atomic_store(&job.finished, true)
	if !job.audition {job.problem = monitor_prepare(job)}
	if job.problem == "" {job.problem = monitor_run(job)}
}

// Build a distinct plan and DSP state while the old program keeps playing.
// A new blank document has no strip yet. Use a temporary unity strip so the
// master chain is still applied without inserting anything in the document.
@(private)
monitor_prepare :: proc(job: ^Monitor_Job) -> string {
	return prepare_instrument(job.armed, job.base, job.root, job.track, &job.listen)
}

@(private)
prepare_instrument :: proc(
	slot, base: ^Snapshot,
	root, track: string,
	listen: ^Listen_State,
) -> string {
	vm.arena_free_all(&slot.arena)
	context.allocator = vm.arena_allocator(&slot.arena)
	project := base.project^
	name := track
	empty: [1]model.Track
	if len(project.tracks) == 0 && name == "" {
		name = "live"
		empty[0].id = name
		project.tracks = empty[:]
	}
	if name == "" {return "Live input needs a mixer track"}
	slot.seed, slot.mix_row = {}, 0
	slot.plan, slot.problem = listen_compile(&project, root, listen, name, &slot.assets)
	if slot.problem != "" {return slot.problem}
	if audio.live_track(slot.plan) < 0 {
		audio.release_assets(&slot.assets)
		slot.plan = nil
		return "Could not arm the selected track"
	}
	slot.seed, slot.problem = audio.prepare_cursor(slot.plan)
	if slot.problem != "" {slot.plan = nil; audio.release_assets(&slot.assets)}
	return slot.problem
}

@(private)
monitor_run :: proc(job: ^Monitor_Job) -> string {
	p := job.region.page
	if sync.atomic_load(&p.stop) {return ""}
	cli := plugin_cli()
	if !os.is_absolute_path(cli) ||
	   !os.is_file(cli) {return "Install the matching Sig CLI beside the editor"}
	state_path := ""
	dir, err := os.mkdir_temp("", "sig-monitor-*", context.allocator)
	if err != nil {return "Cannot stage plug-in state"}
	defer os.remove_all(dir)
	when ODIN_OS != .Windows {
		if os.chmod(dir, {.Read_User, .Write_User, .Execute_User}) !=
		   nil {return "Cannot secure plug-in state"}
	}
	staged := fmt.aprintf("%s/capture.sigstate", dir)
	if len(job.state) > 0 {
		state_path = fmt.aprintf("%s/input.sigstate", dir)
		if why := files.publish(state_path, job.state); why != "" {return why}
	}
	if job.audition {
		// The child checks the saved manifest before loading plug-in code.
		root, problem := os.get_absolute_path(job.root, context.allocator)
		if problem != nil {return "Cannot resolve the project folder"}
		expected := fmt.aprintf("%s/expected.json", dir)
		if why := files.publish(expected, job.base.validated.manifest); why != "" {return why}
		if sync.atomic_load(&p.stop) {return ""}
		args := [?]string {
			cli,
			"_rehearse" if job.lane != "" else "_listen_source" if job.preinsert else "_listen",
			bridge.name(&job.region),
			job.format,
			job.path,
			job.id,
			root,
			job.track,
			fmt.aprintf("%d", job.base.revision),
			expected,
			"",
			"",
		}
		count := 10
		if job.lane != "" {
			args[count] = job.lane
			count += 1
		}
		if state_path != "" {
			args[count] = state_path
			count += 1
		}
		child, start_err := os.process_start({command = args[:count]})
		if start_err != nil {return "Cannot start the mix audition"}
		return monitor_supervise(job, child)
	}
	args := [8]string {
		cli,
		"_instrument",
		bridge.name(&job.region),
		job.format,
		job.path,
		job.id,
		staged,
		state_path,
	}
	child, start_err := os.process_start({command = args[:7] if state_path == "" else args[:]})
	if start_err != nil {return "Cannot start live instrument"}
	result := monitor_supervise(job, child)
	return monitor_finish(job, staged, result)
}

@(private)
monitor_finish :: proc(job: ^Monitor_Job, staged, result: string) -> string {
	p := job.region.page
	save := sync.atomic_load(&job.capture)
	if save == nil {return result}
	if sync.atomic_load(&save.cancel) {return "Cancelled"}
	phase := sync.atomic_load(&p.phase)
	if phase == .Failed {
		if detail := strings.trim_right(string(p.error[:]), "\x00"); detail != "" {return detail}
		return "Instrument could not save its state"
	}
	if result != "" {return result}
	if phase != .Captured {return "Instrument exited without saving state"}
	return plugin_publish_state(save, staged)
}

@(private)
monitor_supervise :: proc(
	job: ^Monitor_Job,
	child: os.Process,
	save_timeout := 30 * time.Second,
) -> string {
	p := job.region.page
	since := time.tick_now()
	stopping, playing := false, false
	progress: u32
	for {
		state, wait_err := os.process_wait(child, 0)
		if wait_err == nil {
			if state.success && state.exit_code == 0 {return ""}
			if state.exit_code == 2 && sync.atomic_load(&p.progress) == 0 {
				return(
					"Cannot attach audio worker. Check that sig and sig-editor are the same version." \
				)
			}
			return(
				"Effect process exited unexpectedly" if job.audition && job.lane == "" else "Instrument process exited unexpectedly" \
			)
		}
		why := ""
		if wait_err != .Timeout {why = "Lost the plug-in process"}
		if !stopping && sync.atomic_load(&p.stop) {
			since, stopping = time.tick_now(), true
		}
		sync.atomic_add(&p.heart, 1)
		if stopping {
			if save := sync.atomic_load(&job.capture); save != nil {
				if sync.atomic_load(&save.cancel) {why = "Cancelled"}
				if time.tick_since(since) >
				   save_timeout {why = "Saving live instrument state timed out"}
			} else if time.tick_since(since) > 250 * time.Millisecond {
				why = "Effect stopped" if job.audition && job.lane == "" else "Instrument stopped"
			}
		} else {
			if next := sync.atomic_load(&p.progress); next != progress {
				if !playing {bridge.unlink(&job.region)}
				progress, since, playing = next, time.tick_now(), true
			}
			if playing && time.tick_since(since) > 2 * time.Second ||
			   time.tick_since(since) > 30 * time.Second {
				why =
					"Effect process stopped responding" if job.audition && job.lane == "" else "Instrument stopped responding"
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
