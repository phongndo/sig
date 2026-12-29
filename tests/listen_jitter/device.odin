// Opt-in silent playback. Only the private scratch receives worker audio.
// One callback owns the audio port, with all storage allocated before start.
package main

import m "../../src/monitor"
import "core:sync"
import "core:time"
import ma "vendor:miniaudio"

USE_DEVICE :: #config(SIG_LISTEN_DEVICE, false)
COLD_START :: #config(SIG_LISTEN_COLD, false)

Observation :: struct {
	start:                     time.Tick,
	elapsed, available, count: int,
	gain_changed:              bool,
}

Device :: struct {
	audio:                      ma.device,
	port:                       m.Port,
	records:                    []Observation,
	frames, completed, changes: int,
	preroll:                    int,
	failed:                     bool,
	gain:                       f32,
	scratch:                    [1024][2]f32,
}

device_callback :: proc "c" (dev: ^ma.device, output, input: rawptr, frames: u32) {
	for &v in ([^][2]f32)(output)[:frames] {v = {}}
	d := (^Device)(dev.pUserData)
	at := sync.atomic_load(&d.completed)
	if at >= len(d.records) || sync.atomic_load(&d.failed) {return}
	p := sync.atomic_load(&d.port.current)
	if p == nil {sync.atomic_add(&d.preroll, 1); return}
	if int(frames) != d.frames {sync.atomic_store(&d.failed, true); return}
	o := &d.records[at]
	o.start = time.tick_now()
	samples := d.scratch[:frames]
	for &v in samples {v = {}}
	before := sync.atomic_load(&p.read)
	o.available = int(sync.atomic_load(&p.write) - before)
	warm := d.port.warm
	m.mix(&d.port, samples, 1)
	o.elapsed = int(time.tick_since(o.start))
	o.count = int(sync.atomic_load(&p.read) - before)
	// Exclude marker validation from timing. Ignore held samples in the
	// starvation ramp. Only the coordinator changes gain, one edge at a time.
	for sample, j in samples[:o.count] {
		value := sample.x * m.RAMP / f32(min(warm + j + 1, m.RAMP))
		if value == d.gain {continue}
		if o.gain_changed || (value != 0.125 && value != 0.25) {
			sync.atomic_store(&d.failed, true)
			return
		}
		d.gain, o.gain_changed = value, true
		sync.atomic_add(&d.changes, 1)
	}
	sync.atomic_store(&d.completed, at + 1)
}

open_device :: proc(d: ^Device, run: ^Run) -> string {
	cfg := ma.device_config_init(.playback)
	cfg.playback.format = .f32
	cfg.playback.channels = 2
	cfg.sampleRate = m.RATE
	cfg.periodSizeInFrames = u32(run.frames)
	cfg.coreaudio.allowNominalSampleRateChange = false
	cfg.dataCallback, cfg.pUserData = device_callback, d
	if ma.device_init(nil, &cfg, &d.audio) != .SUCCESS {return "cannot open output device"}
	run.device_frames = int(d.audio.playback.internalPeriodSizeInFrames)
	run.device_rate = int(d.audio.playback.internalSampleRate)
	if d.audio.pContext.backend == .null || run.device_rate <= 0 || run.device_frames <= 0 {
		ma.device_uninit(&d.audio)
		return "no native audio output"
	}
	return ""
}

measure_device :: proc(d: ^Device, p: ^m.Page, run: ^Run) -> string {
	frames := run.frames
	warm := (m.RATE + frames - 1) / frames
	n := run.seconds * m.RATE / frames
	run.warmup_callbacks, run.callbacks = warm, n
	d.records = make([]Observation, warm + n)
	d.frames, d.gain = frames, 0.125
	when COLD_START {m.connect(&d.port, p)}
	changes := make([]time.Tick, run.seconds * 12)
	sent := 0
	{
		if ma.device_start(&d.audio) != .SUCCESS {return "device start failed"}
		defer ma.device_stop(&d.audio)
		start := time.tick_now()
		when !COLD_START {
			// In the editor, Listen joins a running device. Let the adapter
			// consume its initial buffer before attaching the worker page.
			burst := m.output_burst(frames, run.device_frames, run.device_rate)
			for sync.atomic_load(&d.preroll) < 1 + 2 * burst / frames {
				if time.tick_since(start) > 2 * time.Second {return "no device callbacks"}
				sync.atomic_add(&p.heart, 1)
				time.sleep(time.Millisecond)
			}
			m.connect(&d.port, p)
		}
		next := warm + 1
		for {
			if sync.atomic_load(&d.failed) {return "unexpected callback size or gain"}
			if sync.atomic_load(&p.phase) != .Playing {return "worker stopped"}
			count := sync.atomic_load(&d.completed)
			if count == len(d.records) {break}
			if time.tick_since(start) > time.Duration(run.seconds + 6) * time.Second {
				return "device stopped progressing"
			}
			sync.atomic_add(&p.heart, 1)
			if count >= next &&
			   sent == sync.atomic_load(&d.changes) &&
			   sent < len(changes) &&
			   count < len(d.records) - m.RATE / frames / 4 {
				changes[sent] = time.tick_now()
				if !m.send_control(p, {1, 1 if sent % 2 == 0 else 0.5}) {return "control overflow"}
				sent += 1
				next = count + (4877 + frames - 1) / frames
			}
			time.sleep(1 * time.Millisecond)
		}
	}
	run.preroll_calls = sync.atomic_load(&d.preroll)
	if sent == 0 || sent != sync.atomic_load(&d.changes) {return "lost gain marker"}
	control := make([]int, sent)
	times, depth := make([]int, n), make([]int, n)
	changed := 0
	for o, i in d.records {
		if i < warm {
			if o.count < frames {run.warmup_underruns += 1}
			continue
		}
		times[i - warm] = o.elapsed
		depth[i - warm] = o.available
		if o.available < run.lead {run.below_lead += 1}
		if int(time.tick_diff(d.records[i - 1].start, o.start)) < 3 * ns(frames) / 4 {
			run.compressed_intervals += 1
			if o.count < frames {run.compressed_underruns += 1}
		}
		if o.count < frames {
			run.underruns += 1
			run.missing_frames += frames - o.count
		}
		if o.gain_changed {
			// Arrival in the consumer only. The device may buffer another
			// full period before the sound reaches its analog output.
			control[changed] = int(time.tick_diff(changes[changed], o.start)) / 1000
			changed += 1
		}
	}
	if changed != sent ||
	   int(sync.atomic_load(&p.underruns)) != run.underruns + run.warmup_underruns {
		return "observation count mismatch"
	}
	run.callback_ns = summarize(times)
	run.depth_frames = summarize(depth)
	run.control_us = summarize(control)
	return ""
}
