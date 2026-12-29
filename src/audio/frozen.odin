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
	bank: ^Print_Bank,
	dst: []Event,
) -> (
	int,
	string,
) {
	count := 0
	for &f in p.freezes {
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

		data, why := print_wave(bank, root, budget, lease, &f)
		if why != "" {
			return 0, fmt.aprintf(
				"Frozen lane %s/%s: assets/%s: %s. Reprint, bypass or thaw it.",
				f.track,
				f.sample,
				freeze_leaf(&f),
				why,
			)
		}
		t := &p.tracks[row]
		gain := [2]f32{1, 1} if routed else balance(t.gain_db, t.pan)
		event := one_shot(data, 60, rate, 0, gain)
		event.track, event.velocity = row, 1
		dst[count] = event
		count += 1
	}
	return count, ""
}
