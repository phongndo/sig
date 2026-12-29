package audio

import le "core:encoding/endian"
import "core:math"

// Procedural percussion for exercising the sampler without external files.
// Exponential pitch and amplitude envelopes, a short attack and a final
// 5 ms taper keep the ends at zero. No state survives the call.
percussion :: proc(kind: string) -> ([]byte, string) {
	frames: int
	switch kind {
	case "kick":
		frames = 21600
	case "snare":
		frames = 13440
	case "hat":
		frames = 4800
	case "pulse", "":
		return fixture(), ""
	case:
		return studio_tone(kind)
	}
	rate :: 48000
	tau :: 2 * math.PI
	data := make([]byte, 44 + frames * 2)
	h := header(rate, 1, frames)
	copy(data, h[:])
	seed: u32 = 0x51677063
	previous, slow := 0.0, 0.0
	for i in 0 ..< frames {
		// Deterministic bipolar noise. The hat takes a first difference
		// and the snare mixes band-limited body with a brighter transient.
		seed = 1664525 * seed + 1013904223
		noise := f64(seed) / 2147483648 - 1
		bright := 0.5 * (noise - previous)
		previous = noise
		slow += 0.34 * (noise - slow)
		t := f64(i) / rate
		x: f64
		switch kind {
		case "kick":
			phase := tau * (48 * t + 3.2 * (1 - math.exp(-50 * t)))
			x = 0.82 * math.sin(phase) * math.exp(-10 * t) + 0.12 * noise * math.exp(-550 * t)
		case "snare":
			phase := tau * (182 * t + 0.8 * (1 - math.exp(-80 * t)))
			x =
				0.34 * math.sin(phase) * math.exp(-30 * t) +
				(0.38 * slow + 0.24 * noise) * math.exp(-16 * t)
		case "hat":
			x = 0.46 * bright * math.exp(-60 * t)
		}
		x *= min(1.0, f64(i) / 24, f64(frames - 1 - i) / 240)
		sample := i16(math.round(x * 32767))
		le.unchecked_put_u16le(data[44 + 2 * i:], u16(sample))
	}
	return data, ""
}
