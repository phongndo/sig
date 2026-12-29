package dsp

import "core:math"
import vm "core:mem/virtual"

ROOM_MIN_RATE :: 8000
ROOM_MAX_RATE :: 192000

// Acoustic synthesis parameters for each built-in stereo room impulse response.
//
// Calibration target (stereo mean L2 norm E = sqrt(0.5 * sum(L^2 + R^2))):
//   At 25% wet (wet = 0.25, dry = 0.75) in convolver_process, wet/dry RMS ratio
//   is (0.25 / 0.75) * E = E / 3:
//     - "studio": E = 0.85 -> ~-11.0 dB vs dry (intimate ER clarity, ~0.65 s)
//     - "plate":  E = 1.00 -> ~-9.5  dB vs dry (dense bright shimmer, ~1.20 s)
//     - "hall":   E = 1.10 -> ~-8.7  dB vs dry (lush wide space, ~2.00 s)
//   At 100% wet (send bus), all rooms sit within [-1.4, +0.9] dB of unity energy.
@(private = "file")
Room_Spec :: struct {
	seconds:   f64, // total IR length in seconds (clamped to CONVOLVER_MAX_IR)
	rt60:      f64, // low/mid-band decay time in seconds
	pre_delay: f64, // initial silent gap in ms (guarantees no dry tap)
	damp_hz:   f64, // in-loop 1-pole HF damping cutoff in Hz
	hp_hz:     f64, // output DC / sub-mud 1-pole highpass cutoff in Hz
	er_mix:    f64, // early-reflection blend weight relative to FDN tail
	diffusion: f64, // 4-stage series allpass input diffuser gain
	target_l2: f64, // calibrated per-channel L2 norm
	fdl_ms:    [8]f64, // 8 mutually prime FDN delay targets (ms)
	ap_ms_l:   [4]f64, // left input diffuser delay targets (ms)
	ap_ms_r:   [4]f64, // right input diffuser delay targets (ms)
	er_ms:     [12]f64, // early reflection arrival offsets past pre_delay (ms)
	er_pan:    [12]f64, // early reflection stereo pan in [-1, 1]
	er_gain:   [12]f64, // signed early reflection amplitudes
}

@(private = "file")
room_spec :: proc(name: string) -> (Room_Spec, bool) {
	switch name {
	case "studio":
		return Room_Spec {
				seconds = 0.65,
				rt60 = 0.48,
				pre_delay = 4.0,
				damp_hz = 5200.0,
				hp_hz = 35.0,
				er_mix = 0.58,
				diffusion = 0.56,
				target_l2 = 0.85,
				fdl_ms = {14.9, 17.3, 20.1, 23.7, 27.9, 31.7, 36.3, 41.9},
				ap_ms_l = {2.3, 3.7, 5.9, 8.3},
				ap_ms_r = {2.7, 4.1, 6.4, 8.9},
				er_ms = {1.8, 3.9, 6.2, 8.7, 11.4, 14.3, 17.6, 20.9, 24.5, 28.2, 31.8, 35.6},
				er_pan = {
					-0.75,
					0.65,
					-0.45,
					0.85,
					-0.90,
					0.30,
					-0.60,
					0.70,
					-0.35,
					0.55,
					-0.80,
					0.40,
				},
				er_gain = {
					0.82,
					-0.74,
					0.66,
					0.58,
					-0.52,
					0.46,
					-0.40,
					0.36,
					-0.31,
					0.27,
					0.22,
					-0.18,
				},
			},
			true
	case "hall":
		return Room_Spec {
				seconds = 2.00,
				rt60 = 1.90,
				pre_delay = 18.0,
				damp_hz = 4200.0,
				hp_hz = 28.0,
				er_mix = 0.32,
				diffusion = 0.62,
				target_l2 = 1.10,
				fdl_ms = {29.3, 34.7, 40.9, 47.9, 55.7, 64.1, 73.3, 83.9},
				ap_ms_l = {4.3, 7.1, 11.3, 16.7},
				ap_ms_r = {4.9, 7.9, 12.1, 17.9},
				er_ms = {3.2, 7.4, 12.1, 17.8, 23.5, 29.9, 36.4, 43.2, 49.8, 56.3, 62.7, 68.9},
				er_pan = {
					-0.85,
					0.80,
					-0.55,
					0.90,
					-0.70,
					0.45,
					-0.95,
					0.65,
					-0.40,
					0.75,
					-0.60,
					0.50,
				},
				er_gain = {
					0.72,
					-0.66,
					0.60,
					-0.55,
					0.49,
					0.44,
					-0.39,
					0.35,
					-0.30,
					0.26,
					-0.22,
					0.19,
				},
			},
			true
	case "plate":
		return Room_Spec {
				seconds = 1.20,
				rt60 = 1.15,
				pre_delay = 2.0,
				damp_hz = 9800.0,
				hp_hz = 75.0,
				er_mix = 0.18,
				diffusion = 0.70,
				target_l2 = 1.00,
				fdl_ms = {19.7, 23.3, 27.1, 31.3, 35.9, 41.1, 46.7, 52.3},
				ap_ms_l = {1.7, 3.1, 5.3, 7.7},
				ap_ms_r = {2.1, 3.5, 5.7, 8.1},
				er_ms = {0.9, 2.1, 3.4, 4.9, 6.5, 8.2, 10.1, 12.0, 14.1, 16.3, 18.6, 21.0},
				er_pan = {
					-0.90,
					0.90,
					-0.60,
					0.60,
					-0.80,
					0.80,
					-0.45,
					0.45,
					-0.70,
					0.70,
					-0.35,
					0.35,
				},
				er_gain = {
					0.55,
					-0.52,
					0.48,
					-0.45,
					0.41,
					-0.38,
					0.34,
					-0.31,
					0.28,
					-0.25,
					0.22,
					-0.19,
				},
			},
			true
	}
	return {}, false
}

@(private = "file")
room_is_prime :: proc(n: int) -> bool {
	if n < 2 {return false}
	if n == 2 || n == 3 {return true}
	if n % 2 == 0 || n % 3 == 0 {return false}
	for d := 5; d * d <= n; d += 6 {
		if n % d == 0 || n % (d + 2) == 0 {return false}
	}
	return true
}

@(private = "file")
room_next_prime :: proc(target, min_val: int, used: []int) -> int {
	n := max(target, min_val)
	if n > 2 && n % 2 == 0 {n += 1}
	for {
		if room_is_prime(n) {
			dup := false
			for u in used {if u == n {dup = true; break}}
			if !dup {return n}
		}
		n += 1 if n < 3 else 2
	}
}

@(private = "file")
Room_Delay :: struct {
	buf: []f64,
	idx: int,
}

@(private = "file")
room_allpass :: proc(d: ^Room_Delay, x, g: f64) -> f64 {
	delayed := d.buf[d.idx]
	v := x + g * delayed
	d.buf[d.idx] = v
	d.idx += 1
	if d.idx >= len(d.buf) {d.idx = 0}
	return delayed - g * v
}

// Fast 8-point orthogonal Walsh-Hadamard mixing matrix (1/sqrt(8) normalized).
@(private = "file")
room_hadamard8 :: proc(v: ^[8]f64) {
	a0, a1 := v[0] + v[1], v[0] - v[1]
	a2, a3 := v[2] + v[3], v[2] - v[3]
	a4, a5 := v[4] + v[5], v[4] - v[5]
	a6, a7 := v[6] + v[7], v[6] - v[7]

	b0, b1 := a0 + a2, a1 + a3
	b2, b3 := a0 - a2, a1 - a3
	b4, b5 := a4 + a6, a5 + a7
	b6, b7 := a4 - a6, a5 - a7

	s :: 0.3535533905932737622 // 1 / sqrt(8)
	v[0] = (b0 + b4) * s
	v[1] = (b1 + b5) * s
	v[2] = (b2 + b6) * s
	v[3] = (b3 + b7) * s
	v[4] = (b0 - b4) * s
	v[5] = (b1 - b5) * s
	v[6] = (b2 - b6) * s
	v[7] = (b3 - b7) * s
}

// Synthesize a deterministic, pure-wet stereo room impulse response for the
// Sig convolver ("studio", "hall", or "plate"). Clamped to CONVOLVER_MAX_IR
// at high sample rates. Allocates only the returned slice in context.allocator
// and keeps delay scratch in a local arena (zero per-frame allocations).
room_ir :: proc(rate: int, room: string) -> ([][2]f32, string) {
	if rate < ROOM_MIN_RATE || rate > ROOM_MAX_RATE {
		return nil, "sample rate must be 8000..192000 Hz"
	}
	spec, ok := room_spec(room)
	if !ok {
		return nil, "expected room kind studio, hall or plate"
	}

	frames := clamp(int(math.round(spec.seconds * f64(rate))), 64, CONVOLVER_MAX_IR)
	pre_delay := clamp(int(math.round(spec.pre_delay * f64(rate) / 1000.0)), 1, frames / 4)

	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	tmp := vm.arena_allocator(&scratch)

	// Allocate all delay lines once from scratch arena (zero per-frame allocations).
	used_primes: [16]int
	used_n := 0

	ap_l, ap_r: [4]Room_Delay
	for i in 0 ..< 4 {
		len_l := room_next_prime(
			int(math.round(spec.ap_ms_l[i] * f64(rate) / 1000.0)),
			5,
			used_primes[:used_n],
		)
		used_primes[used_n] = len_l
		used_n += 1
		len_r := room_next_prime(
			int(math.round(spec.ap_ms_r[i] * f64(rate) / 1000.0)),
			5,
			used_primes[:used_n],
		)
		used_primes[used_n] = len_r
		used_n += 1
		ap_l[i].buf = make([]f64, len_l, tmp)
		ap_r[i].buf = make([]f64, len_r, tmp)
	}

	fdn: [8]Room_Delay
	fdn_gain: [8]f64
	for i in 0 ..< 8 {
		dlen := room_next_prime(
			int(math.round(spec.fdl_ms[i] * f64(rate) / 1000.0)),
			11,
			used_primes[:used_n],
		)
		used_primes[used_n] = dlen
		used_n += 1
		fdn[i].buf = make([]f64, dlen, tmp)
		fdn_gain[i] = math.pow(10.0, -3.0 * f64(dlen) / (f64(rate) * spec.rt60))
	}

	// One-pole HF damping inside each FDN line + mild air filter on early reflections.
	damp_a := math.exp(-math.TAU * min(spec.damp_hz, 0.45 * f64(rate)) / f64(rate))
	damp_b := 1.0 - damp_a
	lp_state: [8]f64

	// Work buffer in f64 for clean DC removal, taper, and energy calibration.
	work := make([][2]f64, frames, tmp)

	// 1) Synthesize 8-line Hadamard FDN stereo tail with 4-stage L/R allpass diffusion.
	//    Excitation starts at n == pre_delay so frames [0, pre_delay) remain strictly 0.
	//    Orthogonal L/R tap signs guarantee low stereo correlation and balanced energy.
	l_signs := [8]f64{1, -1, 1, -1, 1, -1, 1, -1}
	r_signs := [8]f64{1, 1, -1, -1, 1, 1, -1, -1}
	in_l_signs := [8]f64{1, 0, -1, 0, 1, 0, -1, 0}
	in_r_signs := [8]f64{0, 1, 0, -1, 0, 1, 0, -1}

	for n in pre_delay ..< frames {
		imp := 1.0 if n == pre_delay else 0.0
		dl := imp
		dr := imp
		for s in 0 ..< 4 {
			dl = room_allpass(&ap_l[s], dl, spec.diffusion)
			dr = room_allpass(&ap_r[s], dr, spec.diffusion)
		}

		y: [8]f64
		sum_l, sum_r := 0.0, 0.0
		for i in 0 ..< 8 {
			raw := fdn[i].buf[fdn[i].idx]
			lp_state[i] = damp_b * raw + damp_a * lp_state[i]
			y[i] = lp_state[i] * fdn_gain[i]
			sum_l += y[i] * l_signs[i]
			sum_r += y[i] * r_signs[i]
		}
		room_hadamard8(&y)
		for i in 0 ..< 8 {
			fdn[i].buf[fdn[i].idx] = y[i] + 0.5 * (dl * in_l_signs[i] + dr * in_r_signs[i])
			fdn[i].idx += 1
			if fdn[i].idx >= len(fdn[i].buf) {fdn[i].idx = 0}
		}

		// Mix a subtle direct diffused onset alongside FDN output for smooth attack build.
		work[n][0] = 0.35 * sum_l + 0.14 * dl
		work[n][1] = 0.35 * sum_r + 0.14 * dr
	}

	// 2) Add geometric stereo early reflections with progressive distance air-damping
	//    (short 3-tap symmetric smoothing kernel widening slightly on later bounces).
	er_scale := spec.er_mix * 0.25
	for i in 0 ..< 12 {
		pos := pre_delay + int(math.round(spec.er_ms[i] * f64(rate) / 1000.0))
		if pos <= pre_delay || pos + 1 >= frames {continue}
		pan := spec.er_pan[i]
		gl := spec.er_gain[i] * er_scale * math.sqrt(0.5 * (1.0 - pan))
		gr := spec.er_gain[i] * er_scale * math.sqrt(0.5 * (1.0 + pan))
		// Progressive soft-air absorption: later bounces spread slightly across 3 samples.
		w_side := 0.08 + 0.16 * f64(i) / 11.0
		w_mid := 1.0 - 2.0 * w_side
		work[pos - 1][0] += gl * w_side
		work[pos - 1][1] += gr * w_side
		work[pos][0] += gl * w_mid
		work[pos][1] += gr * w_mid
		work[pos + 1][0] += gl * w_side
		work[pos + 1][1] += gr * w_side
	}

	// 3) One-pole highpass to remove sub-bass mud and DC drift over [pre_delay, frames).
	hp_a := math.exp(-math.TAU * min(spec.hp_hz, 0.25 * f64(rate)) / f64(rate))
	hp_x, hp_y: [2]f64
	for n in pre_delay ..< frames {
		for ch in 0 ..< 2 {
			x := work[n][ch]
			y := hp_a * (hp_y[ch] + x - hp_x[ch])
			hp_x[ch] = x
			hp_y[ch] = y
			work[n][ch] = y
		}
	}

	// 4) Smooth raised-cosine fade-out over the final 10% of active frames.
	active := frames - pre_delay
	fade := max(8, active / 10)
	fade_start := frames - fade
	for i in 0 ..< fade {
		u := f64(i) / f64(max(1, fade - 1))
		w := 0.5 * (1.0 + math.cos(math.PI * u))
		work[fade_start + i][0] *= w
		work[fade_start + i][1] *= w
	}
	work[frames - 1] = {}

	// 5) Exact DC mean cancellation weighted by a zero-endpoint window so DC == 0
	//    while preserving exact zeros on [0, pre_delay) and at frames - 1.
	ramp := min(max(4, active / 16), 128)
	sum_w := 0.0
	sum_x: [2]f64
	for n in pre_delay ..< frames {
		k := n - pre_delay
		w := 1.0
		if k < ramp {
			w = 0.5 * (1.0 - math.cos(math.PI * f64(k) / f64(ramp)))
		} else if frames - 1 - n < ramp {
			w = 0.5 * (1.0 - math.cos(math.PI * f64(frames - 1 - n) / f64(ramp)))
		}
		sum_w += w
		sum_x[0] += work[n][0]
		sum_x[1] += work[n][1]
	}
	if sum_w > 0 {
		c0, c1 := sum_x[0] / sum_w, sum_x[1] / sum_w
		for n in pre_delay ..< frames {
			k := n - pre_delay
			w := 1.0
			if k < ramp {
				w = 0.5 * (1.0 - math.cos(math.PI * f64(k) / f64(ramp)))
			} else if frames - 1 - n < ramp {
				w = 0.5 * (1.0 - math.cos(math.PI * f64(frames - 1 - n) / f64(ramp)))
			}
			work[n][0] -= c0 * w
			work[n][1] -= c1 * w
		}
	}

	// 6) Normalize to calibrated stereo mean L2 energy so 20-30% wet sits naturally vs dry.
	energy := 0.0
	for s in work[pre_delay:] {
		energy += s[0] * s[0] + s[1] * s[1]
	}
	l2 := math.sqrt(0.5 * energy)
	scale := spec.target_l2 / l2 if l2 > 0 else 0.0

	out, alloc_err := make([][2]f32, frames)
	if alloc_err != nil {return nil, "cannot allocate room impulse response"}
	for n in pre_delay ..< frames {
		out[n][0] = f32(work[n][0] * scale)
		out[n][1] = f32(work[n][1] * scale)
	}
	return out, ""
}
