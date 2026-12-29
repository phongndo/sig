// Original Sugar Voltage instrument set. Generated once on project creation,
// then treated like ordinary, independently replaceable stereo WAV files.
package audio

import "core:math"

SUGAR_BPM :: 134

@(private = "file")
cycle :: proc(phase: f64) -> f64 {return math.sin(2 * math.PI * phase)}

// Integrate a band-limited ramp at the source pitch, leaving room for
// upward transposition. Frequency is in cycles per sample.
@(private = "file")
sugar_saw :: proc(phase, step: f64) -> f64 {
	t := phase - math.floor(phase)
	y := t * 2 - 1
	if t < step {x := t / step; y += (x - 1) * (x - 1)}
	if t > 1 - step {x := (t - 1) / step; y -= (x + 1) * (x + 1)}
	return y
}

@(private = "file")
sugar_duck :: proc(t: f64) -> f64 {
	x := clamp((t - 0.015) * 7.6, 0.0, 1.0)
	return x * x * (3 - 2 * x)
}

// Give each sound its own deterministic noise stream.
sugar_sound :: proc(kind: string) -> ([]byte, string) {
	sr :: 48000
	beat :: 60.0 / SUGAR_BPM
	seconds: f64
	switch kind {
	case "drive":
		seconds = .390
	case "snap":
		seconds = .370
	case "chrome":
		seconds = .245
	case "chip":
		seconds = .084
	case "rim":
		seconds = .162
	case "round":
		seconds = .620
	case "prism":
		seconds = 1.18
	case "vowel":
		seconds = .860
	case "crystal":
		seconds = 1.140
	case "laser":
		seconds = .295
	case "lift":
		seconds = 4 * beat
	case "spray":
		seconds = 2.15
	case:
		return nil, "unknown Sugar Voltage sound"
	}
	n := int(seconds * sr + 0.5)
	seed := u32(0xad1377) + u32(n) * 4099
	buf := make([]f64, 2 * n)
	defer delete(buf)
	hp := [2]Biquad{biquad_highpass(6320, .71), biquad_highpass(6240, .71)}
	mid := [2]Biquad{biquad_bandpass(1420, .78), biquad_bandpass(1650, .82)}
	body := [2]Biquad{biquad_bandpass(885, 3.8), biquad_bandpass(930, 4.2)}
	lp := [2]Biquad{biquad_lowpass(5100, .68), biquad_lowpass(5550, .71)}
	air := [2]Biquad{biquad_highpass(660, .71), biquad_highpass(740, .71)}
	smooth: [2]f64
	fundamental :: 261.62556530059863
	phase := 0.0
	for i in 0 ..< n {
		t := f64(i) / sr
		q := t / seconds
		random := next_noise(&seed)
		pair: [2]f64
		switch kind {
		case "drive":
			// Tight kick tuned to F#1, layered click and a short pitch dip.
			p := 46.249 * t + 1.79 * (1 - math.exp(-67 * t)) + .61 * (1 - math.exp(-490 * t))
			thump := cycle(p) + .155 * cycle(2 * p + .05) * math.exp(-17 * t)
			hit := random * .29 * math.exp(-395 * t) + .32 * cycle(p * 3.66) * math.exp(-182 * t)
			v := math.tanh(1.49 * (thump * math.exp(-4.2 * t) + hit)) * math.exp(-105 * t * t * t)
			pair = {v, v}
		case "round":
			// C2 root at MIDI 60. A dry centre sub and folded octave partials
			// keep the hook audible on small laptop speakers.
			p := fundamental * .25 * t + .09 * (1 - math.exp(-175 * t))
			f := math.exp(-13 * t)
			sub := cycle(p)
			reed :=
				cycle(2 * p + .065 + (f + .06) * .17 * cycle(p)) +
				.48 * cycle(3 * p + .07) +
				.2 * cycle(5 * p)
			v :=
				math.tanh(1.32 * sub + (.31 + .48 * f) * reed) *
				(1 - math.exp(-412 * t)) *
				math.exp(-1.28 * t)
			pair = {v, v}
		case "snap":
			for &v, ch in pair {
				tt := max(0, t - f64(ch) * .0016)
				claps :=
					strike_env(tt, 0, .0009, .006) +
					.82 * strike_env(tt, .009, .001, .005) +
					.9 * strike_env(tt, .018, .001, .004) +
					1.02 * strike_env(tt, .027, .0006, .068)
				hiss := random * .65 + .65 * next_noise(&seed)
				crack := biquad_step(&mid[ch], hiss) + .3 * biquad_step(&hp[ch], hiss)
				shell := cycle(t * 184 + .46 * (1 - math.exp(-126 * t))) * math.exp(-36 * t)
				v = math.tanh(2.42 * crack * claps + .67 * shell)
			}
		case "chrome", "chip":
			half_open := kind == "chrome"
			sheet := cycle(3973 * t) * cycle(7032 * t) + .64 * cycle(10370 * t) * cycle(4493 * t)
			for &v, ch in pair {
				hiss := .76 * random + .4 * next_noise(&seed) + .08 * sheet
				s := biquad_step(&hp[ch], hiss)
				env :=
					math.exp(-17 * t) * (.79 + .21 * cycle(23 * t)) if half_open else math.exp(-64 * t)
				v = math.tanh(s * 1.85) * env
			}
		case "rim":
			thin := cycle(727 * t + .2 * cycle(1270 * t)) + .56 * cycle(1377 * t)
			v := (.47 * thin + .42 * random) * math.exp(-47 * t)
			pair = {v, v}
		case "prism":
			// Different phases and detunes on each side, with one shared core.
			p := fundamental * t
			for &v, ch in pair {
				sign := -1.0 if ch == 0 else 1.0
				x := .46 * sugar_saw(p, fundamental / sr)
				x += .33 * sugar_saw(p * (1 + .0041 * sign) + .15, fundamental / sr)
				x += .25 * sugar_saw(p * (1 - .0083 * sign) + .58, fundamental / sr)
				x += .19 * sugar_saw(p * (2 + .0139 * sign) + .35, 2 * fundamental / sr)
				smooth[ch] += (x - smooth[ch]) * (.085 + .37 * math.exp(-17 * t))
				v = math.tanh(smooth[ch] * 2.1) * strike_env(t, 0, .009, .48)
			}
		case "vowel":
			// A falling formant sweep into a narrow, slightly bent digital voice.
			phase +=
				fundamental /
				sr *
				(1 + .008 * cycle(5.31 * t) * sugar_duck(t) - .134 * math.exp(-70 * t))
			for &v, ch in pair {
				p := phase * (1.0 + f64(ch) * .0038)
				pulse := sugar_saw(p, .006) - sugar_saw(p + .31 + .1 * cycle(4 * t), .006)
				vowel := biquad_step(&body[ch], pulse)
				sheen := biquad_step(&mid[ch], pulse)
				bend := math.exp(-13 * t)
				buzz := .29 * cycle(p + .13 * bend * cycle(2 * p))
				x := .22 * pulse + (.72 - .36 * bend) * vowel + .47 * bend * sheen + buzz
				v = biquad_step(&lp[ch], math.tanh(x * 1.74)) * strike_env(t, 0, .007, .53)
			}
		case "crystal":
			for &v, ch in pair {
				p := fundamental * t * (1 + .0028 * f64(ch))
				x := cycle(p + .25 * math.exp(-19 * t) * cycle(3 * p))
				x += .38 * cycle(2.002 * p) + .16 * cycle(6.018 * p) * math.exp(-10 * t)
				v = x * strike_env(t, 0, .003, .21)
			}
		case "laser":
			p := 470 * t + 93 * (1 - math.exp(-27 * t))
			v := cycle(p + .16 * cycle(1.5 * p)) * math.exp(-19 * t)
			pair = {v * (1 - q), v}
		case "lift", "spray":
			for &v, ch in pair {
				hiss := random * .61 + .74 * next_noise(&seed)
				k := .035 + .61 * q * q if kind == "lift" else .38 - .3 * q
				smooth[ch] += k * (hiss - smooth[ch])
				x := biquad_step(&air[ch], smooth[ch])
				if kind == "lift" {v = x * (.21 + .79 * q) * (.82 + .18 * cycle(16 * q))} else {
					p := t / beat
					v =
						x *
						math.exp(-2.55 * t) *
						(.45 + .55 * sugar_duck((p - math.floor(p)) * beat))
				}
			}
		}
		buf[2 * i], buf[2 * i + 1] = pair.x, pair.y
	}
	return encode_tone(2, buf, .93, 9, 480), ""
}
