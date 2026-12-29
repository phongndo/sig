package pluginhost

import clap "../claphost"
import "../model"
import vst "../vst3host"
import "core:math"

MAX_LIVE_SETTINGS :: vst.MAX_LIVE_SETTINGS

// A final, explicit save on the instrument's owning thread. Do not process
// an extra block to apply edits. The snapshot queues them for sample zero.
save_live :: proc(inst: ^Instance, edits: []Setting, output: string) -> string {
	if inst == nil || !inst.live || inst.max_frames == 0 || inst.next_frame < 0 {
		return "No running instrument to save"
	}
	inst.max_frames = 0
	if p := inst.vst_instance; p != nil {
		if vst.reopen_requested(p) {return live_error_message(.VST3_Restart)}
		if !vst.deactivate(p) {return "Cannot deactivate VST3 instrument for saving"}
		if vst.reopen_requested(p) {return live_error_message(.VST3_Restart)}
	} else {
		p := inst.clap_instance
		if clap.requires_reopen(
			clap.take_host_requests(p),
		) {return live_error_message(.CLAP_Restart)}
		if clap.stop_processing(p) != .None || clap.deactivate(p) != .None {
			return "Cannot deactivate CLAP instrument for saving"
		}
		if clap.requires_reopen(
			clap.take_host_requests(p),
		) {return live_error_message(.CLAP_Restart)}
	}
	_, why := save_state(inst, edits, output)
	return why
}

// The isolated worker owns the instance and reads this only after a failed
// block. Avoid formatting, logging or touching shared memory in the host.
Live_Error :: enum {
	None,
	Bad_Block,
	Bad_Events,
	Bad_Parameter,
	CLAP_Restart,
	CLAP_Parameters,
	CLAP_Service,
	CLAP_Process,
	VST3_Restart,
	VST3_Process,
	Non_Finite,
}

live_error_message :: proc(err: Live_Error) -> string {
	switch err {
	case .None:
		return ""
	case .Bad_Block:
		return "Invalid live audio buffers or timing"
	case .Bad_Events:
		return "Invalid live instrument events"
	case .Bad_Parameter:
		return "Invalid live parameter change. Reopen the plug-in to refresh controls."
	case .CLAP_Restart:
		return "CLAP plug-in requested a restart. Reopen the plug-in."
	case .CLAP_Parameters:
		return "CLAP parameter definitions changed. Reopen the plug-in."
	case .CLAP_Service:
		return "Cannot service the live CLAP plug-in"
	case .CLAP_Process:
		return "CLAP plug-in failed to process live audio"
	case .VST3_Restart:
		return "VST3 configuration changed. Reopen the plug-in."
	case .VST3_Process:
		return "VST3 plug-in failed to process live audio"
	case .Non_Finite:
		return "Stopped the live instrument after invalid audio (NaN or infinity)."
	}
	unreachable()
}

// Open with live = true. Setup, sequential blocks and close all belong to
// the isolated host's main thread. No instance crosses into Sig's mixer.
prepare_live :: proc(inst: ^Instance, rate, max_frames: int, settings: []Setting) -> string {
	if inst == nil ||
	   !inst.live ||
	   inst.rate != 0 ||
	   rate < 8000 ||
	   rate > 192000 ||
	   max_frames < 1 ||
	   max_frames > int(clap.MAX_BLOCK_FRAMES) {
		return "invalid live plug-in setup"
	}
	if why := prepare_native(inst, rate, max_frames, settings); why != "" {return why}
	inst.rate, inst.max_frames, inst.next_frame = rate, max_frames, -1
	inst.controls = make(map[u32]^Parameter, len(inst.info.parameters))
	for &p in inst.info.parameters {if p.writable {inst.controls[p.id] = &p}}
	return ""
}

@(private)
finite_audio :: proc(buffers: [2][]f32) -> bool {
	for channel in buffers {
		for sample in channel {
			if math.is_nan(sample) || math.is_inf(sample) {return false}
		}
	}
	return true
}

@(private)
valid_buffers :: proc(input, output: [2][]f32, has_input: bool) -> bool {
	n := len(output[0])
	if len(output[1]) != n || clap.slices_overlap(output[0], output[1]) {return false}
	if !has_input {return len(input[0]) == 0 && len(input[1]) == 0}
	for channel in input {
		if len(channel) != n ||
		   clap.slices_overlap(channel, output[0]) ||
		   clap.slices_overlap(channel, output[1]) {return false}
	}
	return !clap.slices_overlap(input[0], input[1]) && finite_audio(input)
}

@(private)
reject_live :: proc(inst: ^Instance, reason: Live_Error) -> bool {
	inst.live_error = reason
	return false
}

// One contiguous project span. The worker splits at loop and EOF
// boundaries. A nil clock retains the standalone running 4/4 stream.
Song_Time :: struct {
	frame:   int,
	meter:   [2]int,
	playing: bool,
	cycle:   [2]int,
}

valid_song_time :: proc(song: Song_Time) -> bool {
	if !model.valid_meter({song.meter[0], song.meter[1]}) ||
	   song.frame < 0 ||
	   song.frame > 1 << 40 {return false}
	return(
		song.cycle == {} ||
		(song.playing &&
				song.cycle[0] >= 0 &&
				song.cycle[0] <= song.frame &&
				song.frame < song.cycle[1] &&
				song.cycle[1] <= 1 << 40) \
	)
}

// The first frame can be nonzero. Each subsequent block starts where the
// previous one ended. Changes precede all notes at offset zero. A native
// failure or a reconfiguration request ends the stream until reopened.
process_live :: proc(
	inst: ^Instance,
	input, output: [2][]f32,
	events: []Event,
	settings: []Setting,
	frame: int,
	tempo: f64,
) -> bool {
	return process_live_at(inst, input, output, events, settings, frame, {tempo = tempo})
}

// One span of an explicitly armed instrument. Publication happens only
// after timing is known. Never retry a performed note, gesture or edit.
process_instrument :: proc(
	inst: ^Instance,
	input, output: [2][]f32,
	events: []Event,
	settings: []Setting,
	frame: int,
	tempo: f64,
	song: Song_Time,
	timeline: Song_Clock = {},
	grid: Song_Meter = {},
) -> string {
	clock := song
	origin := Position {
		tempo    = tempo,
		timeline = timeline,
		grid     = grid,
	}
	if !process_live_at(inst, input, output, events, settings, frame, origin, &clock) {
		return "Invalid instrument" if inst == nil else live_error_message(inst.live_error)
	}
	if p := inst.vst_instance; p != nil && vst.reopen_requested(p) {
		// A latency-only notification on the initial silent span may
		// require reactivation. Restore prepared parameter queues once.
		if frame != 0 || len(events) + len(settings) != 0 {
			return live_error_message(.VST3_Restart)
		}
		for channel in 0 ..< 2 {
			for value in input[channel] {if value != 0 {return live_error_message(.VST3_Restart)}}
			for value in output[channel] {if value != 0 {return live_error_message(.VST3_Restart)}}
		}
		delay, tail := vst.timing(p)
		if delay > inst.rate * 10 {return "Instrument delay exceeds ten seconds"}
		if !vst.restart_latency(p) {return live_error_message(.VST3_Restart)}
		inst.next_frame = 0
		if !process_live_at(inst, input, output, nil, nil, 0, origin, &clock) {
			return live_error_message(inst.live_error)
		}
		if !vst.confirm_latency(p, delay, tail) {return live_error_message(.VST3_Restart)}
	}
	latency, _ := processor_timing(inst)
	if latency > inst.rate * 10 {return "Instrument delay exceeds ten seconds"}
	if frame != 0 &&
	   latency != inst.latency {return "Instrument latency changed. Reopen the instrument."}
	inst.latency = latency
	return ""
}

@(private)
process_live_at :: proc(
	inst: ^Instance,
	input, output: [2][]f32,
	events: []Event,
	settings: []Setting,
	frame: int,
	clock: Position,
	song: ^Song_Time = nil,
) -> bool {
	n := len(output[0])
	if inst == nil {return false}
	// Keep the first fatal reason until close. A rejected packet can be
	// corrected and resubmitted at the same frame.
	if inst.live && inst.rate != 0 && inst.max_frames == 0 {return false}
	if !inst.live ||
	   n < 1 ||
	   n > inst.max_frames ||
	   frame < 0 ||
	   (inst.next_frame >= 0 && frame != inst.next_frame) ||
	   !(clock.tempo >= 20 && clock.tempo <= 400) ||
	   !valid_buffers(input, output, inst.info.has_audio_input) {
		return reject_live(inst, .Bad_Block)
	}
	origin := clock
	origin.rate = f64(inst.rate)
	if song != nil &&
	   (!valid_song_time(song^) || song.cycle[1] != 0 && song.frame + n > song.cycle[1]) {
		return reject_live(inst, .Bad_Block)
	}
	offset := frame
	mapped := len(origin.timeline.points) > 0 || len(origin.grid.points) > 0
	if song != nil && mapped {
		offset = song.frame
	}
	pos := at_frame(origin, offset)
	if song != nil {
		pos.continuous = i64(frame)
		pos.frame = i64(song.frame)
		if !mapped {pos.beat = beat_at(pos, song.frame)}
		if len(origin.grid.points) == 0 {pos.meter = {song.meter[0], song.meter[1]}}
		pos.paused = !song.playing
		pos.cycle = song.cycle
	}
	// CLAP timestamps are signed 33.31 fixed point. Bound seconds as well
	// as beats before rounding, including when a worker gets a bad frame.
	bar_length := f64(pos.meter.numerator * 4) / f64(pos.meter.denominator)
	if pos.beat >= 1 << 32 ||
	   pos.beat >= (1 << 31) * bar_length ||
	   f64(frame) / pos.rate >= 1 << 32 {
		return reject_live(inst, .Bad_Block)
	}
	if len(settings) > MAX_LIVE_SETTINGS {return reject_live(inst, .Bad_Parameter)}
	ids := MAX_NOTES if clock.scheduled else MAX_LIVE_NOTE_IDS
	if !valid_events(events, n, len(settings), ids) ||
	   (len(events) != 0 && !inst.info.has_note_input) {
		return reject_live(inst, .Bad_Events)
	}
	for s, i in settings {
		p := inst.controls[s.id]
		if p == nil || !(s.value >= p.min && s.value <= p.max) || !valid_step(p^, s.value) {
			return reject_live(inst, .Bad_Parameter)
		}
		for prev in settings[:i] {if prev.id == s.id {return reject_live(inst, .Bad_Parameter)}}
	}
	inst.live_error = .None
	for channel in output {for &x in channel {x = 0}}
	if process(inst, input, output, events, pos, settings) {
		if finite_audio(output) {
			inst.next_frame = frame + n
			return true
		}
		inst.live_error = .Non_Finite
	}
	for channel in output {for &x in channel {x = 0}}
	inst.max_frames = 0
	return false
}
