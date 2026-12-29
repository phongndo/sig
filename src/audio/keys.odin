package audio

import "core:math"

// keys-v1. One immutable bank per plan or keyboard. Each pitch keeps
// a Q0.32 step in turns per frame so wrapping takes no state, even on a long hold.
@(private)
Keys_Bank :: struct {
	sine:  [2049]f32,
	pitch: [128]Keys_Pitch,
	rate:  int,
}

@(private)
Keys_Pitch :: struct {
	sine:           ^[2049]f32,
	step:           [6]u32,
	level:          [6]f32,
	seconds, decay: f32,
}

@(private)
keys_bank :: proc(rate: int) -> ^Keys_Bank {
	bank := new(Keys_Bank)
	bank.rate = rate
	for i in 0 ..< 2048 {
		bank.sine[i] = f32(math.sin(2 * math.PI * f64(i) / 2048))
	}
	// Core, two quiet unisons, two body partials and a struck metal tine.
	// All partials roll off from 76% to 94% of Nyquist. Never fold a
	// high key into the audible band at low sample rates.
	ratios := [6]f64{1, 0.9989, 1.0013, 2.001, 3.005, 6.82}
	for &p, key in bank.pitch {
		root := 440 * math.pow(2, f64(key - 69) / 12)
		p.sine = &bank.sine
		p.seconds = 1 / f32(rate)
		p.decay = 0.65 + f32(key) / 100
		for ratio, i in ratios {
			f := root * ratio / f64(rate)
			if f >= 0.47 {continue}
			p.step[i] = u32(f * 4294967296 + 0.5)
			// The absolute sum of all partials is <0.468 before trim.
			// Eight simultaneous strikes stay below unity on a dry channel,
			// including identical pitches. Stronger sums need mixer headroom.
			p.level[i] = 0.25 * f32(min(1.0, (0.47 - f) / 0.09))
		}
	}
	return bank
}

@(private)
keys_event :: proc(
	bank: ^Keys_Bank,
	key, start, end: int,
	gain: [2]f32,
	velocity: f32,
	track: int,
) -> Event {
	return {
		start = start,
		end = end,
		gain = gain,
		velocity = velocity,
		keys = &bank.pitch[key],
		track = track,
		fade = min(taper_frames(bank.rate), (end - start) / 2),
	}
}

@(private = "file")
partial :: #force_inline proc "contextless" (p: ^Keys_Pitch, frame: u32, $i: int) -> f32 {
	phase := frame * p.step[i]
	index := int(phase >> 21)
	f := f32(phase & 0x1fffff) / 2097152
	a, b := p.sine[index], p.sine[index + 1]
	return p.level[i] * (a + (b - a) * f)
}

@(private = "file")
falloff :: #force_inline proc "contextless" (x: f32) -> f32 {
	return 1 / ((1 + x) * (1 + x))
}

@(private)
mix_keys :: proc "contextless" (
	event: ^Event,
	offset: int,
	output: [][2]f32,
	gain: $Gain,
	$tap: bool,
	$overwrite: bool,
	bus: [][2]f32,
) {
	p := event.keys
	// Velocity already scales gain. A stronger strike also brings out
	// the tine, reaches full amplitude sooner and rings longer.
	v := event.velocity
	bright := v * v
	rise := 160 + 500 * bright
	decay := p.decay * (1.45 - 0.65 * v)
	for &dst, j in output {
		n := offset + j
		t := f32(n) * p.seconds
		frame := u32(n)
		attack := min(1, t * rise)
		amp := attack * attack * (3 - 2 * attack)
		remaining := event.end - event.start - n
		if event.fade > 0 && remaining <= event.fade {
			amp *= release_gain(remaining, event.fade)
		}
		body := 0.16 + 0.84 * falloff(t * decay)
		bark := (0.015 + 0.065 * bright) * falloff(t * (3 + decay))
		tine := (0.002 + 0.072 * bright) * falloff(t * (19 - 9 * v))
		center :=
			0.21 * body * partial(p, frame, 0) +
			(0.014 * body + bark) * partial(p, frame, 3) +
			0.56 * bark * partial(p, frame, 4) +
			tine * partial(p, frame, 5)
		tone :=
			[2]f32 {
				center + 0.045 * body * partial(p, frame, 1),
				center + 0.045 * body * partial(p, frame, 2),
			} *
			amp
		when Gain == [][2]f32 {
			value := tone * (gain[j] * v)
		} else {
			value := tone * gain
		}
		dst += value
		when tap {
			when overwrite {bus[j] = value} else {bus[j] += value}
		}
	}
}
