package audio_tests

import "../../src/audio"
import le "core:encoding/endian"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

@(private = "file")
pcm16_wav :: proc(rate, channels: int, samples: []i16) -> []byte {
	assert(channels == 1 || channels == 2)
	assert(len(samples) % channels == 0)
	frames := len(samples) / channels
	stride := channels * 2
	data := make([]byte, 44 + frames * stride)
	copy(data[:4], "RIFF")
	le.unchecked_put_u32le(data[4:], u32(36 + frames * stride))
	copy(data[8:16], "WAVEfmt ")
	le.unchecked_put_u32le(data[16:], 16)
	le.unchecked_put_u16le(data[20:], 1)
	le.unchecked_put_u16le(data[22:], u16(channels))
	le.unchecked_put_u32le(data[24:], u32(rate))
	le.unchecked_put_u32le(data[28:], u32(rate * stride))
	le.unchecked_put_u16le(data[32:], u16(stride))
	le.unchecked_put_u16le(data[34:], 16)
	copy(data[36:40], "data")
	le.unchecked_put_u32le(data[40:], u32(frames * stride))
	for s, i in samples {
		le.unchecked_put_u16le(data[44 + 2 * i:], u16(s))
	}
	return data
}

@(private = "file")
asset_bundle :: proc(t: ^testing.T, id: string, raw: []byte) -> string {
	dir, err := os.mkdir_temp("", "sig preview test-*", context.allocator)
	assert(err == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", dir)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/%s.wav", dir, id), raw) == nil)
	return dir
}

@(test)
waveform_fixture_and_bounds :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	raw := audio.fixture()
	root := asset_bundle(t, "pulse", raw)
	defer os.remove_all(root)

	// Waveform must use its own temporary arena and never allocate from caller allocators.
	w: audio.Waveform
	err: string
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		w, err = audio.waveform(root, "pulse")
	}
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(t, w.rate, 48000)
	testing.expect_value(t, w.frames, 2400)
	testing.expect_value(t, w.peak, f32(0.5))

	// Independently verify every bin against the raw PCM16 fixture bytes.
	n := 2400
	for b in 0 ..< len(w.low) {
		start := b * n / len(w.low)
		end := (b + 1) * n / len(w.low)
		want_lo := f32(i16(le.unchecked_get_u16le(raw[44 + 2 * start:]))) / 32768
		want_hi := want_lo
		for i in start + 1 ..< end {
			v := f32(i16(le.unchecked_get_u16le(raw[44 + 2 * i:]))) / 32768
			want_lo = min(want_lo, v)
			want_hi = max(want_hi, v)
		}
		if !testing.expect_value(t, w.low[b], want_lo) {return}
		if !testing.expect_value(t, w.high[b], want_hi) {return}
	}
}

@(test)
waveform_stereo_and_short_samples :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// 1-frame stereo sample with asymmetric L/R: (-1.0, +0.5).
	one_stereo := pcm16_wav(44100, 2, []i16{-32768, 16384})
	root := asset_bundle(t, "one", one_stereo)
	defer os.remove_all(root)

	w1, err1 := audio.waveform(root, "one")
	if !testing.expect_value(t, err1, "") {return}
	testing.expect_value(t, w1.rate, 44100)
	testing.expect_value(t, w1.frames, 1)
	testing.expect_value(t, w1.peak, f32(1.0))
	for b in 0 ..< len(w1.low) {
		if !testing.expect_value(t, w1.low[b], f32(-1.0)) {return}
		if !testing.expect_value(t, w1.high[b], f32(0.5)) {return}
	}

	// 2-frame positive-only stereo sample: verifies real min/max (not forced to 0)
	// and ensures the trailing interpolation sentinel is never included.
	pos_only := pcm16_wav(48000, 2, []i16{8192, 16384, 4096, 24576})
	testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/assets/pos.wav", root), pos_only) == nil,
	)
	w2, err2 := audio.waveform(root, "pos")
	if !testing.expect_value(t, err2, "") {return}
	testing.expect_value(t, w2.frames, 2)
	testing.expect_value(t, w2.peak, f32(0.75))
	for b in 0 ..< 512 {
		if !testing.expect_value(t, w2.low[b], f32(0.25)) {return}
		if !testing.expect_value(t, w2.high[b], f32(0.5)) {return}
	}
	for b in 512 ..< 1024 {
		if !testing.expect_value(t, w2.low[b], f32(0.125)) {return}
		if !testing.expect_value(t, w2.high[b], f32(0.75)) {return}
	}

	// Negative-only long sample (>1024 frames): last bin must not be dragged up to 0 by sentinel.
	neg_samples := make([]i16, 2048)
	for &s in neg_samples {
		s = -16384
	}
	neg_samples[10] = -24576
	neg_samples[2047] = -8192
	neg_wav := pcm16_wav(48000, 1, neg_samples)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/neg.wav", root), neg_wav) == nil)
	w3, err3 := audio.waveform(root, "neg")
	if !testing.expect_value(t, err3, "") {return}
	testing.expect_value(t, w3.frames, 2048)
	testing.expect_value(t, w3.peak, f32(0.75))
	testing.expect_value(t, w3.low[5], f32(-0.75))
	testing.expect_value(t, w3.high[5], f32(-0.5))
	testing.expect_value(t, w3.low[1023], f32(-0.5))
	testing.expect_value(t, w3.high[1023], f32(-0.25))
}

@(test)
audition_oneshot_pitch_and_length :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	raw := audio.fixture()
	root := asset_bundle(t, "pulse", raw)
	defer os.remove_all(root)

	// One-shot at key 60 and matching rate matches source exactly with no trailing silence.
	plan, err := audio.audition(root, "pulse", 60, 48000)
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(t, plan.rate, 48000)
	testing.expect_value(t, plan.voices, 1)
	testing.expect_value(t, plan.frames, 2400)
	testing.expect_value(t, plan.length, 2400)

	// No files created in root (only assets directory should exist).
	entries, read_err := os.read_all_directory_by_path(root, context.allocator)
	testing.expect(t, read_err == nil)
	testing.expect_value(t, len(entries), 1)
	if len(entries) == 1 {
		testing.expect_value(t, entries[0].name, "assets")
	}

	// Plan owns its decoded data in caller arena and survives removing the WAV file.
	testing.expect(t, os.remove(fmt.aprintf("%s/assets/pulse.wav", root)) == nil)
	out := make([][2]f32, 2410)
	cursor: audio.Cursor
	audio.process(plan, &cursor, out, false)
	testing.expect_value(t, cursor.frame, 2400)
	for i in 0 ..< 2400 {
		want := f32(i16(le.unchecked_get_u16le(raw[44 + 2 * i:]))) / 32768
		if !testing.expect_value(t, out[i], [2]f32{want, want}) {return}
	}
	for i in 2400 ..< len(out) {
		if !testing.expect_value(t, out[i], [2]f32{}) {return}
	}

	// Restore fixture and check pitch up (+12 -> half length) and pitch down (-12 -> double length).
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/pulse.wav", root), raw) == nil)
	up, up_err := audio.audition(root, "pulse", 72, 48000)
	if !testing.expect_value(t, up_err, "") {return}
	testing.expect_value(t, up.frames, 1200)
	testing.expect_value(t, up.length, 1200)

	down, down_err := audio.audition(root, "pulse", 48, 48000)
	if !testing.expect_value(t, down_err, "") {return}
	testing.expect_value(t, down.frames, 4800)
	testing.expect_value(t, down.length, 4800)

	// Very short 1-frame stereo sample must NOT be padded to a tick's frame length.
	tiny := pcm16_wav(48000, 2, []i16{-32768, 16384})
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/tiny.wav", root), tiny) == nil)
	short_plan, short_err := audio.audition(root, "tiny", 60, 48000)
	if !testing.expect_value(t, short_err, "") {return}
	testing.expect_value(t, short_plan.frames, 1)
	testing.expect_value(t, short_plan.length, 1)
	short_out: [4][2]f32
	short_cursor: audio.Cursor
	audio.process(short_plan, &short_cursor, short_out[:], false)
	testing.expect_value(t, short_cursor.frame, 1)
	testing.expect_value(t, short_out[0], [2]f32{-1.0, 0.5})
	zeros: [3][2]f32
	testing.expect(t, slice.equal(short_out[1:], zeros[:]))

	// Pitched down 1-frame sample has exact resampled length 2 with linear interpolation.
	pitched, pitched_err := audio.audition(root, "tiny", 48, 48000)
	if !testing.expect_value(t, pitched_err, "") {return}
	testing.expect_value(t, pitched.frames, 2)
	testing.expect_value(t, pitched.length, 2)
	pitched_out: [3][2]f32
	pitched_cursor: audio.Cursor
	audio.process(pitched, &pitched_cursor, pitched_out[:], false)
	testing.expect_value(t, pitched_cursor.frame, 2)
	testing.expect_value(t, pitched_out[0], [2]f32{-1.0, 0.5})
	testing.expect_value(t, pitched_out[1], [2]f32{-0.5, 0.25})
	testing.expect_value(t, pitched_out[2], [2]f32{})
}

@(test)
preview_invalid_inputs_and_symlinks :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	raw := audio.fixture()
	root := asset_bundle(t, "pulse", raw)
	defer os.remove_all(root)

	_, err := audio.waveform(root, "missing")
	testing.expect(t, err != "")
	_, err = audio.waveform(root, "")
	testing.expect(t, err != "")
	_, err = audio.waveform(root, "../pulse")
	testing.expect(t, err != "")

	_, err = audio.audition(root, "missing", 60, 48000)
	testing.expect(t, err != "")
	_, err = audio.audition(root, "../pulse", 60, 48000)
	testing.expect(t, err != "")
	_, err = audio.audition(root, "pulse", -1, 48000)
	testing.expect(t, err != "")
	_, err = audio.audition(root, "pulse", 128, 48000)
	testing.expect(t, err != "")
	_, err = audio.audition(root, "pulse", 60, 0)
	testing.expect(t, err != "")
	_, err = audio.audition(root, "pulse", 60, 7999)
	testing.expect(t, err != "")
	_, err = audio.audition(root, "pulse", 60, 192001)
	testing.expect(t, err != "")

	// Malformed WAV is rejected by both waveform and audition.
	testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/assets/bad.wav", root), raw[:20]) == nil,
	)
	_, err = audio.waveform(root, "bad")
	testing.expect(t, err != "")
	_, err = audio.audition(root, "bad", 60, 48000)
	testing.expect(t, err != "")

	// Symlinked WAV asset is rejected by both waveform and audition.
	outside := fmt.aprintf("%s/external.wav", root)
	link := fmt.aprintf("%s/assets/link.wav", root)
	testing.expect(t, os.write_entire_file(outside, raw) == nil)
	testing.expect(t, os.symlink(outside, link) == nil)
	_, err = audio.waveform(root, "link")
	testing.expect(t, strings.contains(err, "symlink"))
	_, err = audio.audition(root, "link", 60, 48000)
	testing.expect(t, strings.contains(err, "symlink"))
}
