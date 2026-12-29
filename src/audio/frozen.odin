package audio

import "../model"
import "core:fmt"

// The MIDI source remains silent in the ordinary pattern scheduler.
// Add the verified, latency-trimmed print once per destination lane. It
// participates in voice limits, seeking, automation and routing exactly
// like a unity-pitch sample. Its release extends plan.frames beyond the loop.
@(private)
frozen_events :: proc(
	p: ^model.Project,
	root: string,
	rate: int,
	audible: []bool,
	mask: ^Listen_Mask,
	routed, allow_stale: bool,
	budget: ^int,
	lease: ^Asset_Lease,
	dst: []Event,
) -> (
	int,
	string,
) {
	loaded: [model.MAX_FREEZES]Sample
	count := 0
	for &f, i in p.freezes {
		if f.bypassed {continue}
		row := model.index(p.tracks, f.track)
		sample := model.index(p.samples, f.sample)
		if !audible[row] || !lane_enabled(mask, row, sample) {continue}
		if !model.freeze_current(p, &f) {
			if allow_stale || model.freeze_presence(p, &f) == .Muted {continue}
			return 0, fmt.aprintf(
				"Frozen lane %s/%s is stale. Reprint, bypass or thaw it.",
				f.track,
				f.sample,
			)
		}
		if count == len(dst) {return 0, "arrangement exceeds 262144 scheduled notes"}

		// Charge identical prints just once, including uncached export.
		for j in 0 ..< i {
			if loaded[j].frames != nil && p.freezes[j].wav_sha256 == f.wav_sha256 {
				loaded[i] = loaded[j]
				break
			}
		}
		if loaded[i].frames == nil {
			leaf := freeze_leaf(&f)
			data, why := load_wave(root, leaf, budget, lease, nil, 0, &f)
			if why != "" {
				return 0, fmt.aprintf(
					"Frozen lane %s/%s: assets/%s: %s. Reprint, bypass or thaw it.",
					f.track,
					f.sample,
					leaf,
					why,
				)
			}
			loaded[i] = data
		}
		t := &p.tracks[row]
		gain := [2]f32{1, 1} if routed else balance(t.gain_db, t.pan)
		event := one_shot(loaded[i], 60, rate, 0, gain)
		event.track, event.velocity = row, 1
		dst[count] = event
		count += 1
	}
	return count, ""
}
