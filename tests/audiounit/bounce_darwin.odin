package audiounit_tests

import "../../src/audio"
import au "../../src/audiounit"
import "../../src/files"
import le "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:os"
import "core:testing"

@(private = "file")
make_pcm16_wav :: proc(rate, channels, frames: int, fill: proc(frame, ch: int) -> f64) -> []byte {
	stride := channels * 2
	out := make([]byte, 44 + frames * stride)
	copy(out[:], "RIFF")
	le.unchecked_put_u32le(out[4:], u32(36 + frames * stride))
	copy(out[8:], "WAVEfmt ")
	le.unchecked_put_u32le(out[16:], 16)
	le.unchecked_put_u16le(out[20:], 1)
	le.unchecked_put_u16le(out[22:], u16(channels))
	le.unchecked_put_u32le(out[24:], u32(rate))
	le.unchecked_put_u32le(out[28:], u32(rate * stride))
	le.unchecked_put_u16le(out[32:], u16(stride))
	le.unchecked_put_u16le(out[34:], 16)
	copy(out[36:], "data")
	le.unchecked_put_u32le(out[40:], u32(frames * stride))
	for f in 0 ..< frames {
		for ch in 0 ..< channels {
			x := fill(f, ch)
			q := i16(clamp(math.round(x * 32768.0), -32768.0, 32767.0))
			le.unchecked_put_u16le(out[44 + f * stride + ch * 2:], u16(q))
		}
	}
	return out
}

@(test)
au_bounce_lowpass_and_no_overwrite :: proc(t: ^testing.T) {
	tmp, mk_err := os.mkdir_temp("", "sig-au-lp-*", context.allocator)
	testing.expect(t, mk_err == nil)
	defer delete(tmp)
	defer os.remove_all(tmp)

	src := fmt.aprintf("%s/in.wav", tmp)
	dst := fmt.aprintf("%s/out.wav", tmp)
	defer delete(src)
	defer delete(dst)

	// Stereo 48 kHz: 100 Hz on L (passband), 6000 Hz on R (stopband).
	in_wav := make_pcm16_wav(48000, 2, 4096, proc(f, ch: int) -> f64 {
		freq := 100.0 if ch == 0 else 6000.0
		return 0.75 * math.sin(2.0 * math.PI * freq * f64(f) / 48000.0)
	})
	defer delete(in_wav)
	testing.expect_value(t, files.publish(src, in_wav), "")

	params := []au.Setting{{0, 300.0}, {1, 0.0}}
	rep, err := au.bounce(src, dst, au.MFR_APPLE, au.SUBTYPE_LOWPASS, params)
	testing.expect_value(t, err, "")
	testing.expect_value(t, rep.manufacturer, au.MFR_APPLE)
	testing.expect_value(t, rep.subtype, au.SUBTYPE_LOWPASS)
	testing.expect_value(t, rep.rate, 48000)
	testing.expect_value(t, rep.input_frames, 4096)
	testing.expect(t, rep.rendered_frames >= 4096)
	testing.expect_value(t, rep.tail_cap_sec, au.BOUNCE_MAX_TAIL_SECONDS)
	testing.expect(t, rep.peak > 0.3 && rep.peak <= 1.0 && rep.clipped_frames == 0)

	out_bytes, rerr := files.read(dst, 16 << 20)
	testing.expect_value(t, rerr, "")
	defer delete(out_bytes)
	testing.expect_value(t, audio.validate(out_bytes), "")
	frames, ferr := audio.source_frames(out_bytes)
	testing.expect(t, ferr == "" && frames == rep.rendered_frames)

	// Measure steady-state second half of input region.
	sum_l, sum_r: f64
	for f in 2048 ..< 4096 {
		l := f64(i16(le.unchecked_get_u16le(out_bytes[44 + f * 4:]))) / 32768.0
		r := f64(i16(le.unchecked_get_u16le(out_bytes[44 + f * 4 + 2:]))) / 32768.0
		sum_l += l * l
		sum_r += r * r
	}
	rms_l := math.sqrt(sum_l / 2048.0)
	rms_r := math.sqrt(sum_r / 2048.0)
	testing.expectf(t, rms_l > 0.35, "expected 100Hz passband rms > 0.35, got %f", rms_l)
	testing.expectf(
		t,
		rms_r < rms_l * 0.05,
		"expected >26dB 6kHz attenuation (l=%f r=%f)",
		rms_l,
		rms_r,
	)

	// Refuses to overwrite existing destination and preserves original file bytes.
	_, dup_err := au.bounce(src, dst, au.MFR_APPLE, au.SUBTYPE_LOWPASS, params)
	testing.expect(t, dup_err != "")
	after_bytes, aerr := files.read(dst, 16 << 20)
	testing.expect_value(t, aerr, "")
	defer delete(after_bytes)
	testing.expect_value(t, string(out_bytes), string(after_bytes))
}

@(test)
au_bounce_delay_mono_impulse_and_tail :: proc(t: ^testing.T) {
	tmp, mk_err := os.mkdir_temp("", "sig-au-dly-*", context.allocator)
	testing.expect(t, mk_err == nil)
	defer delete(tmp)
	defer os.remove_all(tmp)

	src := fmt.aprintf("%s/imp.wav", tmp)
	dst := fmt.aprintf("%s/dly.wav", tmp)
	defer delete(src)
	defer delete(dst)

	// Mono 48 kHz impulse at frame 0 -> bounced to stereo with 10ms (480-frame) wet delay.
	in_wav := make_pcm16_wav(48000, 1, 2048, proc(f, ch: int) -> f64 {
		_ = ch
		return 0.75 if f == 0 else 0.0
	})
	defer delete(in_wav)
	testing.expect_value(t, files.publish(src, in_wav), "")

	params := []au.Setting{{0, 100.0}, {1, 0.010}, {2, 0.0}, {3, 20000.0}}
	rep, err := au.bounce(src, dst, au.MFR_APPLE, au.SUBTYPE_DELAY, params)
	testing.expect_value(t, err, "")
	testing.expect_value(t, rep.input_frames, 2048)
	testing.expect_value(t, rep.rendered_frames, rep.input_frames + rep.tail_frames)
	testing.expect(
		t,
		rep.tail_frames >= 0 && rep.tail_frames <= int(au.BOUNCE_MAX_TAIL_SECONDS * 48000),
	)
	testing.expect(t, rep.peak > 0.3)

	out_bytes, rerr := files.read(dst, 16 << 20)
	testing.expect_value(t, rerr, "")
	defer delete(out_bytes)
	testing.expect_value(t, audio.validate(out_bytes), "")

	peak_idx := -1
	peak_l, peak_r, early := 0.0, 0.0, 0.0
	check_n := min(rep.rendered_frames, 1536)
	for f in 0 ..< check_n {
		l := abs(f64(i16(le.unchecked_get_u16le(out_bytes[44 + f * 4:])))) / 32768.0
		r := abs(f64(i16(le.unchecked_get_u16le(out_bytes[44 + f * 4 + 2:])))) / 32768.0
		if f < 450 {early = max(early, l, r)}
		if l > peak_l {peak_l = l; peak_r = r; peak_idx = f}
	}
	testing.expectf(t, early < 1e-3, "expected early silence, got %f", early)
	testing.expectf(
		t,
		abs(peak_idx - 480) <= 4 && peak_l > 0.3 && peak_r > 0.3,
		"expected stereo peak near 480, got idx=%d l=%f r=%f",
		peak_idx,
		peak_l,
		peak_r,
	)
}

@(test)
au_bounce_validation_errors :: proc(t: ^testing.T) {
	tmp, mk_err := os.mkdir_temp("", "sig-au-err-*", context.allocator)
	testing.expect(t, mk_err == nil)
	defer delete(tmp)
	defer os.remove_all(tmp)

	bad_wav := fmt.aprintf("%s/bad.wav", tmp)
	good_wav := fmt.aprintf("%s/good.wav", tmp)
	dst := fmt.aprintf("%s/out.wav", tmp)
	defer delete(bad_wav)
	defer delete(good_wav)
	defer delete(dst)

	testing.expect_value(t, files.publish(bad_wav, transmute([]byte)string("NOT_A_WAV")), "")
	ok_wav := make_pcm16_wav(48000, 1, 256, proc(f, ch: int) -> f64 {return 0})
	defer delete(ok_wav)
	testing.expect_value(t, files.publish(good_wav, ok_wav), "")

	// Malformed WAV, missing input, empty dest, nonexistent AU, NaN param, too many params.
	_, e1 := au.bounce(bad_wav, dst, au.MFR_APPLE, au.SUBTYPE_LOWPASS, nil)
	_, e2 := au.bounce(
		fmt.tprintf("%s/missing.wav", tmp),
		dst,
		au.MFR_APPLE,
		au.SUBTYPE_LOWPASS,
		nil,
	)
	defer delete(e2)
	_, e3 := au.bounce(good_wav, "", au.MFR_APPLE, au.SUBTYPE_LOWPASS, nil)
	_, e4 := au.bounce(good_wav, dst, au.MFR_APPLE, au.fourcc('z', 'z', 'z', 'z'), nil)
	_, e5 := au.bounce(
		good_wav,
		dst,
		au.MFR_APPLE,
		au.SUBTYPE_LOWPASS,
		[]au.Setting{{0, math.nan_f32()}},
	)
	too_many := make([]au.Setting, au.MAX_PARAMS + 1)
	defer delete(too_many)
	_, e6 := au.bounce(good_wav, dst, au.MFR_APPLE, au.SUBTYPE_LOWPASS, too_many)

	testing.expect(t, e1 != "" && e2 != "" && e3 != "" && e4 != "" && e5 != "" && e6 != "")
	testing.expect(t, !os.exists(dst))
}
