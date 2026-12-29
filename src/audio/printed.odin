package audio

import "../files"
import "../model"
import "core:fmt"
import "core:mem"

Print_Status :: enum u8 {
	None,
	Active,
	Bypassed,
	Stale,
	Isolated,
	Missing,
	Muted,
}

@(private)
Print_Bank :: struct {
	waves: [model.MAX_FREEZES + model.MAX_PRINTS]struct {
		sha:  string,
		data: Sample,
	},
	count: int,
}

// Instrument lanes and channel effects use the same canonical WAV. A
// shared digest must incur the same charge in a cold render as in an
// editor with an asset cache. Validate lengths before looking up a hit.
@(private)
print_wave :: proc(
	bank: ^Print_Bank,
	root: string,
	budget: ^int,
	lease: ^Asset_Lease,
	f: ^model.Frozen_Lane,
) -> (
	Sample,
	string,
) {
	for &wave in bank.waves[:bank.count] {
		if wave.sha == f.wav_sha256 {return wave.data, ""}
	}
	data, why := load_wave(root, freeze_leaf(f), budget, lease, nil, 0, f)
	if why != "" {return {}, why}
	bank.waves[bank.count] = {f.wav_sha256, data}
	bank.count += 1
	return data, ""
}

@(private)
check_print :: proc(
	p: ^model.Project,
	dir: files.Directory,
	media: ^Media_Check,
	c: ^model.Channel_Print,
	row: int,
	mask: ^Listen_Mask,
) -> (
	Print_Status,
	string,
) {
	src, why := model.print_source(p, c.track, c.preset)
	if why != "" {return .Stale, why}
	defer delete(src.sha256)
	if mask != nil {
		// A nonlinear processor cannot be decomposed into isolated lanes.
		// Honor the monitor by playing only the requested original voices.
		for used, i in src.participants {
			if used && !lane_enabled(mask, row, i) {return .Isolated, ""}
		}
	}
	if c.source_sha256 != src.sha256 {return .Stale, "source or preset changed"}
	if dir < 0 {return .Missing, "cannot open assets directory"}
	sha, problem := print_media(dir, p, &src, media)
	if problem != "" {return .Missing, problem}
	defer delete(sha)
	if sha != c.media_sha256 {return .Stale, "source WAV changed"}
	return .Active, ""
}

// A print acts as one replacement voice. Track inserts, faders, automation,
// parallel returns and sends still process that voice in their normal order.
// The editor can play the underlying voices while a print is repaired.
// Exports require an explicit decision to bypass or remove broken prints.
@(private)
print_events :: proc(
	p: ^model.Project,
	root: string,
	rate: int,
	dry: []bool,
	mask: ^Listen_Mask,
	routed, allow_stale: bool,
	budget: ^int,
	lease: ^Asset_Lease,
	bank: ^Print_Bank,
	status: []Print_Status,
	dst: []Event,
	temp: mem.Allocator,
) -> (
	int,
	string,
) {
	if len(p.prints) == 0 {return 0, ""}
	dir := files.subdir(root, "assets")
	defer if dir >= 0 {files.close(dir)}
	media := new(Media_Check, temp)
	if lease != nil && lease.cache != nil {media.cache = &lease.cache.proofs}
	count := 0
	for &c in p.prints {
		row := model.index(p.tracks, c.track)
		if c.bypassed {status[row] = .Bypassed; continue}
		if !dry[row] {status[row] = .Muted; continue}
		state, why := check_print(p, dir, media, &c, row, mask)
		status[row] = state
		if state == .Isolated {continue}
		data: Sample
		if state == .Active {
			f := model.Frozen_Lane {
				wav_sha256 = c.wav_sha256,
				frames     = c.frames,
			}
			data, why = print_wave(bank, root, budget, lease, &f)
			if why != "" {status[row] = .Missing}
		}
		if why != "" {
			if allow_stale {continue}
			reason := "is stale" if state == .Stale else "is unavailable"
			return 0, fmt.aprintf(
				"Channel print %s %s (%s). Reprint, bypass or remove it.",
				c.track,
				reason,
				why,
			)
		}
		t := &p.tracks[row]
		gain := [2]f32{1, 1} if routed else balance(t.gain_db, t.pan)
		event := one_shot(data, 60, rate, 0, gain)
		event.track, event.velocity = row, 1
		dst[count] = event
		count += 1
		dry[row] = false
	}
	return count, ""
}
