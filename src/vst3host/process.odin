package vst3host

import "../pluginstate"
import "base:intrinsics"

MAX_LIVE_SETTINGS :: 64

@(private)
// Reload, bus layout, latency, parameter flags/steps, MIDI or ID mapping changed.
// Real-world samplers/synths (Soundpaint V, Kontakt 8, Serum 2) routinely fire
// kParamTitlesChanged, kLatencyChanged, and kMidiCCAssignmentChanged when loading
// patches; only abort live playback on structural reload/IO layout changes.
REOPEN_FLAGS ::
	(1 << 0) |
	(1 << 1) |
	LATENCY_CHANGED |
	(1 << 4) |
	(1 << 5) |
	(1 << 11) when #config(SIG_WINDOW_FIXTURE, false) ||
	#config(SIG_PLUGIN_TEST, false) ||
	ODIN_TEST else (1 << 0) |
	(1 << 1)

@(private)
LATENCY_CHANGED :: 1 << 3

// A finite audition can retry once before exposing any samples. Only
// kLatencyChanged permits retaining the selected buses and parameters.
// Lifecycle calls stay in the isolated worker's preparation phase.
restart_latency :: proc(inst: ^Instance) -> bool {
	if inst == nil || inst.mode != REALTIME || !inst.processing {return false}
	flags := intrinsics.atomic_load(&inst.handler.restart_flags)
	if flags & REOPEN_FLAGS != LATENCY_CHANGED {return false}
	if !deactivate(inst) || activate(inst) != "" {return false}
	// The original parameter queues survive the first process call.
	// Restore them for the same block with the same automation values.
	inst.changes.queues = inst.queue_storage[:inst.prepared_count]
	intrinsics.atomic_and(&inst.handler.restart_flags, ~i32(LATENCY_CHANGED))
	return !reopen_requested(inst)
}

// A processor can announce zero on activation, then announce its original
// latency again as soon as the same input arrives. Fold those notifications
// into the startup negotiation only if the two measured timings match.
confirm_latency :: proc(inst: ^Instance, expected_latency, expected_tail: int) -> bool {
	intrinsics.atomic_and(&inst.handler.restart_flags, ~i32(LATENCY_CHANGED))
	inst.latency, inst.tail = timing(inst)
	return(
		inst.latency == expected_latency &&
		inst.tail == expected_tail &&
		!reopen_requested(inst) \
	)
}

// Outside the initial activation, structural flags stay latched until reopen.
reopen_requested :: proc(inst: ^Instance) -> bool {
	return(
		inst.mode == REALTIME &&
		intrinsics.atomic_load(&inst.handler.restart_flags) & REOPEN_FLAGS != 0 \
	)
}

Setting :: pluginstate.Setting

@(private)
select_buses :: proc(inst: ^Instance) -> string {
	c, p := inst.component, inst.processor
	layout: [2][MAX_BUSES]u64
	counts: [2]i32
	for dir in i32(0) ..< 2 {
		n := c.v.bus_count(c, 0, dir)
		if n < 0 || n > MAX_BUSES || (dir == 1 && n == 0) {return "invalid VST3 bus layout"}
		counts[dir] = n
		for i in i32(0) ..< n {
			if p.v.get_bus(p, dir, i, &layout[dir][i]) != 0 {
				when #config(SIG_WINDOW_FIXTURE, false) || #config(SIG_PLUGIN_TEST, false) {
					return "cannot inspect VST3 bus arrangement"
				} else {
					if i == 0 && (dir == 1 || inst.audio_input) {
						return "cannot inspect VST3 bus arrangement"
					}
					layout[dir][i] = STEREO
				}
			}
		}
		if n > 0 && (dir == 1 || inst.audio_input) {layout[dir][0] = STEREO}
	}
	// A rejected request may still leave a usable arrangement. Recheck the
	// actual sizes after negotiation, including all inactive auxiliary buses.
	_ = p.v.set_buses(p, raw_data(layout[0][:]), counts[0], raw_data(layout[1][:]), counts[1])
	for dir in i32(0) ..< 2 {
		n := c.v.bus_count(c, 0, dir)
		if n != counts[dir] {return "VST3 bus count changed during setup"}
		inst.buses[dir] = make([]Audio_Bus, n)
		for i in i32(0) ..< n {
			b: Bus_Info
			if c.v.bus_info(c, 0, dir, i, &b) != 0 ||
			   b.channels < 0 ||
			   b.channels > 64 {return "invalid VST3 channel count"}
			use := i == 0 && (dir == 1 || inst.audio_input)
			if use {
				arr: u64
				if b.kind != 0 ||
				   b.channels != 2 ||
				   p.v.get_bus(p, dir, i, &arr) != 0 ||
				   arr != STEREO {
					return "VST3 requires a stereo main bus"
				}
			}
			// Inactive buses retain their full channel pointer array with nil
			// sample addresses (IAudioProcessor::AudioBusBuffers).
			channels := make([][^]f32, b.channels)
			inst.buses[dir][i] = {
				channels = b.channels,
				buffers  = raw_data(channels),
			}
		}
	}
	return ""
}

@(private)
activate_buses :: proc(inst: ^Instance) -> string {
	c := inst.component
	for kind in i32(0) ..< 2 {
		for dir in i32(0) ..< 2 {
			n := c.v.bus_count(c, kind, dir)
			if n < 0 || n > MAX_BUSES {return "invalid VST3 bus count"}
			for i in i32(0) ..< n {
				activate :=
					i == 0 &&
					((kind == 0 && (dir == 1 || inst.audio_input)) ||
							(kind == 1 && dir == 0 && inst.note_input))
				status := c.v.activate_bus(c, kind, dir, i, activate)
				if activate {
					if status != 0 {return "cannot activate VST3 bus"}
					inst.active_buses[kind][dir] = true
				}
			}
		}
	}
	return ""
}

// Only query from the host thread outside a processing call.
timing :: proc(inst: ^Instance) -> (latency, tail: int) {
	if inst == nil || !inst.active {return}
	p := inst.processor
	return int(p.v.latency(p)), int(p.v.tail(p))
}

prepare :: proc(inst: ^Instance, rate, max_frames: int, settings: []Setting) -> string {
	if inst == nil ||
	   !inst.initialized ||
	   inst.active ||
	   rate < 8000 ||
	   rate > 192000 ||
	   max_frames < 1 ||
	   max_frames > 16384 ||
	   len(settings) > 512 {return "invalid VST3 setup"}
	p := inst.processor
	if p.v.can_process(p, 0) != 0 {return "VST3 processor requires 32-bit float support"}
	if err := select_buses(inst); err != "" {return err}
	setup := Setup{inst.mode, 0, i32(max_frames), f64(rate)}
	if p.v.setup(p, &setup) != 0 {return "cannot set up VST3 processing"}
	if err := activate_buses(inst); err != "" {return err}
	inst.changes.obj = {&changes_table, IID_CHANGES, 1}
	inst.events.obj = {&event_table, IID_EVENTS, 1}
	// Keep the first block's restored values until process. Reserve room
	// for additional controls arriving alongside the very first notes.
	extra := MAX_LIVE_SETTINGS + prepare_midi(inst, max_frames) if inst.mode == REALTIME else 0
	inst.queue_storage = make([]Queue, len(settings) + extra)
	for &q in inst.queue_storage {q.obj = {&queue_table, IID_QUEUE, 1}}
	inst.changes.queues = inst.queue_storage[:len(settings)]
	for s, i in settings {
		t := inst.controller
		if t == nil ||
		   !normalized(s.value) ||
		   t.v.set(t, s.id, s.value) != 0 {return "cannot set VST3 parameter"}
		inst.changes.queues[i].id = s.id
		inst.changes.queues[i].value = s.value
	}
	inst.prepared_count = len(settings)
	inst.max_frames = max_frames
	// Standalone bounces default to 120 BPM in 4/4. Only claim valid
	// fields that can be derived exactly from the output sample position.
	inst.transport = {
		flags       = 1 << 1 | 1 << 17 | 1 << 9 | 1 << 10 | 1 << 13,
		rate        = f64(rate),
		tempo       = 120,
		numerator   = 4,
		denominator = 4,
	}
	return activate(inst)
}

@(private)
activate :: proc(inst: ^Instance) -> string {
	c, p := inst.component, inst.processor
	if c.v.set_active(c, true) != 0 {return "cannot activate VST3 component"}
	inst.active = true
	inst.latency, inst.tail = timing(inst)
	state := p.v.set_processing(p, true)
	if state != 0 && state != NOT_IMPLEMENTED {return "cannot start VST3 processor"}
	inst.processing = true
	return ""
}

// Every input event is relative to this block and stays live until process
// returns. Queued parameter changes are delivered once at the first sample.
process :: proc(
	inst: ^Instance,
	input, output: [2][]f32,
	events: []Event,
	beat := -1.0,
	settings: []Setting = nil,
	midi: []Midi_Event = nil,
	bar_start := -1.0,
) -> bool {
	if inst == nil ||
	   !inst.processing ||
	   len(settings) > MAX_LIVE_SETTINGS ||
	   ((len(settings) + len(midi) > 0) && inst.mode != REALTIME) ||
	   len(midi) > MAX_MIDI_EVENTS ||
	   len(events) > 512 ||
	   (len(events) > 0 && !inst.note_input) {return false}
	n := len(output[0])
	if n < 1 || n > inst.max_frames || len(output[1]) != n {return false}
	if inst.audio_input {
		if len(input[0]) != n || len(input[1]) != n {return false}
	} else if len(input[0]) != 0 || len(input[1]) != 0 {return false}
	t := &inst.transport
	beats_per_frame := t.tempo / (60 * t.rate)
	t.beat = beat if beat >= 0 else f64(t.project_frame) * beats_per_frame
	// VST3 reports both musical positions in quarters. A supplied bar
	// start and note positions come from the host's indexed mixed grid.
	t.bar = bar_start
	if bar_start < 0 {
		quarters_per_bar := f64(t.numerator) * 4 / f64(t.denominator)
		t.bar = f64(i64(t.beat / quarters_per_bar)) * quarters_per_bar
	}
	t.flags |= 1 << 11
	// The song clock holds during monitoring at rest. Continuous DSP
	// sample time still advances through pauses, loops and seeks.
	if t.flags & (1 << 1) == 0 {beats_per_frame = 0}
	for &e, i in events {
		if e.offset < 0 ||
		   int(e.offset) >= n ||
		   (i > 0 && e.offset < events[i - 1].offset) {return false}
		if bar_start < 0 {e.beat = t.beat + f64(e.offset) * beats_per_frame}
	}
	for e, i in midi {
		if e.offset < 0 ||
		   int(e.offset) >= n ||
		   (i > 0 && e.offset < midi[i - 1].offset) {return false}
	}
	if reopen_requested(inst) {return false}
	// The DSP receives one queue per ID. A live edit on the first block
	// replaces its prepared value. No controller/UI code runs here.
	used := len(inst.changes.queues)
	for s in settings {
		if !normalized(s.value) {return false}
		i := 0
		for i < used && inst.queue_storage[i].id != s.id {i += 1}
		if i == used {used += 1}
		inst.queue_storage[i].id = s.id
		inst.queue_storage[i].value = s.value
	}
	used = queue_midi(inst, midi, used)
	inst.changes.queues = inst.queue_storage[:used]
	for row, dir in inst.buses {
		for &bus, i in row {
			bus.silent = 0
			if i == 0 && (dir == 1 || inst.audio_input) {
				for ch in 0 ..< 2 {
					bus.buffers[ch] = raw_data(input[ch]) if dir == 0 else raw_data(output[ch])
				}
			}
		}
	}
	inst.events.events = events
	data := Process_Data {
		mode      = inst.mode,
		frames    = i32(n),
		inputs    = i32(len(inst.buses[0])),
		outputs   = i32(len(inst.buses[1])),
		input     = raw_data(inst.buses[0]),
		output    = raw_data(inst.buses[1]),
		params_in = &inst.changes,
		events_in = &inst.events,
		transport = t,
	}
	p := inst.processor
	status := p.v.process(p, &data)
	inst.events.events = nil
	if len(midi) > 0 {for &q in inst.changes.queues {q.count = 0}}
	inst.changes.queues = nil
	if t.flags & (1 << 1) != 0 {t.project_frame += i64(n)}
	t.continuous_frame += i64(n)
	return status == 0
}
