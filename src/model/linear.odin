package model

// Per-occurrence source interval, independent of the shared pattern. The
// anchor remains unchanged across cuts, even between musical ticks. Fades
// also keep their original endpoints when a cut passes through a ramp.
Audio_Clip :: struct {
	id, sample:                string,
	rate, frames:              int,
	origin_tick, origin_frame: int,
	start_frame, end_frame:    int,
	fade_in, fade_out:         int,
	fade_start, fade_end:      int,
}

audio_clip :: proc(p: ^Project, id: string) -> (Audio_Clip, bool) {
	// The sparse array stays sorted, so drawing every clip does not
	// scan the arrangement once per visible waveform.
	lo, hi := 0, len(p.audio_clips)
	for lo < hi {
		mid := (lo + hi) / 2
		a := p.audio_clips[mid]
		if a.id == id {return a, true}
		if a.id < id {lo = mid + 1} else {hi = mid}
	}
	return {}, false
}

@(private)
single_shot :: proc(p: Pattern) -> bool {
	if len(p.notes) != 1 {return false}
	n := p.notes[0]
	return n.tick == 0 && n.duration == 0 && n.key == 60
}

initial_audio_clip :: proc(
	c: Clip,
	pattern: Pattern,
	tempo_milli, rate, frames: int,
) -> (
	Audio_Clip,
	bool,
) {
	if !single_shot(pattern) || pattern.length != tick_at_frame(frames, tempo_milli, rate) {
		return {}, false
	}
	a := Audio_Clip {
		id          = c.id,
		sample      = pattern.notes[0].sample,
		rate        = rate,
		frames      = frames,
		origin_tick = c.tick,
		end_frame   = frames,
		fade_end    = frames,
	}
	return a, valid_audio_clip(a, c, pattern, tempo_milli)
}

source_at_tick :: proc "contextless" (a: Audio_Clip, tempo_milli, tick: int) -> int {
	return(
		a.origin_frame +
		frame(tick, tempo_milli, a.rate) -
		frame(a.origin_tick, tempo_milli, a.rate) \
	)
}

tick_at_source :: proc "contextless" (a: Audio_Clip, tempo_milli, source_frame: int) -> int {
	at := frame(a.origin_tick, tempo_milli, a.rate) + source_frame - a.origin_frame
	return tick_at_frame(at, tempo_milli, a.rate)
}

clip_length :: proc(p: ^Project, c: Clip, pattern_length: int) -> int {
	if a, ok := audio_clip(p, c.id); ok {
		return max(1, tick_at_source(a, p.tempo_milli, a.end_frame) - c.tick)
	}
	return pattern_length
}

// One asset can use up to 256 MiB of stereo f32, including the sentinel.
MAX_AUDIO_FRAMES :: (32 << 20) - 1

// A repeated window can start after its shared time anchor. Bound the
// distance so even (end_frame - origin_frame) in signed 32.32, plus one
// maximum resampler step (192 kHz to 8 kHz), fits in a signed 64-bit int.
MAX_AUDIO_PREROLL :: 1 << 30
#assert((MAX_AUDIO_PREROLL + MAX_AUDIO_FRAMES + 24) << 32 <= max(int))

valid_audio_clip :: proc(a: Audio_Clip, c: Clip, pattern: Pattern, tempo_milli: int) -> bool {
	if a.id != c.id ||
	   !single_shot(pattern) ||
	   pattern.notes[0].sample != a.sample ||
	   a.frames < 1 ||
	   a.frames > MAX_AUDIO_FRAMES ||
	   a.origin_frame < -MAX_AUDIO_PREROLL ||
	   a.origin_frame >= a.frames ||
	   a.start_frame < 0 ||
	   a.end_frame <= a.start_frame ||
	   a.end_frame > a.frames ||
	   a.fade_start < 0 ||
	   a.fade_start > a.start_frame ||
	   a.fade_end < a.end_frame ||
	   a.fade_end > a.frames ||
	   a.fade_in < 0 ||
	   a.fade_out < 0 ||
	   a.fade_in > a.fade_end - a.fade_start - a.fade_out ||
	   frame(a.origin_tick, tempo_milli, a.rate) < 0 {
		return false
	}
	return(
		c.tick >= 0 &&
		c.tick < MAX_TICK &&
		c.tick == tick_at_source(a, tempo_milli, a.start_frame) &&
		a.end_frame <= source_at_tick(a, tempo_milli, MAX_TICK) \
	)
}
