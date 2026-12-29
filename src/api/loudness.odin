package api

import "../analysis"
import "../audio"
import "../model"
import "core:sync"

@(private = "file")
Loudness_Tap :: struct {
	meter:    ^analysis.Loudness_Meter,
	progress: ^int,
}

@(private = "file")
measure_loudness :: proc(data: rawptr, frames: [][2]f32) {
	tap := (^Loudness_Tap)(data)
	analysis.loudness_append(tap.meter, frames)
	if tap.progress != nil {sync.atomic_store(tap.progress, tap.meter.levels.frames)}
}

// Synchronous offline measurement. Own the meter on one worker until return.
// Progress counts measured frames and excludes any stateful effect preroll.
measure_mix :: proc(
	m: ^analysis.Loudness_Meter,
	project: ^model.Project,
	root: string,
	rate, start_tick, end_tick: int,
	listen := audio.Listen{},
	stop: ^bool = nil,
	progress: ^int = nil,
) -> (
	stats: audio.Stats,
	report: analysis.Loudness_Report,
	why: string,
) {
	if progress != nil {sync.atomic_store(progress, 0)}
	if stop != nil && sync.atomic_load(stop) {return {}, {}, "analysis cancelled"}
	if !analysis.loudness_init(m, rate) {
		return {}, {}, "cannot initialize loudness meter"
	}
	tap := Loudness_Tap{m, progress}
	stats, why = audio.render(
		project,
		root,
		"",
		rate,
		start_tick = start_tick,
		end_tick = end_tick,
		listen = listen,
		tap = {data = &tap, consume = measure_loudness, stop = stop},
	)
	if why != "" {return {}, {}, why}
	report = analysis.loudness_finish(m)
	if report.frames != stats.frames || report.peak.invalid > 0 {
		return {}, {}, "invalid audio for loudness measurement"
	}
	return
}

loudness :: proc(
	p: ^model.Project,
	r: int,
	root: string,
	rate, start, end: int,
	listen: audio.Listen,
	audition: bool,
) -> (
	[]byte,
	bool,
) {
	m := new(analysis.Loudness_Meter)
	stats, report, err := measure_mix(m, p, root, rate, start, end, listen)
	if err != "" {return failure("audio", err, r)}
	return reply(struct {
		ok:                   bool,
		revision:             int,
		output:               string,
		preview, audition:    bool,
		rate, frames:         int,
		peak, rms:            f64,
		clipped_frames:       int,
		integrated_lufs:      Maybe(f64),
		momentary_max_lufs:   Maybe(f64),
		short_term_max_lufs:  Maybe(f64),
		true_peak_dbtp:       Maybe(f64),
		blocks, gated_blocks: int,
		true_peak:            f64,
	} {
		true,
		r,
		"",
		false,
		audition,
		stats.rate,
		stats.frames,
		stats.peak,
		stats.rms,
		stats.clipped_frames,
		report.integrated_lufs,
		report.momentary_max_lufs,
		report.short_term_max_lufs,
		report.true_peak_dbtp,
		report.blocks,
		report.gated_blocks,
		report.peak.peak,
	})
}
