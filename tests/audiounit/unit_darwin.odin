package audiounit_tests

import au "../../src/audiounit"
import "core:math"
import "core:testing"

@(test)
au_enumerate_apple_effects :: proc(t: ^testing.T) {
	entries: [au.MAX_DISCOVER]au.Entry
	count, total := au.enumerate_effects(entries[:], au.MFR_APPLE)
	testing.expect(t, count > 0 && total >= count)

	found_lpas, found_dely := false, false
	for i in 0 ..< count {
		e := &entries[i]
		testing.expect_value(t, e.desc.type, au.TYPE_EFFECT)
		testing.expect_value(t, e.desc.manufacturer, au.MFR_APPLE)
		testing.expect(t, len(au.entry_name(e)) > 0)
		if e.desc.subtype == au.SUBTYPE_LOWPASS {found_lpas = true}
		if e.desc.subtype == au.SUBTYPE_DELAY {found_dely = true}
	}
	testing.expect(t, found_lpas)
	testing.expect(t, found_dely)

	// Exact subtype filter returns Apple LowPass only.
	one: [4]au.Entry
	n1, t1 := au.enumerate_effects(one[:], au.MFR_APPLE, au.SUBTYPE_LOWPASS)
	testing.expect(t, n1 == 1 && t1 == 1 && one[0].desc.subtype == au.SUBTYPE_LOWPASS)

	// Bounded slice truncates safely without crashing.
	tiny: [1]au.Entry
	nt, _ := au.enumerate_effects(tiny[:], au.MFR_APPLE)
	testing.expect_value(t, nt, 1)

	// Nonexistent descriptor and bad open arguments fail cleanly.
	bad_desc := au.Descriptor{au.TYPE_EFFECT, au.fourcc('z', 'z', 'z', 'z'), au.MFR_APPLE}
	u_bad, st_bad := au.open(bad_desc, 48000, 256, true)
	testing.expect(t, u_bad == nil && st_bad != 0)

	lpas := au.Descriptor{au.TYPE_EFFECT, au.SUBTYPE_LOWPASS, au.MFR_APPLE}
	u_rate, st_rate := au.open(lpas, 0, 256, true)
	testing.expect(t, u_rate == nil && st_rate != 0)
	u_blk, st_blk := au.open(lpas, 48000, au.MAX_BLOCK + 1, true)
	testing.expect(t, u_blk == nil && st_blk != 0)
}

@(private = "file")
sine_rms :: proc(
	t: ^testing.T,
	u: ^au.Unit,
	freq_l, freq_r, rate: f64,
	total_frames, blk: int,
) -> (
	rms_l, rms_r: f64,
) {
	in_l, in_r, out_l, out_r: [512]f32
	sum_l, sum_r: f64
	skip := total_frames / 2 // measure steady-state second half
	measured := 0
	for pos := 0; pos < total_frames; pos += blk {
		n := min(blk, total_frames - pos)
		for i in 0 ..< n {
			phase := 2.0 * math.PI * f64(pos + i) / rate
			in_l[i] = f32(math.sin(phase * freq_l))
			in_r[i] = f32(math.sin(phase * freq_r))
		}
		st := au.render_audio(
			u,
			raw_data(in_l[:]),
			raw_data(in_r[:]),
			raw_data(out_l[:]),
			raw_data(out_r[:]),
			n,
		)
		testing.expect_value(t, st, i32(0))
		for i in 0 ..< n {
			if pos + i >= skip {
				sum_l += f64(out_l[i]) * f64(out_l[i])
				sum_r += f64(out_r[i]) * f64(out_r[i])
				measured += 1
			}
		}
	}
	return math.sqrt(sum_l / f64(measured)), math.sqrt(sum_r / f64(measured))
}

@(test)
au_lowpass_frequency_params_and_inplace :: proc(t: ^testing.T) {
	rate :: 48000.0
	lpas := au.Descriptor{au.TYPE_EFFECT, au.SUBTYPE_LOWPASS, au.MFR_APPLE}
	u, st := au.open(lpas, rate, 512, true)
	testing.expect_value(t, st, i32(0))
	if u == nil {return}
	defer au.close(u)

	// Parameter discovery and raw/normalized roundtrip.
	params: [16]au.Param_Info
	np, pst := au.list_parameters(u, params[:])
	testing.expect(t, pst == 0 && np >= 2)
	cutoff_idx := -1
	for i in 0 ..< np {
		if params[i].id == 0 {cutoff_idx = i}
	}
	testing.expect(t, cutoff_idx >= 0)
	if cutoff_idx >= 0 {
		ci := &params[cutoff_idx]
		testing.expect(t, ci.readable && ci.writable && len(au.param_name(ci)) > 0)
		testing.expect_value(t, au.set_param_normalized(u, ci, 0.5), i32(0))
		got_norm, nst := au.get_param_normalized(u, ci)
		testing.expect(t, nst == 0 && abs(got_norm - 0.5) < 0.01)
	}

	// Set cutoff = 300 Hz, resonance = 0 dB.
	testing.expect_value(t, au.set_param(u, 0, 300.0), i32(0))
	testing.expect_value(t, au.set_param(u, 1, 0.0), i32(0))
	got_cut, cst := au.get_param(u, 0)
	testing.expect(t, cst == 0 && abs(got_cut - 300.0) < 1.0)

	// Latency & tail queries return valid non-negative values.
	lat_s, _ := au.latency_seconds(u)
	tail_s, _ := au.tail_seconds(u)
	testing.expect(
		t,
		lat_s >= 0 && tail_s >= 0 && au.latency_frames(u) >= 0 && au.tail_frames(u) >= 0,
	)

	// Frequency response: 100 Hz (L) passes cleanly while 6000 Hz (R) is strongly attenuated.
	rms_low, rms_high := sine_rms(t, u, 100.0, 6000.0, rate, 4096, 256)
	testing.expectf(t, rms_low > 0.5, "expected 100Hz passband rms > 0.5, got %f", rms_low)
	testing.expectf(
		t,
		rms_high < rms_low * 0.05,
		"expected >26dB attenuation at 6kHz (low=%f high=%f)",
		rms_low,
		rms_high,
	)

	// Bounds checks in contextless render_audio.
	buf: [512]f32
	testing.expect(
		t,
		au.render_audio(
			u,
			raw_data(buf[:]),
			raw_data(buf[:]),
			raw_data(buf[:]),
			raw_data(buf[:]),
			0,
		) !=
		0,
	)
	testing.expect(
		t,
		au.render_audio(
			u,
			raw_data(buf[:]),
			raw_data(buf[:]),
			raw_data(buf[:]),
			raw_data(buf[:]),
			513,
		) !=
		0,
	)

	// In-place render matches out-of-place render after reset.
	in_l, in_r, out_l, out_r, ip_l, ip_r: [256]f32
	for i in 0 ..< 256 {
		in_l[i] = f32(math.sin(2.0 * math.PI * 180.0 * f64(i) / rate))
		in_r[i] = f32(math.cos(2.0 * math.PI * 220.0 * f64(i) / rate))
		ip_l[i], ip_r[i] = in_l[i], in_r[i]
	}
	testing.expect_value(t, au.reset(u), i32(0))
	testing.expect_value(
		t,
		au.render_audio(
			u,
			raw_data(in_l[:]),
			raw_data(in_r[:]),
			raw_data(out_l[:]),
			raw_data(out_r[:]),
			256,
		),
		i32(0),
	)
	testing.expect_value(t, au.reset(u), i32(0))
	testing.expect_value(
		t,
		au.render_audio(
			u,
			raw_data(ip_l[:]),
			raw_data(ip_r[:]),
			raw_data(ip_l[:]),
			raw_data(ip_r[:]),
			256,
		),
		i32(0),
	)
	for i in 0 ..< 256 {
		testing.expect(t, abs(out_l[i] - ip_l[i]) < 1e-6 && abs(out_r[i] - ip_r[i]) < 1e-6)
	}
}

@(test)
au_delay_impulse_sample_frames_and_reset :: proc(t: ^testing.T) {
	rate :: 48000.0
	dely := au.Descriptor{au.TYPE_EFFECT, au.SUBTYPE_DELAY, au.MFR_APPLE}
	u, st := au.open(dely, rate, 512, true)
	testing.expect_value(t, st, i32(0))
	if u == nil {return}
	defer au.close(u)

	// Wet/Dry = 100%, DelayTime = 0.010s (480 frames @ 48kHz), Feedback = 0%, LoPass = 20kHz.
	testing.expect_value(t, au.set_param(u, 0, 100.0), i32(0))
	testing.expect_value(t, au.set_param(u, 1, 0.010), i32(0))
	testing.expect_value(t, au.set_param(u, 2, 0.0), i32(0))
	testing.expect_value(t, au.set_param(u, 3, 20000.0), i32(0))
	testing.expect_value(t, au.reset(u), i32(0))

	// Render a unit impulse at frame 0 across 1536 frames in 128-frame blocks.
	total :: 1536
	blk :: 128
	in_l, in_r, out_l, out_r: [blk]f32
	peak_idx, peak_val := -1, f32(0)
	early_peak := f32(0)
	for pos := 0; pos < total; pos += blk {
		for i in 0 ..< blk {in_l[i] = 0; in_r[i] = 0}
		if pos == 0 {in_l[0] = 1.0; in_r[0] = -1.0}
		rst := au.render_audio(
			u,
			raw_data(in_l[:]),
			raw_data(in_r[:]),
			raw_data(out_l[:]),
			raw_data(out_r[:]),
			blk,
		)
		testing.expect_value(t, rst, i32(0))
		for i in 0 ..< blk {
			frame := pos + i
			v := abs(out_l[i])
			if frame < 450 && v > early_peak {early_peak = v}
			if v > peak_val {peak_val = v; peak_idx = frame}
		}
	}
	testing.expectf(t, early_peak < 1e-4, "expected silence before delay, got %f", early_peak)
	testing.expectf(
		t,
		peak_val > 0.5 && abs(peak_idx - 480) <= 4,
		"expected impulse near frame 480, got frame=%d val=%f",
		peak_idx,
		peak_val,
	)
	testing.expect_value(t, u.sample_time, f64(total))

	// Reset flushes delay line and resets sample_time to 0.
	testing.expect_value(t, au.set_param(u, 2, 80.0), i32(0)) // high feedback
	for i in 0 ..< blk {in_l[i] = 0; in_r[i] = 0}
	in_l[0] = 1.0
	_ = au.render_audio(
		u,
		raw_data(in_l[:]),
		raw_data(in_r[:]),
		raw_data(out_l[:]),
		raw_data(out_r[:]),
		blk,
	)
	testing.expect_value(t, au.reset(u), i32(0))
	testing.expect_value(t, u.sample_time, 0.0)

	in_l[0] = 0
	flush_peak := f32(0)
	for _ in 0 ..< 8 {
		_ = au.render_audio(
			u,
			raw_data(in_l[:]),
			raw_data(in_r[:]),
			raw_data(out_l[:]),
			raw_data(out_r[:]),
			blk,
		)
		for i in 0 ..< blk {flush_peak = max(flush_peak, abs(out_l[i]))}
	}
	testing.expectf(t, flush_peak < 1e-6, "expected flushed delay after reset, got %f", flush_peak)

	// Toggle offline mode cleanly.
	_ = au.set_offline(u, false)
	_ = au.set_offline(u, true)
}
