package pluginhost

import clap "../claphost"
import vst "../vst3host"
import "core:math"

MAX_LIVE_SETTINGS :: vst.MAX_LIVE_SETTINGS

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
	n := len(output[0])
	if inst == nil ||
	   !inst.live ||
	   n < 1 ||
	   n > inst.max_frames ||
	   len(settings) > MAX_LIVE_SETTINGS ||
	   !valid_events(events, n, len(settings)) ||
	   (len(events) != 0 && !inst.info.has_note_input) ||
	   frame < 0 ||
	   (inst.next_frame >= 0 && frame != inst.next_frame) ||
	   !(tempo >= 20 && tempo <= 400) ||
	   !valid_buffers(input, output, inst.info.has_audio_input) {
		return false
	}
	for s, i in settings {
		p := inst.controls[s.id]
		if p == nil || !(s.value >= p.min && s.value <= p.max) || !valid_step(p^, s.value) {
			return false
		}
		for prev in settings[:i] {if prev.id == s.id {return false}}
	}
	pos := at_frame({rate = f64(inst.rate), tempo = tempo}, frame)
	// CLAP timestamps are signed 33.31 fixed point. Bound seconds as well
	// as beats before rounding, including when a worker gets a bad frame.
	if pos.beat >= 1 << 32 || f64(frame) / pos.rate >= 1 << 32 {return false}
	for channel in output {for &x in channel {x = 0}}
	if process(inst, input, output, events, pos, settings) && finite_audio(output) {
		inst.next_frame = frame + n
		return true
	}
	for channel in output {for &x in channel {x = 0}}
	inst.max_frames = 0
	return false
}
