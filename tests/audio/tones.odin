package audio_tests

import "../../src/audio"
import le "core:encoding/endian"
import "core:math"
import "core:slice"
import "core:testing"

@(private = "file")
read_pcm16 :: proc(wav: []byte) -> []f64 {
	samples := (len(wav) - 44) / 2
	out := make([]f64, samples)
	for i in 0 ..< samples {
		s := i16(le.unchecked_get_u16le(wav[44 + 2 * i:]))
		out[i] = f64(s) / 32768.0
	}
	return out
}

@(private = "file")
segment_rms :: proc(samples: []f64, channels, start_frame, end_frame: int) -> f64 {
	sum := 0.0
	count := (end_frame - start_frame) * channels
	for f in start_frame ..< end_frame {
		for ch in 0 ..< channels {
			v := samples[f * channels + ch]
			sum += v * v
		}
	}
	return math.sqrt(sum / f64(max(count, 1)))
}

@(private = "file")
tone_mag :: proc(samples: []f64, channels, start_frame, end_frame: int, freq_hz: f64) -> f64 {
	re, im := 0.0, 0.0
	n := end_frame - start_frame
	for i in 0 ..< n {
		f := start_frame + i
		v := 0.0
		for ch in 0 ..< channels {
			v += samples[f * channels + ch]
		}
		v /= f64(channels)
		// Hann window to avoid spectral leakage across short slices.
		w := 0.5 * (1.0 - math.cos(2.0 * math.PI * f64(i) / f64(max(n - 1, 1))))
		ang := 2.0 * math.PI * freq_hz * f64(i) / 48000.0
		re += v * w * math.cos(ang)
		im -= v * w * math.sin(ang)
	}
	return math.sqrt(re * re + im * im) / f64(max(n, 1))
}

@(test)
studio_tones_format_and_repeatability :: proc(t: ^testing.T) {
	Spec :: struct {
		kind:     string,
		channels: int,
		frames:   int,
	}
	specs := [5]Spec {
		{"sub", 1, 20640},
		{"keys", 2, 72000},
		{"pluck", 2, 26400},
		{"clap", 2, 11520},
		{"shaker", 1, 5280},
	}
	for spec in specs {
		a, err := audio.studio_tone(spec.kind)
		defer delete(a)
		if !testing.expect_value(t, err, "") {return}
		testing.expect_value(t, audio.validate(a), "")
		b, err_b := audio.studio_tone(spec.kind)
		defer delete(b)
		testing.expect_value(t, err_b, "")
		testing.expectf(t, slice.equal(a, b), "%s must be deterministic", spec.kind)

		stride := spec.channels * 2
		data_bytes := spec.frames * stride
		testing.expect_value(t, len(a), 44 + data_bytes)
		testing.expect(t, string(a[:4]) == "RIFF" && string(a[8:16]) == "WAVEfmt ")
		testing.expect_value(t, int(le.unchecked_get_u32le(a[4:])), len(a) - 8)
		testing.expect_value(t, le.unchecked_get_u32le(a[16:]), u32(16))
		testing.expect_value(t, le.unchecked_get_u16le(a[20:]), u16(1))
		testing.expect_value(t, int(le.unchecked_get_u16le(a[22:])), spec.channels)
		testing.expect_value(t, le.unchecked_get_u32le(a[24:]), u32(48000))
		testing.expect_value(t, int(le.unchecked_get_u32le(a[28:])), 48000 * stride)
		testing.expect_value(t, int(le.unchecked_get_u16le(a[32:])), stride)
		testing.expect_value(t, le.unchecked_get_u16le(a[34:]), u16(16))
		testing.expect(t, string(a[36:40]) == "data")
		testing.expect_value(t, int(le.unchecked_get_u32le(a[40:])), data_bytes)
	}
	for bad in ([4]string{"", "kick", "piano", "SUB"}) {
		out, err := audio.studio_tone(bad)
		defer delete(out)
		testing.expect(t, out == nil)
		testing.expect(t, err != "")
	}
}

@(test)
studio_tones_envelopes_headroom_and_stereo :: proc(t: ^testing.T) {
	Spec :: struct {
		kind:     string,
		channels: int,
		min_peak: f64,
		max_peak: f64,
	}
	specs := [5]Spec {
		{"sub", 1, 0.78, 0.86},
		{"keys", 2, 0.70, 0.78},
		{"pluck", 2, 0.76, 0.84},
		{"clap", 2, 0.74, 0.82},
		{"shaker", 1, 0.58, 0.66},
	}
	for spec in specs {
		wav, err := audio.studio_tone(spec.kind)
		defer delete(wav)
		if !testing.expect_value(t, err, "") {return}
		samples := read_pcm16(wav)
		defer delete(samples)
		frames := len(samples) / spec.channels

		// Exact zero endpoints prevent clicks when triggered or sliced.
		for ch in 0 ..< spec.channels {
			testing.expectf(t, samples[ch] == 0.0, "%s ch %d start must be 0", spec.kind, ch)
			testing.expectf(
				t,
				samples[(frames - 1) * spec.channels + ch] == 0.0,
				"%s ch %d end must be 0",
				spec.kind,
				ch,
			)
		}

		// Headroom, no clipping, negligible DC offset.
		peak := 0.0
		for ch in 0 ..< spec.channels {
			sum := 0.0
			for f in 0 ..< frames {
				v := samples[f * spec.channels + ch]
				peak = max(peak, abs(v))
				sum += v
			}
			mean := abs(sum / f64(frames))
			testing.expectf(
				t,
				mean < 0.005,
				"%s ch %d DC offset too large: %f",
				spec.kind,
				ch,
				mean,
			)
		}
		testing.expectf(
			t,
			peak >= spec.min_peak && peak <= spec.max_peak,
			"%s peak %f outside [%f, %f]",
			spec.kind,
			peak,
			spec.min_peak,
			spec.max_peak,
		)
		testing.expect(t, peak < 0.99)

		// Tail fade: final 5 ms must be quiet relative to main body.
		tail_rms := segment_rms(samples, spec.channels, frames - 240, frames)
		testing.expectf(t, tail_rms < 0.015, "%s tail RMS too loud: %f", spec.kind, tail_rms)

		// Stereo tones must have real stereo image while staying mono-compatible.
		if spec.channels == 2 {
			mid_sq, side_sq := 0.0, 0.0
			for f in 0 ..< frames {
				l := samples[2 * f]
				r := samples[2 * f + 1]
				m := 0.5 * (l + r)
				s := 0.5 * (l - r)
				mid_sq += m * m
				side_sq += s * s
			}
			testing.expectf(
				t,
				side_sq > 1e-4 * mid_sq,
				"%s stereo side energy too small",
				spec.kind,
			)
			testing.expectf(t, mid_sq > side_sq, "%s must remain mono-compatible", spec.kind)
		}
	}

	// Verify distinct envelope contours for each sound class.
	{
		wav, _ := audio.studio_tone("sub")
		defer delete(wav)
		s := read_pcm16(wav)
		defer delete(s)
		head := segment_rms(s, 1, 240, 4800)
		mid := segment_rms(s, 1, 7200, 14400)
		tail := segment_rms(s, 1, 16800, 20640)
		testing.expect(t, head > mid && mid > tail)
	}
	{
		wav, _ := audio.studio_tone("keys")
		defer delete(wav)
		s := read_pcm16(wav)
		defer delete(s)
		early := segment_rms(s, 2, 240, 12000)
		mid := segment_rms(s, 2, 24000, 42000)
		late := segment_rms(s, 2, 54000, 72000)
		testing.expect(t, early > mid && mid > late)
	}
	{
		wav, _ := audio.studio_tone("pluck")
		defer delete(wav)
		s := read_pcm16(wav)
		defer delete(s)
		attack := segment_rms(s, 2, 48, 2400)
		decay := segment_rms(s, 2, 4800, 12000)
		tail := segment_rms(s, 2, 19200, 26400)
		testing.expect(t, attack > decay && decay > tail)
	}
	{
		wav, _ := audio.studio_tone("clap")
		defer delete(wav)
		s := read_pcm16(wav)
		defer delete(s)
		// Layered flam onset builds energy before the tight decay tail.
		flam_zone := segment_rms(s, 2, 0, 2400)
		late_tail := segment_rms(s, 2, 7200, 11520)
		testing.expect(t, flam_zone > late_tail * 2.5)
	}
	{
		wav, _ := audio.studio_tone("shaker")
		defer delete(wav)
		s := read_pcm16(wav)
		defer delete(s)
		// Shaker swells cleanly rather than starting at an instant hard peak.
		ramp := segment_rms(s, 1, 0, 240)
		crest := segment_rms(s, 1, 480, 1680)
		tail := segment_rms(s, 1, 3600, 5280)
		testing.expect(t, crest > ramp * 1.5 && crest > tail * 3.0)
	}
}

@(test)
studio_tones_pitch_and_low_aliasing :: proc(t: ^testing.T) {
	c3 :: 130.8127826502993
	c4 :: 261.6255653005986
	semitone :: 1.0594630943592953

	// Sub: centered on C3, warm low harmonics, negligible upper-band energy.
	{
		wav, _ := audio.studio_tone("sub")
		defer delete(wav)
		s := read_pcm16(wav)
		defer delete(s)
		f0 := tone_mag(s, 1, 1440, 15840, c3)
		lo := tone_mag(s, 1, 1440, 15840, c3 / semitone)
		hi := tone_mag(s, 1, 1440, 15840, c3 * semitone)
		hf := tone_mag(s, 1, 1440, 15840, 12000.0)
		testing.expect(t, f0 > lo * 4.0 && f0 > hi * 4.0)
		testing.expect(t, hf < f0 * 0.005)
	}
	// Keys: centered on C4, soft FM harmonics, clean below Nyquist.
	{
		wav, _ := audio.studio_tone("keys")
		defer delete(wav)
		s := read_pcm16(wav)
		defer delete(s)
		f0 := tone_mag(s, 2, 1440, 30240, c4)
		lo := tone_mag(s, 2, 1440, 30240, c4 / semitone)
		hi := tone_mag(s, 2, 1440, 30240, c4 * semitone)
		nyq := tone_mag(s, 2, 0, 12000, 18000.0)
		testing.expect(t, f0 > lo * 4.0 && f0 > hi * 4.0)
		testing.expect(t, nyq < f0 * 0.01)
	}
	// Pluck: centered on C4 with bright tuned bar overtones, low Nyquist energy.
	{
		wav, _ := audio.studio_tone("pluck")
		defer delete(wav)
		s := read_pcm16(wav)
		defer delete(s)
		f0 := tone_mag(s, 2, 480, 14880, c4)
		lo := tone_mag(s, 2, 480, 14880, c4 / semitone)
		hi := tone_mag(s, 2, 480, 14880, c4 * semitone)
		h4 := tone_mag(s, 2, 0, 4800, 4.0 * c4)
		nyq := tone_mag(s, 2, 0, 4800, 18000.0)
		testing.expect(t, f0 > lo * 4.0 && f0 > hi * 4.0)
		testing.expect(t, h4 > f0 * 0.15)
		testing.expect(t, nyq < f0 * 0.01)
	}
	// Clap: mid-band snap energy dominates sub-bass and near-Nyquist.
	{
		wav, _ := audio.studio_tone("clap")
		defer delete(wav)
		s := read_pcm16(wav)
		defer delete(s)
		mid_e := tone_mag(s, 2, 0, 4800, 1300.0) + tone_mag(s, 2, 0, 4800, 2600.0)
		low_e := tone_mag(s, 2, 0, 4800, 80.0)
		nyq_e := tone_mag(s, 2, 0, 4800, 20000.0)
		testing.expect(t, mid_e > low_e * 4.0)
		testing.expect(t, mid_e > nyq_e * 4.0)
	}
	// Shaker: bright high-frequency texture with very low bass and clean Nyquist rolloff.
	{
		wav, _ := audio.studio_tone("shaker")
		defer delete(wav)
		s := read_pcm16(wav)
		defer delete(s)
		hi_e := tone_mag(s, 1, 240, 3600, 6800.0) + tone_mag(s, 1, 240, 3600, 9600.0)
		low_e := tone_mag(s, 1, 240, 3600, 400.0)
		nyq_e := tone_mag(s, 1, 240, 3600, 21000.0)
		testing.expect(t, hi_e > low_e * 5.0)
		testing.expect(t, hi_e > nyq_e * 2.5)
	}
}
