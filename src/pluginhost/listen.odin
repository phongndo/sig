package pluginhost

import "../audio"
import "../model"
import vst "../vst3host"

// The isolated listener owns both mixer cursors. Their immutable source
// data and all native buffers live until the caller closes the instance.
Listener :: struct {
	frames:                int,
	source:                ^audio.Track_Stream,
	mix:                   ^audio.Track_Mix,
	inst:                  ^Instance,
	clock:                 Position,
	timing:                Report,
	pos:                   int,
	input, effect, master: [2][BLOCK_FRAMES]f32,
	delay:                 [][2]f32,
	at:                    int,
	amount, target, step:  f64,
	ramp:                  int,
}

// Finish project and routing checks before opening any native module.
plan_listener :: proc(
	project: ^model.Project,
	root, track: string,
	rate: int,
) -> (
	^Listener,
	string,
) {
	source, why := audio.open_track_stream(project, root, track, rate, true)
	if why != "" {return nil, why}
	s := new(Listener)
	s.source = source
	s.clock = track_position(project, rate)
	return s, ""
}

// Prepare with a real block so delayed effects can discover their latency.
// Retain both sides of this first block for the first call to listen_block.
prepare_listener :: proc(
	s: ^Listener,
	inst: ^Instance,
	block: int,
	initial: []Setting,
	wet: u32,
) -> string {
	if s == nil ||
	   s.source == nil ||
	   s.inst != nil ||
	   inst == nil ||
	   block < 1 ||
	   block > BLOCK_FRAMES ||
	   wet > 1000 {return "invalid listening setup"}
	if !inst.info.has_audio_input {return "plug-in has no stereo audio input"}
	source := s.source
	rate := source.plan.rate
	if why := prepare_live(inst, rate, block, initial); why != "" {return why}
	if inst.latency > 10 * rate {return "plug-in latency exceeds 10 seconds"}
	s.inst = inst
	s.timing = {
		sample_rate  = rate,
		input_frames = source.frames,
	}
	s.amount = f64(wet) / 1000
	s.target = s.amount
	if why := listen_effect(s, min(source.frames, block), nil); why != "" {return why}
	mix, why := audio.open_track_mix(source, s.timing.tail_frames)
	if why != "" {return why}
	s.mix, s.frames = mix, mix.frames
	if inst.latency > 0 {s.delay = make([][2]f32, inst.latency)}
	return ""
}

@(private)
listen_effect :: proc(s: ^Listener, n: int, settings: []Setting) -> string {
	input := [2][]f32{s.input[0][:n], s.input[1][:n]}
	output := [2][]f32{s.effect[0][:n], s.effect[1][:n]}
	if !audio.read_track_stream(s.source, input) {return "track produced non-finite samples"}
	// Reuse the master scratch as a pristine dry copy. An external effect
	// can modify its own buffers, including in bypass.
	for ch in 0 ..< 2 {copy(s.master[ch][:n], input[ch])}
	inst := s.inst
	if !process_live_at(inst, input, output, nil, settings, s.pos, s.clock) {
		return live_error_message(inst.live_error)
	}
	if p := inst.vst_instance; p != nil && vst.reopen_requested(p) {
		// Before the first output block, a latency notification permits one
		// reactivation. Never replay delivered material or advance the track
		// reader twice. Other structural changes end this pass.
		if s.pos != 0 {return live_error_message(.VST3_Restart)}
		latency, tail := vst.timing(p)
		if !vst.restart_latency(p) {return live_error_message(.VST3_Restart)}
		for ch in 0 ..< 2 {copy(input[ch], s.master[ch][:n])}
		inst.next_frame = 0
		if !process_live_at(inst, input, output, nil, nil, 0, s.clock) {
			return live_error_message(inst.live_error)
		}
		if !vst.confirm_latency(p, latency, tail) {return live_error_message(.VST3_Restart)}
	}
	return check_timing(s.inst, &s.timing, s.pos == 0)
}

// Delay dry by exactly the native latency, even when it exceeds a block.
// Keep the effect running in bypass. A linear 5 ms crossfade preserves
// unity for identical signals and can reverse without a discontinuity.
@(private)
listen_blend :: proc(s: ^Listener, n: int, wet: u32) {
	target := f64(wet) / 1000
	if target != s.target {
		s.target = target
		s.ramp = s.inst.rate * 5 / 1000
		s.step = (target - s.amount) / f64(s.ramp)
	}
	for i in 0 ..< n {
		dry := [2]f32{s.master[0][i], s.master[1][i]}
		if len(s.delay) != 0 {
			dry, s.delay[s.at] = s.delay[s.at], dry
			s.at += 1
			if s.at == len(s.delay) {s.at = 0}
		}
		if s.pos + i < s.inst.latency {continue}
		if s.ramp > 0 {
			s.amount += s.step
			s.ramp -= 1
			if s.ramp == 0 {s.amount = s.target}
		}
		if s.amount == 1 {continue}
		for v, ch in dry {
			s.effect[ch][i] = f32(f64(v) + s.amount * (f64(s.effect[ch][i]) - f64(v)))
		}
	}
}

// Advance one bounded block. Returned stereo frames are valid until the
// next call. Initial blocks may return zero frames during compensation.
// Stop after receiving exactly s.frames. No allocations or waits here.
listen_block :: proc(s: ^Listener, settings: []Setting, wet: u32) -> ([2][]f32, string) {
	if s == nil || s.mix == nil || wet > 1000 {return {}, "invalid listening controls"}
	frame := s.pos - s.inst.latency
	n := s.inst.max_frames
	if frame < s.timing.rendered_frames {
		if s.pos == 0 {
			if len(settings) != 0 {return {}, "first block already prepared"}
			n = min(n, s.source.frames)
		} else {
			n = min(n, s.timing.rendered_frames - frame)
			if why := listen_effect(s, n, settings); why != "" {return {}, why}
		}
		listen_blend(s, n, wet)
	} else {
		n = min(n, s.mix.frames + s.mix.latency - frame)
		if n <= 0 {return {}, "listening pass finished"}
		for ch in 0 ..< 2 {for &x in s.effect[ch][:n] {x = 0}}
	}
	s.pos += n
	return mix_aligned(s.mix, {s.effect[0][:n], s.effect[1][:n]}, &s.master, frame)
}
