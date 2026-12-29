package audio_tests

import "../../src/audio"
import le "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"

@(private = "file")
raw_pcm_wav :: proc(rate, channels, bits: int, payload: []byte) -> []byte {
	assert(channels == 1 || channels == 2)
	assert(bits == 8 || bits == 16 || bits == 24 || bits == 32)
	stride := channels * (bits / 8)
	assert(len(payload) > 0 && len(payload) % stride == 0)
	pad := len(payload) % 2
	data := make([]byte, 44 + len(payload) + pad)
	copy(data[:4], "RIFF")
	le.unchecked_put_u32le(data[4:], u32(36 + len(payload) + pad))
	copy(data[8:16], "WAVEfmt ")
	le.unchecked_put_u32le(data[16:], 16)
	le.unchecked_put_u16le(data[20:], 1)
	le.unchecked_put_u16le(data[22:], u16(channels))
	le.unchecked_put_u32le(data[24:], u32(rate))
	le.unchecked_put_u32le(data[28:], u32(rate * stride))
	le.unchecked_put_u16le(data[32:], u16(stride))
	le.unchecked_put_u16le(data[34:], u16(bits))
	copy(data[36:40], "data")
	le.unchecked_put_u32le(data[40:], u32(len(payload)))
	copy(data[44:], payload)
	return data
}

@(private = "file")
raw_extensible_pcm16_wav :: proc(rate, channels: int, samples: []i16) -> []byte {
	stride := channels * 2
	payload_len := len(samples) * 2
	data := make([]byte, 12 + 48 + 8 + payload_len)
	copy(data[:4], "RIFF")
	le.unchecked_put_u32le(data[4:], u32(len(data) - 8))
	copy(data[8:16], "WAVEfmt ")
	le.unchecked_put_u32le(data[16:], 40)
	le.unchecked_put_u16le(data[20:], 0xfffe)
	le.unchecked_put_u16le(data[22:], u16(channels))
	le.unchecked_put_u32le(data[24:], u32(rate))
	le.unchecked_put_u32le(data[28:], u32(rate * stride))
	le.unchecked_put_u16le(data[32:], u16(stride))
	le.unchecked_put_u16le(data[34:], 16)
	le.unchecked_put_u16le(data[36:], 22)
	le.unchecked_put_u16le(data[38:], 16)
	le.unchecked_put_u32le(data[40:], channels == 1 ? 4 : 3)
	copy(data[44:60], "\x01\x00\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71")
	copy(data[60:64], "data")
	le.unchecked_put_u32le(data[64:], u32(payload_len))
	for s, i in samples {
		le.unchecked_put_u16le(data[68 + 2 * i:], u16(s))
	}
	return data
}

@(private = "file")
raw_tone_pcm16_wav :: proc(rate, channels, frames: int) -> []byte {
	payload := make([]byte, frames * channels * 2)
	for i in 0 ..< frames {
		phase := 2.0 * math.PI * 440.0 * f64(i) / f64(rate)
		env := f64(frames - i) / f64(frames)
		l := i16(clamp(math.round(math.sin(phase) * env * 24000.0), -32768.0, 32767.0))
		if channels == 1 {
			le.unchecked_put_u16le(payload[2 * i:], u16(l))
		} else {
			r := i16(clamp(math.round(math.cos(phase * 1.5) * env * 18000.0), -32768.0, 32767.0))
			le.unchecked_put_u16le(payload[4 * i:], u16(l))
			le.unchecked_put_u16le(payload[4 * i + 2:], u16(r))
		}
	}
	return raw_pcm_wav(rate, channels, 16, payload)
}

@(private = "file")
raw_asset_dir :: proc(t: ^testing.T) -> string {
	dir, err := os.mkdir_temp("", "sig rawpreview test-*", context.allocator)
	assert(err == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", dir)) == nil)
	return dir
}

@(private = "file")
write_raw_asset :: proc(t: ^testing.T, root, id: string, raw: []byte) {
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/%s.wav", root, id), raw) == nil)
}

@(private = "file")
render_irregular :: proc(
	plan: ^audio.Plan,
	total: int,
	loop: bool,
	blocks: []int,
	allocator := context.allocator,
) -> (
	[][2]f32,
	audio.Cursor,
) {
	out := make([][2]f32, total, allocator)
	cursor: audio.Cursor
	at, bi := 0, 0
	for at < total {
		n := min(blocks[bi % len(blocks)], total - at)
		audio.process(plan, &cursor, out[at:at + n], loop)
		at += n
		bi += 1
	}
	return out, cursor
}

@(test)
rawpreview_audition_equivalence_rates_and_blocks :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	root := raw_asset_dir(t)
	defer os.remove_all(root)

	// Build varied valid PCM WAV fixtures across 8k, 44.1k, 48k, 96k and bit depths.
	wav_8k := raw_tone_pcm16_wav(8000, 1, 160)
	wav_44k := raw_tone_pcm16_wav(44100, 2, 441)
	wav_48k := audio.fixture()
	wav_96k := raw_tone_pcm16_wav(96000, 2, 960)

	// 8-bit unsigned mono (odd payload length tests RIFF word padding too).
	pcm8_payload := []byte{0, 64, 128, 192, 255, 160, 96}
	wav_u8 := raw_pcm_wav(8000, 1, 8, pcm8_payload)

	// 24-bit signed stereo.
	pcm24_payload := make([]byte, 12 * 6)
	for i in 0 ..< 12 {
		lv := i32((i - 6) * 1_000_000)
		rv := i32((5 - i) * 900_000)
		off := i * 6
		pcm24_payload[off + 0] = byte(u32(lv) & 0xff)
		pcm24_payload[off + 1] = byte((u32(lv) >> 8) & 0xff)
		pcm24_payload[off + 2] = byte((u32(lv) >> 16) & 0xff)
		pcm24_payload[off + 3] = byte(u32(rv) & 0xff)
		pcm24_payload[off + 4] = byte((u32(rv) >> 8) & 0xff)
		pcm24_payload[off + 5] = byte((u32(rv) >> 16) & 0xff)
	}
	wav_s24 := raw_pcm_wav(44100, 2, 24, pcm24_payload)

	// 32-bit signed stereo.
	pcm32_payload := make([]byte, 16 * 8)
	for i in 0 ..< 16 {
		lv := i32((i - 8) * 200_000_000)
		rv := i32((7 - i) * 150_000_000)
		le.unchecked_put_u32le(pcm32_payload[i * 8:], u32(lv))
		le.unchecked_put_u32le(pcm32_payload[i * 8 + 4:], u32(rv))
	}
	wav_s32 := raw_pcm_wav(96000, 2, 32, pcm32_payload)

	// WAVE_FORMAT_EXTENSIBLE 16-bit stereo.
	wav_ext := raw_extensible_pcm16_wav(48000, 2, []i16{-32768, 16384, 8192, -8192, 0, 24576})

	Case :: struct {
		id:   string,
		raw:  []byte,
		key:  int,
		rate: int,
	}
	cases := []Case {
		{"s8k", wav_8k, 60, 8000},
		{"s8k", wav_8k, 67, 48000},
		{"s44k", wav_44k, 60, 44100},
		{"s44k", wav_44k, 53, 48000},
		{"s48k", wav_48k, 60, 48000},
		{"s48k", wav_48k, 72, 44100},
		{"s48k", wav_48k, 48, 96000},
		{"s48k", wav_48k, 64, 8000},
		{"s96k", wav_96k, 60, 96000},
		{"s96k", wav_96k, 55, 44100},
		{"s96k", wav_96k, 79, 8000},
		{"u8", wav_u8, 60, 48000},
		{"u8", wav_u8, 0, 8000},
		{"s24", wav_s24, 60, 44100},
		{"s24", wav_s24, 127, 96000},
		{"s32", wav_s32, 60, 96000},
		{"ext", wav_ext, 60, 48000},
		{"ext", wav_ext, 48, 44100},
	}

	write_raw_asset(t, root, "s8k", wav_8k)
	write_raw_asset(t, root, "s44k", wav_44k)
	write_raw_asset(t, root, "s48k", wav_48k)
	write_raw_asset(t, root, "s96k", wav_96k)
	write_raw_asset(t, root, "u8", wav_u8)
	write_raw_asset(t, root, "s24", wav_s24)
	write_raw_asset(t, root, "s32", wav_s32)
	write_raw_asset(t, root, "ext", wav_ext)

	blocks_a := []int{1, 3, 7, 13, 19, 31, 64, 127, 257, 509}
	blocks_b := []int{2, 5, 11, 23, 63, 65, 131}

	for c in cases {
		ref_plan, ref_err := audio.audition(root, c.id, c.key, c.rate)
		if !testing.expect_value(t, ref_err, "") {return}

		raw_plan, raw_err := audio.audition_bytes(c.raw, c.key, c.rate)
		if !testing.expect_value(t, raw_err, "") {return}

		// Plan structure and timing metadata must match identically.
		testing.expect_value(t, raw_plan.rate, ref_plan.rate)
		testing.expect_value(t, raw_plan.tempo_milli, ref_plan.tempo_milli)
		testing.expect_value(t, raw_plan.frames, ref_plan.frames)
		testing.expect_value(t, raw_plan.length, ref_plan.length)
		testing.expect_value(t, raw_plan.voices, ref_plan.voices)
		testing.expect_value(t, raw_plan.tracks, ref_plan.tracks)
		testing.expect_value(t, raw_plan.balances[0], ref_plan.balances[0])

		// Full monolithic execution including trailing silence past EOF.
		total := ref_plan.frames + 29
		ref_out := make([][2]f32, total)
		raw_out := make([][2]f32, total)
		ref_cur, raw_cur: audio.Cursor
		audio.process(ref_plan, &ref_cur, ref_out, false)
		audio.process(raw_plan, &raw_cur, raw_out, false)
		testing.expect_value(t, raw_cur.frame, ref_cur.frame)
		testing.expect_value(t, raw_cur.frame, raw_plan.frames)
		if !testing.expect(t, slice.equal(raw_out, ref_out)) {return}
		for s in raw_out[raw_plan.frames:] {
			if !testing.expect_value(t, s, [2]f32{}) {return}
		}

		// Arbitrary irregular block execution must be bit-exact with monolithic reference.
		chunked_out, chunked_cur := render_irregular(raw_plan, total, false, blocks_a)
		testing.expect_value(t, chunked_cur.frame, ref_cur.frame)
		if !testing.expect(t, slice.equal(chunked_out, ref_out)) {return}

		// Looped playback across irregular blocks must match audition() bit-for-bit.
		loop_total := ref_plan.length * 2 + 19
		ref_loop, ref_loop_cur := render_irregular(ref_plan, loop_total, true, blocks_a)
		raw_loop, raw_loop_cur := render_irregular(raw_plan, loop_total, true, blocks_b)
		testing.expect_value(t, raw_loop_cur.frame, ref_loop_cur.frame)
		if !testing.expect(t, slice.equal(raw_loop, ref_loop)) {return}

		// Mid-plan seek + process_metered must also match bit-for-bit.
		seek_pos := ref_plan.frames / 3
		rem := ref_plan.frames - seek_pos + 11
		ref_seek_out := make([][2]f32, rem)
		raw_seek_out := make([][2]f32, rem)
		ref_seek_cur, raw_seek_cur: audio.Cursor
		audio.seek(ref_plan, &ref_seek_cur, seek_pos)
		audio.seek(raw_plan, &raw_seek_cur, seek_pos)
		ref_levels, raw_levels: audio.Levels
		audio.process_metered(ref_plan, &ref_seek_cur, ref_seek_out, false, &ref_levels)
		audio.process_metered(raw_plan, &raw_seek_cur, raw_seek_out, false, &raw_levels)
		testing.expect_value(t, raw_seek_cur.frame, ref_seek_cur.frame)
		testing.expect_value(t, raw_levels.peaks[0], ref_levels.peaks[0])
		if !testing.expect(t, slice.equal(raw_seek_out, ref_seek_out)) {return}
	}
}

@(test)
rawpreview_waveform_equivalence_and_isolation :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	root := raw_asset_dir(t)
	defer os.remove_all(root)

	// 1-frame asymmetric stereo, 2-frame positive-only, long negative-only, plus 8k/44.1k/48k/96k.
	one_stereo := raw_pcm_wav(44100, 2, 16, []byte{0x00, 0x80, 0x00, 0x40}) // (-1.0, +0.5)
	pos_only := raw_pcm_wav(48000, 2, 16, []byte{0x00, 0x20, 0x00, 0x40, 0x00, 0x10, 0x00, 0x60})

	neg_payload := make([]byte, 2048 * 2)
	for i in 0 ..< 2048 {
		v := i16(-16384)
		if i == 10 {v = -24576}
		if i == 2047 {v = -8192}
		le.unchecked_put_u16le(neg_payload[2 * i:], u16(v))
	}
	neg_long := raw_pcm_wav(48000, 1, 16, neg_payload)

	wavs := []struct {
		id:  string,
		raw: []byte,
	} {
		{"fixture", audio.fixture()},
		{"r8k", raw_tone_pcm16_wav(8000, 1, 320)},
		{"r44k", raw_tone_pcm16_wav(44100, 2, 1500)},
		{"r48k", raw_tone_pcm16_wav(48000, 2, 2048)},
		{"r96k", raw_tone_pcm16_wav(96000, 2, 4096)},
		{"one", one_stereo},
		{"pos", pos_only},
		{"neg", neg_long},
		{"u8", raw_pcm_wav(8000, 1, 8, []byte{0, 64, 128, 192, 255})},
		{"ext", raw_extensible_pcm16_wav(48000, 2, []i16{-32768, 16384, 4096, -12288})},
	}

	for item in wavs {
		write_raw_asset(t, root, item.id, item.raw)
		want, want_err := audio.waveform(root, item.id)
		if !testing.expect_value(t, want_err, "") {return}

		// waveform_bytes must use its own temporary arena and never allocate from caller allocators.
		got: audio.Waveform
		got_err: string
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			got, got_err = audio.waveform_bytes(item.raw)
		}
		if !testing.expect_value(t, got_err, "") {return}
		testing.expect_value(t, got.rate, want.rate)
		testing.expect_value(t, got.frames, want.frames)
		testing.expect_value(t, got.peak, want.peak)
		if !testing.expect(t, got.low == want.low) {return}
		if !testing.expect(t, got.high == want.high) {return}
	}
}

@(test)
rawpreview_memory_ownership_and_allocators :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	arena_alloc := vm.arena_allocator(&a)

	orig := audio.fixture()
	defer delete(orig)

	// Copy raw bytes into a separate heap buffer that we clobber and free immediately after compilation.
	buf := make([]byte, len(orig))
	copy(buf, orig)

	plan: ^audio.Plan
	err: string
	{
		context.allocator = arena_alloc
		context.temp_allocator = mem.panic_allocator()
		plan, err = audio.audition_bytes(buf, 60, 48000)
	}
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(t, plan.frames, 2400)
	testing.expect_value(t, plan.length, 2400)

	// Destroy and overwrite input bytes; plan must remain intact in caller arena.
	for &b in buf {b = 0xff}
	delete(buf)

	out := make([][2]f32, 2410, arena_alloc)
	cursor: audio.Cursor
	audio.process(plan, &cursor, out, false)
	testing.expect_value(t, cursor.frame, 2400)
	for i in 0 ..< 2400 {
		want := f32(i16(le.unchecked_get_u16le(orig[44 + 2 * i:]))) / 32768
		if !testing.expect_value(t, out[i], [2]f32{want, want}) {return}
	}
	for i in 2400 ..< len(out) {
		if !testing.expect_value(t, out[i], [2]f32{}) {return}
	}

	// Failing calls must not allocate from either caller allocator.
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		p, e := audio.audition_bytes(orig, -1, 48000)
		testing.expect(t, p == nil && e != "")
		p, e = audio.audition_bytes(orig, 60, 7999)
		testing.expect(t, p == nil && e != "")
		p, e = audio.audition_bytes(orig[:20], 60, 48000)
		testing.expect(t, p == nil && e != "")
		_, e = audio.waveform_bytes(orig[:20])
		testing.expect(t, e != "")
	}
}

@(test)
rawpreview_malformed_and_invalid_inputs :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	good := audio.fixture()

	// Helper to clone and mutate the good fixture.
	clone := proc(src: []byte) -> []byte {
		dst := make([]byte, len(src))
		copy(dst, src)
		return dst
	}

	bad_magic := clone(good)
	bad_magic[0] = 'X'

	bad_wave := clone(good)
	bad_wave[8] = 'X'

	bad_riff_size := clone(good)
	le.unchecked_put_u32le(bad_riff_size[4:], u32(len(bad_riff_size) - 4))

	// Truncated chunk header after fmt chunk.
	trunc_chunk_hdr := make([]byte, 40)
	copy(trunc_chunk_hdr, good[:40])
	le.unchecked_put_u32le(trunc_chunk_hdr[4:], u32(len(trunc_chunk_hdr) - 8))

	// Truncated chunk body (data claims more bytes than present).
	trunc_chunk_body := clone(good)
	le.unchecked_put_u32le(trunc_chunk_body[40:], u32(len(trunc_chunk_body) - 44 + 8))

	// Empty data chunk (0 bytes).
	empty_data := make([]byte, 44)
	copy(empty_data, good[:44])
	le.unchecked_put_u32le(empty_data[4:], 36)
	le.unchecked_put_u32le(empty_data[40:], 0)

	// Non-PCM IEEE float format tag (3).
	ieee_float := clone(good)
	le.unchecked_put_u16le(ieee_float[20:], 3)

	// Invalid channel count (3) and bit depth (12).
	bad_channels := clone(good)
	le.unchecked_put_u16le(bad_channels[22:], 3)
	bad_bits := clone(good)
	le.unchecked_put_u16le(bad_bits[34:], 12)

	// Out-of-range WAV sample rates.
	wav_low_rate := clone(good)
	le.unchecked_put_u32le(wav_low_rate[24:], 7999)
	le.unchecked_put_u32le(wav_low_rate[28:], 7999 * 2)

	wav_high_rate := clone(good)
	le.unchecked_put_u32le(wav_high_rate[24:], 192001)
	le.unchecked_put_u32le(wav_high_rate[28:], 192001 * 2)

	// Inconsistent block alignment / byte rate / unaligned data.
	bad_align := clone(good)
	le.unchecked_put_u16le(bad_align[32:], 4)
	bad_byterate := clone(good)
	le.unchecked_put_u32le(bad_byterate[28:], 12345)
	odd_pcm16 := make([]byte, len(good) - 1)
	copy(odd_pcm16, good[:len(good) - 1])
	le.unchecked_put_u32le(odd_pcm16[4:], u32(len(odd_pcm16) - 8))
	le.unchecked_put_u32le(odd_pcm16[40:], u32(len(odd_pcm16) - 44))

	// Missing data chunk (only fmt).
	no_data := make([]byte, 36)
	copy(no_data, good[:36])
	le.unchecked_put_u32le(no_data[4:], 28)

	// Duplicate fmt chunk.
	dup_fmt := make([]byte, len(good) + 24)
	copy(dup_fmt[:36], good[:36])
	copy(dup_fmt[36:60], good[12:36])
	copy(dup_fmt[60:], good[36:])
	le.unchecked_put_u32le(dup_fmt[4:], u32(len(dup_fmt) - 8))

	// Unsupported extensible WAV (wrong subtype GUID).
	bad_ext := raw_extensible_pcm16_wav(48000, 2, []i16{100, 200})
	bad_ext[44] = 0x03

	// Oversized input (> 16 MiB).
	oversized: []byte
	{
		big_arena: vm.Arena
		defer vm.arena_destroy(&big_arena)
		oversized = make([]byte, audio.MAX_FILE_BYTES + 1, vm.arena_allocator(&big_arena))
		copy(oversized, good)
		_, e1 := audio.waveform_bytes(oversized)
		testing.expect(t, e1 != "")
		p1, e2 := audio.audition_bytes(oversized, 60, 48000)
		testing.expect(t, p1 == nil && e2 != "")
	}

	malformed := [][]byte {
		nil,
		{},
		good[:11],
		good[:20],
		good[:43],
		bad_magic,
		bad_wave,
		bad_riff_size,
		trunc_chunk_hdr,
		trunc_chunk_body,
		empty_data,
		ieee_float,
		bad_channels,
		bad_bits,
		wav_low_rate,
		wav_high_rate,
		bad_align,
		bad_byterate,
		odd_pcm16,
		no_data,
		dup_fmt,
		bad_ext,
	}

	for raw in malformed {
		_, werr := audio.waveform_bytes(raw)
		testing.expect(t, werr != "")
		plan, aerr := audio.audition_bytes(raw, 60, 48000)
		testing.expect(t, plan == nil && aerr != "")
	}

	// Invalid key and rate arguments on valid WAV bytes.
	invalid_keys := []int{-100, -1, 128, 256}
	for k in invalid_keys {
		plan, err := audio.audition_bytes(good, k, 48000)
		testing.expect(t, plan == nil && err != "")
	}
	invalid_rates := []int{-48000, 0, 7999, 192001}
	for r in invalid_rates {
		plan, err := audio.audition_bytes(good, 60, r)
		testing.expect(t, plan == nil && err != "")
	}

	// Valid boundary keys and rates succeed.
	for r in ([]int{8000, 44100, 48000, 96000, 192000}) {
		for k in ([]int{0, 60, 127}) {
			plan, err := audio.audition_bytes(good, k, r)
			if !testing.expect_value(t, err, "") {return}
			testing.expect(t, plan != nil && plan.frames > 0 && plan.length == plan.frames)
		}
	}
}
