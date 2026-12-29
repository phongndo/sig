package audio

import le "core:encoding/endian"
import "core:math"

@(private = "file")
TONE_RATE :: 48000
@(private = "file")
TAU :: 2.0 * math.PI
@(private = "file")
C3_HZ :: 130.8127826502993 // 440 * 2^(-21/12)
@(private = "file")
C4_HZ :: 261.6255653005986 // 440 * 2^(-9/12)

@(private)
Biquad :: struct {
	b0, b1, b2, a1, a2: f64,
	z1, z2:             f64,
}

@(private)
biquad_lowpass :: proc(fc, q: f64) -> Biquad {
	w0 := TAU * fc / TONE_RATE
	cw := math.cos(w0)
	sw := math.sin(w0)
	alpha := sw / (2.0 * q)
	inv_a0 := 1.0 / (1.0 + alpha)
	return Biquad {
		b0 = (1.0 - cw) * 0.5 * inv_a0,
		b1 = (1.0 - cw) * inv_a0,
		b2 = (1.0 - cw) * 0.5 * inv_a0,
		a1 = -2.0 * cw * inv_a0,
		a2 = (1.0 - alpha) * inv_a0,
	}
}

@(private)
biquad_highpass :: proc(fc, q: f64) -> Biquad {
	w0 := TAU * fc / TONE_RATE
	cw := math.cos(w0)
	sw := math.sin(w0)
	alpha := sw / (2.0 * q)
	inv_a0 := 1.0 / (1.0 + alpha)
	return Biquad {
		b0 = (1.0 + cw) * 0.5 * inv_a0,
		b1 = -(1.0 + cw) * inv_a0,
		b2 = (1.0 + cw) * 0.5 * inv_a0,
		a1 = -2.0 * cw * inv_a0,
		a2 = (1.0 - alpha) * inv_a0,
	}
}

@(private)
biquad_bandpass :: proc(fc, q: f64) -> Biquad {
	w0 := TAU * fc / TONE_RATE
	cw := math.cos(w0)
	sw := math.sin(w0)
	alpha := sw / (2.0 * q)
	inv_a0 := 1.0 / (1.0 + alpha)
	return Biquad {
		b0 = alpha * inv_a0,
		b1 = 0.0,
		b2 = -alpha * inv_a0,
		a1 = -2.0 * cw * inv_a0,
		a2 = (1.0 - alpha) * inv_a0,
	}
}

@(private)
biquad_step :: proc(f: ^Biquad, x: f64) -> f64 {
	y := f.b0 * x + f.z1
	f.z1 = f.b1 * x - f.a1 * y + f.z2
	f.z2 = f.b2 * x - f.a2 * y
	return y
}

@(private)
next_noise :: proc(state: ^u32) -> f64 {
	x := state^
	x ~= x << 13
	x ~= x >> 17
	x ~= x << 5
	state^ = x
	return f64(x) / 2147483648.0 - 1.0
}

@(private)
strike_env :: proc(t, start, attack, decay: f64) -> f64 {
	if t <= start {
		return 0.0
	}
	dt := t - start
	atk := 1.0
	if dt < attack {
		atk = 0.5 * (1.0 - math.cos(math.PI * dt / attack))
	}
	return atk * math.exp(-dt / decay)
}

@(private)
encode_tone :: proc(
	channels: int,
	samples: []f64,
	target_peak: f64,
	fade_in_frames, fade_out_frames: int,
) -> []byte {
	frames := len(samples) / channels
	for ch in 0 ..< channels {
		sum := 0.0
		for i in 0 ..< frames {
			sum += samples[i * channels + ch]
		}
		mean := sum / f64(frames)
		for i in 0 ..< frames {
			samples[i * channels + ch] -= mean
		}
	}
	for i in 0 ..< min(fade_in_frames, frames) {
		g := 0.5 * (1.0 - math.cos(math.PI * f64(i) / f64(fade_in_frames)))
		for ch in 0 ..< channels {
			samples[i * channels + ch] *= g
		}
	}
	fade_out := min(fade_out_frames, frames)
	for i in 0 ..< fade_out {
		idx := frames - 1 - i
		g := 0.5 * (1.0 - math.cos(math.PI * f64(i) / f64(fade_out)))
		for ch in 0 ..< channels {
			samples[idx * channels + ch] *= g
		}
	}
	peak := 0.0
	for s in samples {
		peak = max(peak, abs(s))
	}
	scale := 0.0
	if peak > 0.0 {
		scale = target_peak / peak
	}
	out := make([]byte, 44 + frames * channels * 2)
	h := header(TONE_RATE, channels, frames)
	copy(out, h[:])
	for s, idx in samples {
		v := clamp(math.round(s * scale * 32767.0), -32767.0, 32767.0)
		le.unchecked_put_u16le(out[44 + 2 * idx:], u16(i16(v)))
	}
	return out
}

@(private = "file")
synth_sub :: proc() -> []byte {
	frames :: 20640 // 0.43 s at 48 kHz
	buf := make([]f64, frames)
	defer delete(buf)
	for i in 0 ..< frames {
		t := f64(i) / TONE_RATE
		// Tight analog pitch settle onto C3 with band-limited additive harmonics.
		phase := TAU * C3_HZ * (t + 0.065 * 0.0075 * (1.0 - math.exp(-t / 0.0075)))
		filt := math.exp(-t / 0.085)
		bite := math.exp(-t / 0.028)
		raw :=
			math.sin(phase) +
			(0.14 + 0.16 * filt) * math.sin(2.0 * phase + 0.15) +
			(0.04 + 0.09 * filt) * math.sin(3.0 * phase + 0.30) +
			0.05 * bite * math.sin(4.0 * phase) +
			0.02 * bite * math.sin(5.0 * phase)
		warm := math.tanh(1.18 * raw) / math.tanh(1.18)
		env := 0.72 * math.exp(-t / 0.55) + 0.28 * math.exp(-t / 0.11)
		buf[i] = warm * env
	}
	return encode_tone(1, buf, 0.82, 192, 5280)
}

@(private = "file")
synth_keys :: proc() -> []byte {
	frames :: 72000 // 1.50 s at 48 kHz
	buf := make([]f64, frames * 2)
	defer delete(buf)
	seed: u32 = 0x4b455953
	hammer_lpf := biquad_lowpass(650.0, 0.8)
	out_lpf_l := biquad_lowpass(10500.0, 0.7071)
	out_lpf_r := biquad_lowpass(10500.0, 0.7071)
	detune :: 0.42
	for i in 0 ..< frames {
		t := f64(i) / TONE_RATE
		// Warm 1:1 FM core anchored at C4 with gentle stereo chorus voices and 7:1 tine bell.
		idx_core := 0.22 + 1.10 * math.exp(-t / 0.19)
		core := math.sin(TAU * C4_HZ * t + idx_core * math.sin(TAU * C4_HZ * t))
		idx_side := 0.18 + 0.75 * math.exp(-t / 0.22)
		fl := C4_HZ - detune
		fr := C4_HZ + detune
		body_l := math.sin(TAU * fl * t + idx_side * math.sin(TAU * fl * t) + 0.25)
		body_r := math.sin(TAU * fr * t + idx_side * math.sin(TAU * fr * t) - 0.25)
		oct_env := math.exp(-t / 0.18)
		oct :=
			oct_env *
			math.sin(
				TAU * 2.0 * C4_HZ * t +
				0.22 * math.exp(-t / 0.09) * math.sin(TAU * 3.0 * C4_HZ * t),
			)
		tine_env := math.exp(-t / 0.065)
		idx_tine := 0.42 * math.exp(-t / 0.045)
		tine_l :=
			tine_env * math.sin(TAU * C4_HZ * t + idx_tine * math.sin(TAU * 7.0 * C4_HZ * t + 0.3))
		tine_r :=
			tine_env * math.sin(TAU * C4_HZ * t + idx_tine * math.sin(TAU * 7.0 * C4_HZ * t - 0.3))
		hammer := biquad_step(&hammer_lpf, next_noise(&seed)) * math.exp(-t / 0.008)
		env := 0.52 * math.exp(-t / 0.38) + 0.48 * math.exp(-t / 0.92)
		trem_depth := 0.06 * (1.0 - math.exp(-t / 0.20))
		trem := math.sin(TAU * 3.1 * t)
		gain_l := 1.0 + trem_depth * trem
		gain_r := 1.0 - trem_depth * trem
		sig_l :=
			((0.64 * core + 0.28 * body_l + 0.14 * oct) * env + 0.22 * tine_l + 0.055 * hammer) *
			gain_l
		sig_r :=
			((0.64 * core + 0.28 * body_r + 0.14 * oct) * env + 0.22 * tine_r + 0.055 * hammer) *
			gain_r
		buf[2 * i] = biquad_step(&out_lpf_l, math.tanh(1.08 * sig_l))
		buf[2 * i + 1] = biquad_step(&out_lpf_r, math.tanh(1.08 * sig_r))
	}
	return encode_tone(2, buf, 0.74, 240, 8640)
}

@(private = "file")
synth_pluck :: proc() -> []byte {
	frames :: 26400 // 0.55 s at 48 kHz
	buf := make([]f64, frames * 2)
	defer delete(buf)
	Mode :: struct {
		ratio, amp, decay, pan: f64,
	}
	modes := [8]Mode {
		{1.000, 0.72, 0.170, 0.00},
		{2.000, 0.38, 0.110, -0.22},
		{3.000, 0.22, 0.072, 0.28},
		{4.000, 0.30, 0.058, -0.34},
		{5.000, 0.14, 0.036, 0.38},
		{6.000, 0.11, 0.025, -0.42},
		{8.000, 0.08, 0.017, 0.45},
		{9.950, 0.06, 0.009, -0.30},
	}
	seed_m: u32 = 0x504c5543
	seed_s: u32 = 0x4b535452
	click_bp_l := biquad_bandpass(2100.0, 2.2)
	click_bp_r := biquad_bandpass(2100.0, 2.2)
	click_lp_l := biquad_lowpass(6500.0, 0.7071)
	click_lp_r := biquad_lowpass(6500.0, 0.7071)
	for i in 0 ..< frames {
		t := f64(i) / TONE_RATE
		base_phase := TAU * C4_HZ * (t + 0.006 * 0.004 * (1.0 - math.exp(-t / 0.004)))
		sum_l, sum_r := 0.0, 0.0
		for m in modes {
			v := m.amp * math.exp(-t / m.decay) * math.sin(m.ratio * base_phase)
			theta := (m.pan + 1.0) * (math.PI * 0.25)
			sum_l += v * math.cos(theta)
			sum_r += v * math.sin(theta)
		}
		nm := next_noise(&seed_m)
		ns := next_noise(&seed_s)
		click_env := math.exp(-t / 0.0032)
		click_l := biquad_step(&click_lp_l, biquad_step(&click_bp_l, nm + 0.15 * ns)) * click_env
		click_r := biquad_step(&click_lp_r, biquad_step(&click_bp_r, nm - 0.15 * ns)) * click_env
		buf[2 * i] = sum_l + 0.24 * click_l
		buf[2 * i + 1] = sum_r + 0.24 * click_r
	}
	return encode_tone(2, buf, 0.80, 72, 3600)
}

@(private = "file")
synth_clap :: proc() -> []byte {
	frames :: 11520 // 0.24 s at 48 kHz
	buf := make([]f64, frames * 2)
	defer delete(buf)
	seed_m: u32 = 0x434c4150
	seed_s: u32 = 0x534c4150
	body_l := biquad_bandpass(1250.0, 1.15)
	body_r := biquad_bandpass(1250.0, 1.15)
	snap_l := biquad_bandpass(2850.0, 1.45)
	snap_r := biquad_bandpass(2850.0, 1.45)
	air_l := biquad_bandpass(5200.0, 1.60)
	air_r := biquad_bandpass(5200.0, 1.60)
	hp_l := biquad_highpass(220.0, 0.7071)
	hp_r := biquad_highpass(220.0, 0.7071)
	lp_l := biquad_lowpass(9200.0, 0.7071)
	lp_r := biquad_lowpass(9200.0, 0.7071)
	Strike :: struct {
		start, attack, decay, gain, pan: f64,
	}
	strikes := [4]Strike {
		{0.0000, 0.0012, 0.0055, 0.80, -0.18},
		{0.0095, 0.0010, 0.0060, 0.90, 0.20},
		{0.0190, 0.0010, 0.0068, 0.95, -0.14},
		{0.0285, 0.0010, 0.0320, 1.00, 0.00},
	}
	for i in 0 ..< frames {
		t := f64(i) / TONE_RATE
		nm := next_noise(&seed_m)
		ns := next_noise(&seed_s)
		xl := nm + 0.38 * ns
		xr := nm - 0.38 * ns
		bl := biquad_step(&body_l, xl)
		br := biquad_step(&body_r, xr)
		sl := biquad_step(&snap_l, xl)
		sr := biquad_step(&snap_r, xr)
		al := biquad_step(&air_l, xl)
		ar := biquad_step(&air_r, xr)
		flam_l, flam_r := 0.0, 0.0
		for st in strikes {
			e := st.gain * strike_env(t, st.start, st.attack, st.decay)
			theta := (st.pan + 1.0) * (math.PI * 0.25)
			flam_l += e * math.cos(theta)
			flam_r += e * math.sin(theta)
		}
		tail := 0.26 * strike_env(t, 0.0285, 0.0040, 0.0680)
		out_l :=
			bl * (0.90 * flam_l + tail) + sl * (0.62 * flam_l + 0.35 * tail) + al * (0.24 * flam_l)
		out_r :=
			br * (0.90 * flam_r + tail) + sr * (0.62 * flam_r + 0.35 * tail) + ar * (0.24 * flam_r)
		buf[2 * i] = math.tanh(1.35 * biquad_step(&lp_l, biquad_step(&hp_l, out_l)))
		buf[2 * i + 1] = math.tanh(1.35 * biquad_step(&lp_r, biquad_step(&hp_r, out_r)))
	}
	return encode_tone(2, buf, 0.78, 48, 1680)
}

@(private = "file")
synth_shaker :: proc() -> []byte {
	frames :: 5280 // 0.11 s at 48 kHz
	buf := make([]f64, frames)
	defer delete(buf)
	seed: u32 = 0x5348414b
	grain_seed: u32 = 0x47524149
	hp := biquad_highpass(3600.0, 0.7071)
	core_bp := biquad_bandpass(6800.0, 1.25)
	air_bp := biquad_bandpass(9800.0, 1.60)
	lp := biquad_lowpass(12500.0, 0.7071)
	grain_lp := biquad_lowpass(320.0, 0.7071)
	for i in 0 ..< frames {
		t := f64(i) / TONE_RATE
		n := biquad_step(&hp, next_noise(&seed))
		tex := 0.72 * biquad_step(&core_bp, n) + 0.45 * biquad_step(&air_bp, n)
		// Swelling bead-throw envelope with subtle deterministic micro-grain flutter.
		u := t / 0.015
		swell := 0.0
		if u > 0.0 {
			swell = math.pow(u, 1.30) * math.exp(1.30 * (1.0 - u))
		}
		grain := biquad_step(&grain_lp, next_noise(&grain_seed))
		ripple :=
			1.0 + 0.18 * math.sin(TAU * 235.0 * t + 0.4) * math.sin(TAU * 410.0 * t) + 0.45 * grain
		env := swell * max(0.35, ripple)
		buf[i] = biquad_step(&lp, tex * env)
	}
	return encode_tone(1, buf, 0.62, 96, 960)
}

// Deterministic 48 kHz PCM16 WAV studio one-shots for starter kits and fixtures.
// Supported kinds: "sub", "keys", "pluck", "clap", "shaker".
studio_tone :: proc(kind: string) -> ([]byte, string) {
	switch kind {
	case "sub":
		return synth_sub(), ""
	case "keys":
		return synth_keys(), ""
	case "pluck":
		return synth_pluck(), ""
	case "clap":
		return synth_clap(), ""
	case "shaker":
		return synth_shaker(), ""
	case:
		return nil, "expected studio tone kind sub, keys, pluck, clap or shaker"
	}
}
