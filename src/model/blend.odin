package model

// A blend belongs to a pair of unlinked recording windows. Either clip
// can still be muted and each follows its own track through the mixer.
Blend :: struct {
	from, to:                           string,
	start_tick, end_tick, milliseconds: int,
}

MAX_BLENDS :: MAX_CLIPS / 2

// Leave at least 2 ms beyond the two ramps. Source ticks round on
// separate clocks, by up to one source frame each. Quantizing the
// resampler step to 32.32 adds at most 0.39 ms at the most distant
// allowed anchor (8 kHz into 192 kHz). The compiler checks the actual
// shared output interval as well.
valid_blend_time :: proc "contextless" (b: Blend, tempo_milli: $T) -> bool {
	if b.start_tick < 0 ||
	   b.end_tick > MAX_TICK ||
	   b.end_tick <= b.start_tick ||
	   b.milliseconds < 1 ||
	   b.milliseconds > 100 {return false}
	c := as_clock(tempo_milli)
	if !valid_tempo(c.base_milli) {return false}
	ms := 2 * b.milliseconds + 2
	if len(c.points) != 0 {
		span := elapsed_at(c, b.end_tick) - elapsed_at(c, b.start_tick)
		// Subtraction can lose one unit to ceiling the starting interval.
		return (span + 1) * 1000 >= i128(ms) * Q64
	}
	return (b.end_tick - b.start_tick) * 60_000_000 >= ms * c.base_milli * PPQ
}

validate_blends :: proc(p: ^Project) -> string {
	if len(p.blends) == 0 {return ""}
	if len(p.blends) > MAX_BLENDS ||
	   len(p.clips) > MAX_CLIPS ||
	   len(p.audio_clips) > len(p.clips) {
		return "too many recording blends"
	}
	rows := make(map[string]int, len(p.clips))
	for &c, i in p.clips {rows[c.id] = i}
	assigned: [MAX_CLIPS]bool
	for b in p.blends {
		if !valid_blend_time(
			b,
			clock(p),
		) {return "take blend needs two 1..100 ms fades and 2 ms of extra audio"}
		from_track: string
		for id, i in ([2]string{b.from, b.to}) {
			row, exists := rows[id]
			a, ok := audio_clip(p, id)
			if !exists ||
			   !ok ||
			   !valid_id(id) {return "missing take in blend, choose a hard cut first"}
			if assigned[row] {return "a take clip can belong to only one blend"}
			assigned[row] = true
			if i == 0 {from_track = p.clips[row].track} else if from_track == p.clips[row].track {
				return "blended takes require different tracks"
			}
			if source_at_tick(a, clock(p), b.start_tick) != a.start_frame ||
			   source_at_tick(a, clock(p), b.end_tick) != a.end_frame {
				return "take blend no longer matches its cuts, choose a hard cut first"
			}
		}
	}
	return ""
}

blend_index :: proc(p: ^Project, id: string) -> int {
	for &b, i in p.blends {if b.from == id || b.to == id {return i}}
	return -1
}
