package audio

import "../model"
import vm "core:mem/virtual"

@(private)
Plan_Source :: struct {
	id:         string,
	data:       Sample,
	generation: u64,
}

// Control thread only. The plan owns both the source index and the returned
// read-only samples. Exclude the zero interpolation frame from waveforms.
plan_sample :: proc(plan: ^Plan, id: string) -> (Sample, bool) {
	if plan != nil {
		for source in plan.sources {
			if source.id == id {return source.data, true}
		}
	}
	return {}, false
}

// Cache-local identity for invalidating desktop waveform data, including
// replacements with the same sample ID, length and rate.
sample_generation :: proc(plan: ^Plan, id: string) -> u64 {
	if plan != nil {for source in plan.sources {if source.id == id {return source.generation}}}
	return 0
}

plan_waveform :: proc(plan: ^Plan, id: string) -> (Waveform, bool) {
	sample, ok := plan_sample(plan, id)
	if !ok {return {}, false}
	w, err := waveform_sample(sample)
	return w, err == ""
}

// A full-length recording can default to one-shot transport without
// changing bar-aligned loop semantics or the duration of explicit regions.
full_recording :: proc(plan: ^Plan) -> bool {
	return plan != nil && plan.recording
}

Waveform :: struct {
	low, high:    [1024]f32,
	rate, frames: int,
	peak:         f32,
}

@(private)
waveform_sample :: proc(sample: Sample) -> (Waveform, string) {
	if len(sample.frames) <= 1 {
		return {}, "empty sample"
	}
	frames := sample.frames[:len(sample.frames) - 1]
	n := len(frames)
	w := Waveform {
		rate   = sample.rate,
		frames = n,
	}
	bins := len(w.low)
	for b in 0 ..< bins {
		start := int(i64(b) * i64(n) / i64(bins))
		end := max(start + 1, int(i64(b + 1) * i64(n) / i64(bins)))
		lo := min(frames[start][0], frames[start][1])
		hi := max(frames[start][0], frames[start][1])
		for frame in frames[start + 1:end] {
			lo = min(lo, frame[0], frame[1])
			hi = max(hi, frame[0], frame[1])
		}
		w.low[b] = lo
		w.high[b] = hi
		w.peak = max(w.peak, abs(lo), abs(hi))
	}
	return w, ""
}

// Compute a 1024-bin min/max display envelope across both channels without
// retaining decoded audio outside this call.
waveform :: proc(root, id: string) -> (Waveform, string) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	sample: Sample
	err: string
	budget := MAX_WAVE_BYTES
	{
		context.allocator = vm.arena_allocator(&scratch)
		sample, err = load_sample(root, id, &budget)
	}
	if err != "" {
		return {}, err
	}
	return waveform_sample(sample)
}

// Compile a solo one-shot in the caller's arena. Use the exact resampled
// length for WAVs and one second for a virtual sound.
audition :: proc(
	root, id: string,
	key, rate: int,
	lease: ^Asset_Lease = nil,
	kind := "",
) -> (
	^Plan,
	string,
) {
	tracks := [1]model.Track{{id = "audition", name = "Audition"}}
	notes := [1]model.Note{{id = "audition", sample = id, tick = 0, key = key, velocity = 127}}
	if kind != "" {notes[0].duration = 2 * model.PPQ}
	patterns := [1]model.Pattern {
		{id = "audition", name = "Audition", length = max(1, notes[0].duration), notes = notes[:]},
	}
	samples := [1]model.Sample{{id = id, name = id, kind = kind}}
	clips := [1]model.Clip{{id = "audition", track = "audition", pattern = "audition", tick = 0}}
	p := model.Project {
		name        = "Audition",
		tempo_milli = 120_000,
		tracks      = tracks[:],
		patterns    = patterns[:],
		clips       = clips[:],
		samples     = samples[:],
	}
	plan, err := compile(&p, root, rate, lease = lease)
	if err != "" {
		return nil, err
	}
	if plan.voices > 0 && len(plan.lanes[0]) > 0 {
		plan.length = plan.lanes[0][0].end
		plan.frames = plan.length
	}
	return plan, ""
}
