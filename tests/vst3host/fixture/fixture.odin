// Native test module. No external SDK or user-installed plug-ins required.
// The gain class uses a separate controller, the instrument a shared one.
package vst3host_fixture

import v "../../../src/vst3host"
import fixture "../../pluginhost"

gain_id := v.uid(0xBA430101, 0x74724D0E, 0xA6ED3271, 0x9D412F71)
tone_id := v.uid(0xBA430102, 0x74724D0E, 0xA6ED3271, 0x9D412F71)
bad_id := v.uid(0xBA430103, 0x74724D0E, 0xA6ED3271, 0x9D412F71)
controller_id := v.uid(0xBA430104, 0x74724D0E, 0xA6ED3271, 0x9D412F71)

nan_id := v.uid(0xBA430105, 0x74724D0E, 0xA6ED3271, 0x9D412F71)
nonfinite, entered, initialized, editing, active, processing, tone, fail_init: bool
gain, velocity: f32
soft, refuse_save: bool
gates: fixture.Gates
mode, max_frames: i32
live_origin: i64
rate: f64
timing: fixture.Timing
frame: i64
restore_stage: int
controller_synced: bool
handler: rawptr
seed: f64
view_open: bool
factory := v.Factory{&factory_table}
component := v.Component{&component_table}
controller := v.Controller{&controller_table}
processor := v.Processor{&processor_table}

when ODIN_OS == .Darwin {
	@(export)
	bundleEntry :: proc "c" (bundle: rawptr) -> bool {entered = bundle != nil; return entered}
	@(export)
	bundleExit :: proc "c" () -> bool {entered = false; return true}
} else when ODIN_OS == .Windows {
	@(export)
	InitDll :: proc "c" () -> bool {entered = true; return true}
	@(export)
	ExitDll :: proc "c" () -> bool {entered = false; return true}
} else {
	@(export)
	ModuleEntry :: proc "c" (handle: rawptr) -> bool {entered = handle != nil; return entered}
	@(export)
	ModuleExit :: proc "c" () -> bool {entered = false; return true}
}

@(export)
GetPluginFactory :: proc "c" () -> ^v.Factory {
	if !entered {return nil}
	return &factory
}

query :: proc "c" (self: rawptr, iid: ^v.UID, out: ^rawptr) -> i32 {
	out^ = nil
	if iid^ == v.IID_UNKNOWN {out^ = self; return 0}
	if self == &view && iid^ == v.uid(0x65ED9690, 0x8AC44525, 0x8AADEF7A, 0x72EA703F) {
		out^ = &scale_object
		return 0
	}
	if self == &controller &&
	   tone &&
	   iid^ == v.uid(0xdf0ff9f7, 0x49b74669, 0xb63ab732, 0x7adbf5e5) {
		out^ = &mapping
		return 0
	}
	if self == &component {
		if iid^ == v.IID_PROCESSOR {out^ = &processor; return 0}
		if tone && iid^ == v.IID_CONTROLLER {out^ = &controller; return 0}
	}
	return v.NO_INTERFACE
}

retain :: proc "c" (self: rawptr) -> u32 {return 1}
UNKNOWN :: v.Unknown_VTable{query, retain, retain}

// The three controls alias Level on channel 16. Channel 15 advertises
// a stale ID to test defensive mapping.
mapping := v.Midi_Mapping{&mapping_table}
mapping_table := v.Midi_Mapping_VTable {
	base = UNKNOWN,
	assignment = proc "c" (
		self: ^v.Midi_Mapping,
		bus: i32,
		channel, number: i16,
		id: ^u32,
	) -> i32 {
		if bus != 0 || channel < 14 || (number != 1 && number != 128 && number != 129) {return 1}
		id^ = param_id() if channel == 15 else 999
		return 0
	},
}

factory_table := v.Factory_VTable {
	base = UNKNOWN,
	info = proc "c" (self: ^v.Factory, info: ^v.Factory_Info) -> i32 {
		copy(info.vendor[:], "Sig Test")
		return 0
	},
	count = proc "c" (self: ^v.Factory) -> i32 {return 5},
	class_info = proc "c" (self: ^v.Factory, index: i32, info: ^v.Class_Info) -> i32 {
		if index < 0 || index >= 5 {return 1}
		info^ = {}
		if index == 1 {
			info.id = controller_id
			copy(info.category[:], "Component Controller Class")
			return 0
		}
		copy(info.category[:], v.AUDIO_CLASS)
		switch index {
		case 0:
			info.id = gain_id; copy(info.name[:], "Sig Test Gain")
		case 2:
			info.id = tone_id; copy(info.name[:], "Sig Test Tone")
		case 4:
			info.id = nan_id; copy(info.name[:], "Sig Test Nonfinite")
		case 3:
			info.id = bad_id; copy(info.name[:], "Sig Test Failure")
		}
		return 0
	},
	create = proc "c" (self: ^v.Factory, id, iid: ^v.UID, out: ^rawptr) -> i32 {
		out^ = nil
		if id^ == controller_id && iid^ == v.IID_CONTROLLER && initialized && !tone {
			out^ = &controller
			return 0
		}
		if iid^ != v.IID_COMPONENT || initialized {return 1}
		tone = id^ == tone_id
		fail_init = id^ == bad_id
		nonfinite = id^ == nan_id
		if !tone && !fail_init && !nonfinite && id^ != gain_id {return 1}
		out^ = &component
		return 0
	},
}

initialize :: proc "c" (self, host: rawptr) -> i32 {
	if fail_init || host == nil {return 1}
	h := (^^v.Host_VTable)(host)^
	app: rawptr
	if h.query(host, &v.IID_HOST, &app) != 0 || app == nil {return 1}
	name: [128]u16
	ok := h.name(app, &name) == 0 && name[0] == 'S'
	_ = h.release(app)
	if !ok {return 1}
	if self == &component {
		if initialized {return 1}
		initialized = true
		gain = 0.5 if tone else 1
		soft, refuse_save = false, false
		velocity = 0
		gates = {}
		frame = 0
		restore_stage = 0
		controller_synced = tone
		seed = f64(gain)
	} else {
		if !initialized || tone || editing {return 1}
		editing = true
	}
	return 0
}

terminate :: proc "c" (self: rawptr) -> i32 {
	if self == &component {initialized = false} else {editing = false}
	return 0
}

PLUGIN :: v.Plugin_VTable{UNKNOWN, initialize, terminate}

bus_count :: proc "c" (self: ^v.Component, media, dir: i32) -> i32 {
	if media == 1 {return 1 if tone && dir == 0 else 0}
	if dir == 1 {return 2}
	return 0 if tone else 1
}

component_table := v.Component_VTable {
	io_mode = proc "c" (self: ^v.Component, io: i32) -> i32 {
		if initialized {return 1}
		mode = v.REALTIME if io == v.IO_ADVANCED else v.OFFLINE
		return 0
	},
	get_state = save_component,
	set_state = restore_component,
	plugin = PLUGIN,
	controller_id = proc "c" (self: ^v.Component, id: ^v.UID) -> i32 {
		if tone || initialized {return 1}
		id^ = controller_id
		return 0
	},
	bus_count = bus_count,
	bus_info = proc "c" (self: ^v.Component, media, dir, index: i32, info: ^v.Bus_Info) -> i32 {
		if index < 0 || index >= bus_count(self, media, dir) {return 1}
		info^ = {
			media     = media,
			direction = dir,
			channels  = 2 if media == 0 else 16,
			kind      = index,
		}
		return 0
	},
	activate_bus = proc "c" (self: ^v.Component, media, dir, index: i32, state: bool) -> i32 {
		return 1 if index > 0 && state else 0
	},
	set_active = proc "c" (self: ^v.Component, state: bool) -> i32 {
		if !initialized || active == state || processing {return 1}
		// Some processors (e.g. Nebula) announce zero delay on reset and
		// discover it all over again in their next first block.
		if !state &&
		   mode == v.REALTIME &&
		   (timing.latency == 301 || rate == 44001 && timing.latency == 512) &&
		   handler != nil {
			frame = 0
			if tone {gates = {}; velocity = 0; gain = 1}
			fixture.timing_setup(&timing, rate)
			h := (^^v.Handler_VTable)(handler)^
			_ = h.restart(handler, 1 << 3)
		}
		active = state
		return 0
	},
}

param_id :: proc "c" () -> u32 {return 10 if tone else 1}

controller_table := v.Controller_VTable {
	get_state = save_controller,
	component_state = sync_controller,
	set_state = restore_controller,
	plugin = PLUGIN,
	count = proc "c" (self: ^v.Controller) -> i32 {return 1 if (editing || tone) else -1},
	info = proc "c" (self: ^v.Controller, index: i32, info: ^v.Parameter_Info) -> i32 {
		info^ = {
			id            = param_id(),
			default_value = f64(gain),
		}
		title := "Level" if tone else "Gain"
		for c, i in title {info.title[i] = u16(c)}
		return 0
	},
	get = proc "c" (self: ^v.Controller, id: u32) -> f64 {
		return f64(gain) if controller_synced else 0
	},
	// The processor must receive the queue. Setting the controller alone
	// deliberately does not affect sound.
	set = proc "c" (self: ^v.Controller, id: u32, value: f64) -> i32 {
		if id != param_id() {return 1}
		seed = value
		return 0
	},
	set_handler = proc "c" (self: ^v.Controller, h: rawptr) -> i32 {handler = h; return 0},
	create_view = rawptr(create_view),
}

processor_table := v.Processor_VTable {
	base = UNKNOWN,
	set_buses = proc "c" (
		self: ^v.Processor,
		ins: [^]u64,
		n_in: i32,
		outs: [^]u64,
		n_out: i32,
	) -> i32 {
		return 0 if n_out == 2 && outs[0] == v.STEREO else 1
	},
	get_bus = proc "c" (
		self: ^v.Processor,
		dir, index: i32,
		layout: ^u64,
	) -> i32 {layout^ = v.STEREO; return 0},
	can_process = proc "c" (self: ^v.Processor, size: i32) -> i32 {return size},
	setup = proc "c" (self: ^v.Processor, setup: ^v.Setup) -> i32 {
		if !initialized || setup.mode != mode || setup.size != 0 || setup.max_frames < 1 {return 1}
		rate = setup.rate
		fixture.timing_setup(&timing, rate)
		max_frames = setup.max_frames
		return 0
	},
	set_processing = proc "c" (self: ^v.Processor, state: bool) -> i32 {
		if !active || state == processing {return 1}
		processing = state
		return 0
	},
	process = process,
	latency = proc "c" (self: ^v.Processor) -> u32 {return timing.latency},
	tail = proc "c" (self: ^v.Processor) -> u32 {return timing.tail},
}

process :: proc "c" (self: ^v.Processor, data: ^v.Process_Data) -> i32 {
	if !processing ||
	   (restore_stage != 0 && restore_stage != 3) ||
	   data.frames <= 0 ||
	   data.frames > max_frames ||
	   data.mode != mode ||
	   data.size != 0 ||
	   data.outputs != 2 ||
	   data.output[1].channels != 2 ||
	   data.output[1].buffers == nil ||
	   data.output[1].buffers[0] != nil ||
	   data.transport == nil ||
	   data.transport.rate != rate {return 1}
	clock := data.transport
	armed := mode == v.REALTIME && tone && max_frames == 128
	if !armed && clock.continuous_frame != clock.project_frame {return 1}
	fractional := mode == v.OFFLINE && rate == 31728
	dense := mode == v.OFFLINE && rate == 8000 && clock.tempo == 400
	from_track :=
		mode == v.OFFLINE && rate == 44008 ||
		!tone && clock.numerator == 7 && fixture.listening(&timing, clock.tempo)
	probe :=
		from_track ||
		dense ||
		fractional ||
		mode == v.OFFLINE && (rate == 32766 || rate == 32768 || rate == 32770)
	clock_fields :: 1 << 17 | 1 << 9 | 1 << 10 | 1 << 11 | 1 << 13
	if clock.flags & clock_fields != clock_fields {return 1}
	playing := clock.flags & 2 != 0
	mapped := fixture.mapped_signature(int(clock.numerator)) && rate == 48000
	delayed := armed && fixture.listening(&timing, clock.tempo)
	scheduled :=
		armed &&
		clock.numerator == 5 &&
		clock.denominator == 8 &&
		(clock.tempo == 100 || clock.tempo == 120)
	if mapped {
		if armed && clock.continuous_frame != frame ||
		   !fixture.tempo_map(
				   frame,
				   clock.project_frame,
				   int(data.frames),
				   clock.tempo,
				   clock.beat,
				   clock.bar,
				   clock.cycle_start,
				   clock.cycle_end,
				   playing,
				   clock.flags & 4 != 0,
				   int(clock.numerator),
				   int(clock.denominator),
			   ) {return 1}
		scheduled = armed && clock.flags & 4 == 0
	} else if armed {
		if clock.continuous_frame != frame {return 1}
		if scheduled {
			if clock.denominator != 8 ||
			   playing && clock.project_frame != frame ||
			   clock.flags & 4 != 0 ||
			   abs(clock.beat - f64(clock.project_frame) * clock.tempo / (60 * rate)) >
				   1e-9 {return 1}
		} else if delayed {
			if clock.numerator != 4 ||
			   clock.denominator != 4 ||
			   playing ||
			   clock.flags & 4 != 0 ||
			   clock.project_frame != 0 ||
			   clock.beat != 0 {return 1}
		} else if clock.tempo == 66.1 {
			cycle := clock.flags & 4 != 0
			if clock.numerator != 7 ||
			   clock.denominator != 8 ||
			   cycle != (clock.flags & (1 << 12) != 0) ||
			   !fixture.motion(
					   frame,
					   clock.project_frame,
					   int(data.frames),
					   clock.beat,
					   clock.bar,
					   clock.cycle_start,
					   clock.cycle_end,
					   playing,
					   cycle,
				   ) {return 1}
		}
	} else if !playing ||
	   clock.numerator != (7 if probe else 4) ||
	   clock.denominator != (8 if probe else 4) {return 1}
	bar := 3.5 if probe else 4.0
	origin: i64
	beat := 0.0
	if mode == v.REALTIME {
		if frame == 0 {live_origin = clock.project_frame}
		origin = live_origin
		beat = f64(origin) * clock.tempo / (60 * rate)
	} else if from_track {
		if clock.tempo != 100 {return 1}
	} else if dense {
		origin, beat = 1, 1.0 / 960
	} else if fractional {
		if clock.tempo != 66.1 {return 1}
		origin = 1824 * 30
	} else if probe {
		// Score starts two and a half quarters into the sixth 7/8 bar.
		if clock.tempo != 120 {return 1}
		origin = i64(10 * rate)
		beat = 20
	} else if clock.tempo == 106 && clock.project_frame != frame {
		// Integration score starts at bar six of a 106 BPM song.
		origin = i64(20 * 60 * rate / 106 + 0.5)
		beat = 20
	}
	if fractional {
		beat = f64(origin + frame) / 28800
	} else {
		beat += f64(frame) * clock.tempo / (60 * rate)
	}
	if mapped {
		beat = clock.beat
	} else if armed {
		beat = f64(clock.project_frame) * clock.tempo / (60 * rate)
	} else if clock.project_frame != origin + frame ||
	   abs(clock.beat - beat) > 1e-9 ||
	   clock.bar != f64(i64(beat / bar)) * bar {return 1}
	changes := data.params_in
	if changes == nil {return 1}
	cv := (^v.Changes_VTable)(changes.table)
	variable: ^v.Queue
	if cv.count(changes) > 0 {
		if (mode == v.OFFLINE && frame != 0) || cv.count(changes) != 1 {return 1}
		queue := cv.get(changes, 0)
		if queue == nil {return 1}
		qv := (^v.Queue_VTable)(queue.table)
		value: f64
		offset: i32
		if qv.id(queue) != param_id() ||
		   qv.count(queue) < 1 ||
		   qv.get(queue, 0, &offset, &value) != 0 {return 1}
		if mode == v.REALTIME && tone {
			variable = queue
		} else {
			if qv.count(queue) != 1 || offset != 0 {return 1}
			gain = f32(value)
		}
		// Deliberately reject this valid live change for the host diagnostic test.
		if mode == v.REALTIME && !tone && gain == 0.3125 {return 1}
	}
	out := data.output[0].buffers
	if tone {
		list := data.events_in
		if list == nil || data.inputs != 0 {return 1}
		ev := (^v.Event_List_VTable)(list.table)
		count := ev.count(list)
		at: i32
		for index in i32(0) ..< count {
			event: v.Event
			if ev.get(list, index, &event) != 0 ||
			   event.offset < at ||
			   event.offset >= data.frames {return 1}
			expected := beat
			if playing {
				if mapped && clock.tempo == 128 {
					// All events in the fractional pickup score are on ticks.
					f := clock.project_frame + i64(event.offset)
					expected = f64((16 * f + 7) / 375) / 960
				} else {
					expected += f64(event.offset) * clock.tempo / (60 * rate)
				}
			}
			if abs(event.beat - expected) > 1e-9 {return 1}
			for at < event.offset {
				out[0][at] = velocity
				at += 1
			}
			if event.flags & 1 != u16(mode == v.REALTIME && !scheduled) {return 1}
			id := event.data.on.id if event.kind == 0 else event.data.off.id
			if id < 0 || id >= len(gates.levels) || event.kind > 1 {return 1}
			// Test-only latches remembered by the live instance, never by host controls.
			if event.kind == 0 && event.data.on.pitch == 113 {soft = true}
			if event.kind == 0 && event.data.on.pitch == 114 {refuse_save = true}
			level := event.data.on.velocity if event.kind == 0 else 0
			if event.data.on.channel == 15 && event.data.on.pitch == 116 {level *= 0.5}
			fixture.set_gate(&gates, int(id), level)
			velocity = f32(gates.sum)
			if soft {velocity *= 0.5}
		}
		for at < data.frames {
			out[0][at] = velocity
			at += 1
		}
		// Apply the mapped Level points at their sample offsets. A second
		// point at the same offset would invalidate the parameter queue.
		next := i32(0)
		if variable != nil {
			qv := (^v.Queue_VTable)(variable.table)
			for i in i32(0) ..< qv.count(variable) {
				offset: i32
				value: f64
				if qv.get(variable, i, &offset, &value) != 0 ||
				   offset < next ||
				   offset >= data.frames {return 1}
				for j in next ..< offset {out[0][j] *= gain}
				gain = f32(value)
				out[0][offset] *= gain
				next = offset + 1
			}
		}
		for j in next ..< data.frames {out[0][j] *= gain}
		for j in i32(0) ..< data.frames {out[1][j] = -0.5 * out[0][j]}
	} else {
		if data.inputs != 1 {return 1}
		for i in i32(0) ..< data.frames {
			for ch in 0 ..< 2 {out[ch][i] = data.input[0].buffers[ch][i] * gain}
		}
	}
	if scheduled && delayed && !playing && clock.project_frame == frame {
		for i in 0 ..< min(int(data.frames), 3) {out[0][i] = 0.0625; out[1][i] = -0.03125}
	}
	changed := fixture.timing_process(&timing, out[0], out[1], int(data.frames))
	if (changed || ((delayed || from_track) && mode == v.REALTIME && frame == 0)) &&
	   handler != nil {
		h := (^^v.Handler_VTable)(handler)^
		_ = h.restart(handler, 1 << 3)
	}
	if nonfinite && frame > 0 {out[0][0] = transmute(f32)u32(0x7fc00000)}
	frame += i64(data.frames)
	return 0
}


// Verify IBStream at the ABI boundary including reference counting,
// random-access writes and a separate, rewound stream for the controller.
save_component :: proc "c" (self: ^v.Component, stream: ^v.Stream) -> i32 {
	if view_open {
		if run_loop != nil && (!fd_done || !timer_done) {return 1}
		fixture.window_save(seed)
	}
	if !initialized || active || processing || refuse_save {return 1}
	table := (^v.Stream_VTable)(stream.table)
	out: rawptr
	if table.query(stream, &v.IID_STREAM, &out) != 0 ||
	   out != stream ||
	   table.release(out) != 1 {return 1}
	pos: i64
	level := gain
	tag := [4]byte{'V', 'S', 'T', '1'}
	if soft {tag[3] = '2'}
	if table.seek(stream, 4, 0, nil) != 0 ||
	   table.write(stream, &level, 4, nil) != 0 ||
	   table.tell(stream, &pos) != 0 ||
	   pos != 8 ||
	   table.seek(stream, -8, 2, &pos) != 0 ||
	   pos != 0 ||
	   table.write(stream, &tag, 4, nil) != 0 {return 1}
	return 0
}

read_component :: proc "c" (stream: ^v.Stream) -> bool {
	table := (^v.Stream_VTable)(stream.table)
	tag: [4]byte
	level: [2]f32
	actual: i32
	if table.read(stream, &tag, 4, nil) != 0 ||
	   (tag != ([4]byte{'V', 'S', 'T', '1'}) && tag != ([4]byte{'V', 'S', 'T', '2'})) ||
	   table.read(stream, &level, 8, &actual) != 0 ||
	   actual != 4 ||
	   !(level[0] >= 0 && level[0] <= 1) {return false}
	soft = tag[3] == '2'
	gain = level[0]
	return true
}

restore_component :: proc "c" (self: ^v.Component, stream: ^v.Stream) -> i32 {
	if active || restore_stage != 0 || !read_component(stream) {return 1}
	restore_stage = 1
	return 0
}

sync_controller :: proc "c" (self: ^v.Controller, stream: ^v.Stream) -> i32 {
	if restore_stage > 1 || !read_component(stream) {return 1}
	controller_synced = true
	if restore_stage == 1 {restore_stage = 2}
	return 0
}

save_controller :: proc "c" (self: ^v.Controller, stream: ^v.Stream) -> i32 {
	table := (^v.Stream_VTable)(stream.table)
	tag := [4]byte{'C', 'T', 'R', '1'}
	return table.write(stream, &tag, 4, nil)
}

restore_controller :: proc "c" (self: ^v.Controller, stream: ^v.Stream) -> i32 {
	table := (^v.Stream_VTable)(stream.table)
	tag: [4]byte
	if restore_stage != 2 ||
	   table.read(stream, &tag, 4, nil) != 0 ||
	   tag != ([4]byte{'C', 'T', 'R', '1'}) {return 1}
	restore_stage = 3
	return 0
}
