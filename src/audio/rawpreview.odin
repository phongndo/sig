package audio

import "../model"
import vm "core:mem/virtual"

@(private = "file")
AUDITION_TEMPO_MILLI :: 120_000

@(private = "file")
decode_sample_bytes :: proc(data: []byte, budget: ^int) -> (Sample, string) {
	pcm, err := parse_wave(data)
	if err != "" {
		return {}, err
	}
	// Count metadata as well as audio so unknown chunks cannot evade the budget.
	charge := max(len(data), (pcm.frames + 1) * size_of([2]f32))
	if charge > budget^ {
		return {}, "sample budget exceeds 128 MiB"
	}
	budget^ -= charge
	return Sample{decode(pcm), pcm.rate}, ""
}

// Compute a 1024-bin min/max display envelope across both channels from raw
// PCM WAV bytes without retaining decoded audio outside this call.
waveform_bytes :: proc(data: []byte) -> (Waveform, string) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	sample: Sample
	err: string
	budget := 128 << 20
	{
		context.allocator = vm.arena_allocator(&scratch)
		sample, err = decode_sample_bytes(data, &budget)
	}
	if err != "" {
		return {}, err
	}
	return waveform_sample(sample)
}

// Compile a solo one-shot sample plan in memory from raw PCM WAV bytes using
// the caller's arena, trimmed to the exact resampled sample length with no
// trailing silence and no filesystem I/O.
audition_bytes :: proc(data: []byte, key, rate: int) -> (^Plan, string) {
	if model.frame(0, AUDITION_TEMPO_MILLI, rate) < 0 {
		return nil, "invalid tempo or sample rate"
	}
	if key < 0 || key > 127 {
		return nil, "invalid note"
	}
	budget := 128 << 20
	sample, err := decode_sample_bytes(data, &budget)
	if err != "" {
		return nil, err
	}
	bal := balance(0, 0)
	vel := f32(127) / 127
	ev := one_shot(sample, key, rate, 0, bal * vel)
	ev.track = 0
	ev.velocity = vel

	plan := new(Plan)
	plan.tracks = 1
	plan.balances[0] = bal
	plan.rate = rate
	plan.tempo_milli = AUDITION_TEMPO_MILLI
	plan.voices = 1
	plan.lanes[0] = make([]Event, 1)
	plan.lanes[0][0] = ev
	plan.length = ev.end
	plan.frames = ev.end
	return plan, ""
}
