package audio

import "core:math"

// keys-v1. One immutable bank per plan or keyboard. Each pitch keeps
// a Q0.32 step in turns per frame so wrapping takes no state, even on a long hold.
@(private)
Keys_Bank :: struct {
	sine:  [2049]f32,
	pitch: [128]Keys_Pitch,
	voice: [128]Keys_Voice,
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
		bank.voice[key].pitch = &p
		p.sine = &bank.sine
		p.seconds = 1 / f32(rate)
		p.decay = 0.65 + f32(key) / 100
		for ratio, i in ratios {
			f := root * ratio / f64(rate)
			// A downward bend can bring a muted partial back into band.
			// Even two semitones down cannot reach 0.47 from 0.53.
			if f >= 0.53 {continue}
			p.step[i] = u32(f * 4294967296 + 0.5)
			// The absolute sum of all partials is <0.468 before trim.
			// Eight simultaneous strikes stay below unity on a dry channel,
			// including identical pitches. Stronger sums need mixer headroom.
			p.level[i] = partial_level(f)
		}
	}
	return bank
}

@(private = "file")
partial_level :: #force_inline proc "contextless" (f: f64) -> f32 {
	return 0.25 * f32(clamp((0.47 - f) / 0.09, 0, 1))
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
		keys = &bank.voice[key],
		track = track,
		fade = min(taper_frames(bank.rate), (end - start) / 2),
	}
}

@(private = "file")
partial :: #force_inline proc "contextless" (p: ^Keys_Pitch, frame: $Frame, $i: int) -> f32 {
	// For a bend the upper 32 bits of (Q32.32 * Q0.32) mod 2^64 are
	// phase within one turn. Clock wraps lose only whole turns.
	when Frame == u64 {
		phase := u32((frame * u64(p.step[i])) >> 32)
	} else {
		phase := frame * p.step[i]
	}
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
	v := event.keys
	b := v.bend
	if b == nil {
		mix_keys_span(event, v.pitch, offset, output, gain, tap, overwrite, bus, false)
		return
	}
	start := event.start + offset
	i, clock := bend_position(b, start)
	clock -= v.zero
	for at := 0; at < len(output); {
		stop := len(output)
		if i + 1 < len(b.points) {stop = min(stop, bend_frame(b, i + 1) - start)}
		speed := b.points[i].speed
		p := bent_pitch(v.pitch, speed)
		mix_keys_span(
			event,
			&p,
			offset,
			output[at:stop],
			gain,
			tap,
			overwrite,
			bus,
			true,
			at,
			clock,
			speed,
		)
		clock += u64(stop - at) * speed
		at, i = stop, i + 1
	}
}

// Re-evaluate the same Nyquist taper for the outgoing pitch.
@(private = "file")
bent_pitch :: #force_inline proc "contextless" (pitch: ^Keys_Pitch, speed: u64) -> Keys_Pitch {
	p := pitch^
	if speed != KEYS_CENTER {
		ratio := f64(speed) / (f64(KEYS_CENTER) * f64(KEYS_CENTER))
		for step, j in p.step {
			f := f64(step) * ratio
			p.level[j] = 0 if step == 0 else partial_level(f)
		}
	}
	return p
}

// Live wheel changes enter only at controller span boundaries. Keep phase
// advancing independently of the gate timer, including on the release tail.
@(private)
play_bent_key :: proc "contextless" (
	v: ^Live_Voice,
	out: [][2]f32,
	speed: u64,
	phase: ^u64,
) -> bool {
	start := v.offset
	if speed == KEYS_CENTER && phase^ == u64(start) << 32 {
		alive := play_voice(v, out)
		phase^ = u64(v.offset) << 32
		return alive
	}
	n := len(out)
	if !v.infinite {
		if start >= v.event.end {return false}
		n = min(n, v.event.end - start)
	}
	p := bent_pitch(v.event.keys.pitch, speed)
	mix_keys_span(
		&v.event,
		&p,
		start,
		out[:n],
		v.event.gain,
		false,
		false,
		nil,
		true,
		0,
		phase^,
		speed,
	)
	phase^ += u64(n) * speed
	v.offset += n
	return v.infinite || v.offset < v.event.end
}

@(private = "file")
mix_keys_span :: #force_inline proc "contextless" (
	event: ^Event,
	p: ^Keys_Pitch,
	offset: int,
	output: [][2]f32,
	gain: $Gain,
	$tap: bool,
	$overwrite: bool,
	bus: [][2]f32,
	$bent: bool,
	base := 0,
	clock: u64 = 0,
	speed: u64 = 0,
) {
	// Velocity already scales gain. A stronger strike also brings out
	// the tine, reaches full amplitude sooner and rings longer.
	v := event.velocity
	bright := v * v
	rise := 160 + 500 * bright
	decay := p.decay * (1.45 - 0.65 * v)
	for &dst, i in output {
		j := base + i
		n := offset + j
		t := f32(n) * p.seconds
		when bent {frame := clock + u64(i) * speed} else {frame := u32(n)}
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
