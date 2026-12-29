package pluginhost

import "../audio"
import "../model"
import vst "../vst3host"

// The isolated listener owns both mixer cursors. Their immutable source
// data and all native buffers live until the caller closes the instance.
Listener :: struct {
	frames:                int,
	source:                ^audio.Track_Stream,
	score:                 ^Rehearsal,
	first:                 int,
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
	preinsert := false,
) -> (
	^Listener,
	string,
) {
	source: ^audio.Track_Stream
	why: string
	if preinsert {
		source, why = audio.open_preinsert_stream(project, root, track, rate, in_mix = true)
	} else {
		source, why = audio.open_track_stream(project, root, track, rate, true)
	}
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
	   (s.source == nil && s.score == nil) ||
	   s.inst != nil ||
	   inst == nil ||
	   block < 1 ||
	   block > BLOCK_FRAMES ||
	   wet > 1000 {return "invalid listening setup"}
	rate, frames := 0, 0
	if q := s.score; q != nil {
		if why := check_rehearsal(q, inst); why != "" {return why}
		rate, frames = int(s.clock.rate), q.length
	} else {
		if !inst.info.has_audio_input {return "plug-in has no stereo audio input"}
		rate, frames = s.source.plan.rate, s.source.frames
	}
	if why := prepare_live(inst, rate, block, initial); why != "" {return why}
	if s.score != nil {
		if why := check_expression(s.score, inst); why != "" {return why}
	}
	if inst.latency > 10 * rate {return "plug-in latency exceeds 10 seconds"}
	s.inst = inst
	s.timing = {
		sample_rate  = rate,
		input_frames = frames,
	}
	s.amount = f64(wet) / 1000
	s.target = s.amount
	first, issue := listen_native(s, min(frames, block), nil)
	if issue != "" {return issue}
	s.first = first
	if s.score != nil && s.score.plan == nil {
		s.frames = s.timing.rendered_frames
		return ""
	}
	mix: ^audio.Track_Mix
	why: string
	if s.score != nil {
		mix, why = audio.open_instrument_mix(s.score.plan, s.timing.tail_frames)
	} else {
		mix, why = audio.open_track_mix(s.source, s.timing.tail_frames)
		if inst.latency > 0 {s.delay = make([][2]f32, inst.latency)}
	}
	if why != "" {return why}
	s.mix, s.frames = mix, mix.frames
	return ""
}

@(private)
listen_native :: proc(s: ^Listener, limit: int, settings: []Setting) -> (int, string) {
	n := limit
	if s.score == nil || s.pos < s.score.length {
		n = tempo_span(s.clock.timeline, s.pos, int(s.clock.rate), n, s.clock.grid)
	}
	inst := s.inst
	packet: []Event
	song: Song_Time
	clock: ^Song_Time
	if q := s.score; q != nil {
		n, packet = score_packet(q, s.pos, n)
		if s.pos >= q.length {
			song = {
				frame = q.length,
				meter = {s.clock.meter.numerator, s.clock.meter.denominator},
			}
			clock = &song
		}
	}
	input: [2][]f32
	if inst.info.has_audio_input {input = {s.input[0][:n], s.input[1][:n]}}
	output := [2][]f32{s.effect[0][:n], s.effect[1][:n]}
	// Preserve the dry tap across a possible activation retry. An
	// instrument adds to the track, so its dry contribution is silence.
	if s.score == nil {
		if !audio.read_track_stream(
			s.source,
			input,
		) {return 0, "track produced non-finite samples"}
		for ch in 0 ..< 2 {copy(s.master[ch][:n], input[ch])}
	} else {
		for ch in 0 ..< 2 {
			for &x in s.master[ch][:n] {x = 0}
			for &x in input[ch] {x = 0}
		}
	}
	if !process_live_at(inst, input, output, packet, settings, s.pos, s.clock, clock) {
		return 0, live_error_message(inst.live_error)
	}
	if p := inst.vst_instance; p != nil && vst.reopen_requested(p) {
		// One latency-only reactivation before any samples are published.
		// Retry the same deterministic packet without advancing the tap
		// or the schedule. Live keyboard input never enters this path.
		if s.pos != 0 {
			if why := check_timing(inst, &s.timing, false); why != "" {return 0, why}
			return 0, live_error_message(.VST3_Restart)
		}
		latency, tail := vst.timing(p)
		if latency > 10 * inst.rate {return 0, "plug-in latency exceeds 10 seconds"}
		if !vst.restart_latency(p) {return 0, live_error_message(.VST3_Restart)}
		for ch in 0 ..< 2 {copy(input[ch], s.master[ch][:n])}
		inst.next_frame = 0
		if !process_live_at(
			inst,
			input,
			output,
			packet,
			nil,
			0,
			s.clock,
			clock,
		) {return 0, live_error_message(inst.live_error)}
		if !vst.confirm_latency(p, latency, tail) {return 0, live_error_message(.VST3_Restart)}
	}
	if s.score != nil {
		for e in packet {
			if e.midi != 0 {observe_controller(&s.score.resets, e.midi)} else {
				s.score.held[e.note_id] = e.velocity > 0
			}
		}
	}
	return n, check_timing(inst, &s.timing, s.pos == 0)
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
	if s == nil || s.frames <= 0 || wet > 1000 {return {}, "invalid listening controls"}
	frame := s.pos - s.inst.latency
	n := s.inst.max_frames
	if frame < s.timing.rendered_frames {
		if s.pos == 0 {
			if len(settings) != 0 {return {}, "first block already prepared"}
			n = s.first
		} else {
			n = min(n, s.timing.rendered_frames - frame)
			why: string
			n, why = listen_native(s, n, settings)
			if why != "" {return {}, why}
		}
		listen_blend(s, n, wet)
	} else {
		if s.mix == nil {return {}, "listening pass finished"}
		n = min(n, s.mix.frames + s.mix.latency - frame)
		if n <= 0 {return {}, "listening pass finished"}
		for ch in 0 ..< 2 {for &x in s.effect[ch][:n] {x = 0}}
	}
	s.pos += n
	if s.mix == nil {
		skip := clamp(-frame, 0, n)
		return {s.effect[0][skip:n], s.effect[1][skip:n]}, ""
	}
	return mix_aligned(s.mix, {s.effect[0][:n], s.effect[1][:n]}, &s.master, frame)
}
