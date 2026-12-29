package audio_tests

import "../../src/audio"
import "../../src/dsp"
import "../../src/model"
import le "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

@(private)
rack_make_wav_stereo16 :: proc(rate: int, frames: [][2]f32, alloc := context.allocator) -> []byte {
	stride :: 4
	n := len(frames)
	out := make([]byte, 44 + n * stride, alloc)
	copy(out[:], "RIFF")
	le.unchecked_put_u32le(out[4:], u32(36 + n * stride))
	copy(out[8:], "WAVEfmt ")
	le.unchecked_put_u32le(out[16:], 16)
	le.unchecked_put_u16le(out[20:], 1)
	le.unchecked_put_u16le(out[22:], 2)
	le.unchecked_put_u32le(out[24:], u32(rate))
	le.unchecked_put_u32le(out[28:], u32(rate * stride))
	le.unchecked_put_u16le(out[32:], stride)
	le.unchecked_put_u16le(out[34:], 16)
	copy(out[36:], "data")
	le.unchecked_put_u32le(out[40:], u32(n * stride))
	for f, i in frames {
		l := i16(clamp(math.round(f64(f.x) * 32767.0), -32768.0, 32767.0))
		r := i16(clamp(math.round(f64(f.y) * 32767.0), -32768.0, 32767.0))
		off := 44 + i * stride
		le.unchecked_put_u16le(out[off:], u16(l))
		le.unchecked_put_u16le(out[off + 2:], u16(r))
	}
	return out
}

@(private = "file")
rack_make_wav_mono16_constant :: proc(
	rate, frames: int,
	val: i16,
	alloc := context.allocator,
) -> []byte {
	stride :: 2
	out := make([]byte, 44 + frames * stride, alloc)
	copy(out[:], "RIFF")
	le.unchecked_put_u32le(out[4:], u32(36 + frames * stride))
	copy(out[8:], "WAVEfmt ")
	le.unchecked_put_u32le(out[16:], 16)
	le.unchecked_put_u16le(out[20:], 1)
	le.unchecked_put_u16le(out[22:], 1)
	le.unchecked_put_u32le(out[24:], u32(rate))
	le.unchecked_put_u32le(out[28:], u32(rate * stride))
	le.unchecked_put_u16le(out[32:], stride)
	le.unchecked_put_u16le(out[34:], 16)
	copy(out[36:], "data")
	le.unchecked_put_u32le(out[40:], u32(frames * stride))
	u := u16(val)
	for i in 0 ..< frames {
		le.unchecked_put_u16le(out[44 + i * stride:], u)
	}
	return out
}

@(private = "file")
rack_temp_root :: proc(t: ^testing.T, alloc := context.allocator) -> string {
	dir, err := os.mkdir_temp("", "sig-rack-test-*", alloc)
	testing.expect(t, err == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", dir, allocator = alloc)) == nil)
	return dir
}

@(test)
rack_empty_filtering_and_validation :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	root := rack_temp_root(t)
	defer os.remove_all(root)

	// Empty list or bypassed/non-matching effects return (nil, "").
	r, err := audio.compile_rack(nil, "", root, 48000)
	testing.expect(t, r == nil && err == "")

	effects := []model.Effect {
		{id = "c1", track = "drums", kind = "compressor"},
		{id = "l1", track = "", kind = "limiter", bypassed = true},
	}
	r, err = audio.compile_rack(effects, "", root, 48000)
	testing.expect(t, r == nil && err == "")
	r, err = audio.compile_rack(effects, "bass", root, 48000)
	testing.expect(t, r == nil && err == "")

	// Matching enabled effect compiles cleanly.
	r, err = audio.compile_rack(effects, "drums", root, 48000)
	testing.expect(t, r != nil && err == "")
	if r != nil {
		testing.expect_value(t, r.count, 1)
		testing.expect_value(t, r.latency, 0)
		testing.expect_value(t, r.tail, 0)
	}

	// A track limiter works at the plan rate. Reject bad rates,
	// processors placed after a limiter and missing WAVs.
	_, err = audio.compile_rack(effects, "drums", root, 4000)
	testing.expect(t, err != "")
	r, err = audio.compile_rack(
		[]model.Effect{{id = "l1", track = "drums", kind = "limiter"}},
		"drums",
		root,
		48000,
	)
	testing.expect(t, err == "" && r.latency == 192)
	_, err = audio.compile_rack(
		[]model.Effect {
			{id = "l1", track = "", kind = "limiter"},
			{id = "c1", track = "", kind = "compressor"},
		},
		"",
		root,
		48000,
	)
	testing.expect(t, err != "")
	_, err = audio.compile_rack(
		[]model.Effect{{id = "v1", track = "", kind = "convolver", asset = "missing"}},
		"",
		root,
		48000,
	)
	testing.expect(t, err != "")
	_, err = audio.compile_rack(
		[]model.Effect{{id = "v1", track = "", kind = "convolver", asset = ":unknown"}},
		"",
		root,
		48000,
	)
	testing.expect(t, err != "")
	_, err = audio.compile_rack(
		[]model.Effect {
			{id = "c1", track = "", kind = "compressor"},
			{id = "c2", track = "", kind = "compressor"},
			{id = "c3", track = "", kind = "compressor"},
			{id = "c4", track = "", kind = "compressor"},
			{id = "c5", track = "", kind = "compressor"},
		},
		"",
		root,
		48000,
	)
	testing.expect(t, err != "")
}

@(test)
rack_raw_dsp_equivalence_and_latency :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	RATE :: 48000
	N :: 2048
	root := rack_temp_root(t)
	defer os.remove_all(root)

	// Build a small decaying stereo WAV IR with RMS energy < 1 so normalization is a no-op.
	ir_src := make([][2]f32, 320)
	for i in 0 ..< len(ir_src) {
		env := f32(0.05 * math.exp(-f64(i) / 80.0))
		ir_src[i] = {env, -0.8 * env}
	}
	wav := rack_make_wav_stereo16(RATE, ir_src)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/ir1.wav", root), wav) == nil)

	// Re-decode the exact quantized PCM16 values for bit-exact raw DSP reference.
	ir_quant := make([][2]f32, len(ir_src))
	for f, i in ir_src {
		l := i16(clamp(math.round(f64(f.x) * 32767.0), -32768.0, 32767.0))
		r := i16(clamp(math.round(f64(f.y) * 32767.0), -32768.0, 32767.0))
		ir_quant[i] = {f32(l) / 32768.0, f32(r) / 32768.0}
	}

	effects := []model.Effect {
		{
			id = "comp",
			track = "",
			kind = "compressor",
			parameters = []model.Parameter {
				{"attack_ms", 5.0},
				{"detector_hp", 100.0},
				{"knee_db", 6.0},
				{"makeup_db", 3.0},
				{"mix", 0.8},
				{"ratio", 4.0},
				{"release_ms", 60.0},
				{"threshold_db", -16.0},
			},
		},
		{
			id = "conv",
			track = "",
			kind = "convolver",
			asset = "ir1",
			parameters = []model.Parameter {
				{"gain_db", -2.0},
				{"pre_delay_ms", 10.0},
				{"wet", 0.35},
			},
		},
		{
			id = "lim",
			track = "",
			kind = "limiter",
			parameters = []model.Parameter {
				{"ceiling_db", -1.0},
				{"drive_db", 4.0},
				{"lookahead_ms", 4.0},
				{"release_ms", 80.0},
				{"true_peak", 1.0},
			},
		},
	}

	r, err := audio.compile_rack(effects, "", root, RATE)
	testing.expect_value(t, err, "")
	if r == nil {return}

	st, serr := audio.new_rack_state(r)
	testing.expect_value(t, serr, "")
	if st == nil {return}

	// Build raw DSP chain directly.
	raw_comp: dsp.Compressor
	testing.expect(
		t,
		dsp.compressor_init(
			&raw_comp,
			RATE,
			{
				threshold_db = -16.0,
				ratio = 4.0,
				knee_db = 6.0,
				attack_ms = 5.0,
				release_ms = 60.0,
				makeup_db = 3.0,
				mix = 0.8,
				detector_hp = 100.0,
			},
		),
	)
	pre_delay := int(math.round(10.0 * f64(RATE) / 1000.0)) // 480 frames
	raw_k, raw_cs, cerr := dsp.convolver_init(ir_quant, pre_delay)
	testing.expect_value(t, cerr, "")
	raw_conv_params := dsp.Convolver_Params {
		wet  = 0.35,
		gain = f32(math.pow(10.0, -2.0 / 20.0)),
	}
	raw_lim: dsp.Limiter
	testing.expect(
		t,
		dsp.limiter_init(
			&raw_lim,
			RATE,
			{
				ceiling_db = -1.0,
				drive_db = 4.0,
				release_ms = 80.0,
				lookahead_ms = 4.0,
				true_peak = true,
			},
		),
	)

	// Verify reported latency and tail match component totals.
	expected_lat := dsp.limiter_latency(&raw_lim)
	expected_tail := (pre_delay + len(ir_quant) - 1) + expected_lat
	testing.expect_value(t, r.latency, expected_lat)
	testing.expect_value(t, r.tail, expected_tail)

	// Feed a rich synthetic stereo signal through both chains.
	buf_rack := make([][2]f32, N)
	buf_raw := make([][2]f32, N)
	for i in 0 ..< N {
		env := f32(0.85) if i < 900 else f32(0.0)
		s1 := f32(math.sin(2.0 * math.PI * 220.0 * f64(i) / f64(RATE)))
		s2 := f32(math.cos(2.0 * math.PI * 660.0 * f64(i) / f64(RATE)))
		buf_rack[i] = {env * (0.7 * s1 + 0.3 * s2), env * (0.4 * s1 - 0.6 * s2)}
	}
	copy(buf_raw, buf_rack)

	audio.rack_process(st, buf_rack)
	cm := dsp.compressor_process(&raw_comp, buf_raw)
	dsp.convolver_process(raw_k, raw_cs, buf_raw, raw_conv_params)
	lm := dsp.limiter_process(&raw_lim, buf_raw)

	for i in 0 ..< N {
		testing.expectf(
			t,
			buf_rack[i] == buf_raw[i],
			"sample %d mismatch: rack=%v raw=%v",
			i,
			buf_rack[i],
			buf_raw[i],
		)
	}
	testing.expect_value(t, st.gain_reduction_db[0], cm.peak_reduction_db)
	testing.expect_value(t, st.gain_reduction_db[1], f32(0.0))
	testing.expect_value(t, st.gain_reduction_db[2], lm.gain_reduction_db)
	testing.expect_value(t, st.last_reduction_db, min(cm.peak_reduction_db, lm.gain_reduction_db))
	testing.expect(t, st.last_reduction_db < -1.0)
}

@(test)
rack_builtin_rooms_resample_and_ir_normalization :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	RATE :: 48000
	root := rack_temp_root(t)
	defer os.remove_all(root)

	// 1) All three built-in rooms compile and ring with pre-delay accounted.
	for room in ([3]string{":studio", ":hall", ":plate"}) {
		fx := []model.Effect {
			{
				id = "rm",
				track = "verb",
				kind = "convolver",
				asset = room,
				parameters = []model.Parameter{{"pre_delay_ms", 20.0}, {"wet", 1.0}},
			},
		}
		r, err := audio.compile_rack(fx, "verb", root, RATE)
		testing.expect_value(t, err, "")
		if r == nil {return}
		testing.expect(t, r.latency == 0 && r.tail > RATE / 2)
		st, serr := audio.new_rack_state(r)
		testing.expect_value(t, serr, "")
		if st == nil {return}

		buf := make([][2]f32, 4096)
		buf[0] = {1.0, 1.0}
		audio.rack_process(st, buf)
		// First 20 ms (960 frames) must be silent due to pre_delay_ms = 20.
		for i in 0 ..< 960 {
			testing.expect(t, buf[i] == {0, 0})
		}
		energy := 0.0
		for f in buf[960:] {energy += f64(f.x) * f64(f.x) + f64(f.y) * f64(f.y)}
		testing.expect(t, energy > 0.001)
	}

	// 2) Hot WAV IR (stereo RMS energy >> 1) is normalized to <= 1.0 RMS energy.
	hot_wav := rack_make_wav_mono16_constant(RATE, 400, 28000)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/hot.wav", root), hot_wav) == nil)
	r_hot, herr := audio.compile_rack(
		[]model.Effect {
			{
				id = "vh",
				track = "t",
				kind = "convolver",
				asset = "hot",
				parameters = []model.Parameter{{"wet", 1.0}},
			},
		},
		"t",
		root,
		RATE,
	)
	testing.expect_value(t, herr, "")
	if r_hot != nil {
		st, _ := audio.new_rack_state(r_hot)
		buf := make([][2]f32, 1024)
		buf[0] = {1.0, 1.0}
		audio.rack_process(st, buf)
		el, er := 0.0, 0.0
		for f in buf {
			el += f64(f.x) * f64(f.x)
			er += f64(f.y) * f64(f.y)
		}
		rms := math.sqrt(0.5 * (el + er))
		testing.expectf(t, rms <= 1.001 && rms > 0.99, "normalized RMS=%.5f", rms)
	}

	// 3) 24 kHz WAV IR resampled to 48 kHz doubles frame length cleanly.
	ir_24k := make([][2]f32, 200)
	for &f, i in ir_24k {
		v := f32(0.05 * math.exp(-f64(i) / 40.0))
		f = {v, v}
	}
	wav_24k := rack_make_wav_stereo16(24000, ir_24k)
	testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/assets/half.wav", root), wav_24k) == nil,
	)
	r_rs, rerr := audio.compile_rack(
		[]model.Effect {
			{
				id = "vr",
				track = "t",
				kind = "convolver",
				asset = "half",
				parameters = []model.Parameter{{"wet", 1.0}},
			},
		},
		"t",
		root,
		48000,
	)
	testing.expect_value(t, rerr, "")
	if r_rs != nil {
		testing.expect_value(t, r_rs.tail, 399) // 200 @ 24k -> 400 @ 48k -> tail 399
	}

	// 4) Single-sample unit identity WAV IR is not altered.
	id_wav := rack_make_wav_stereo16(RATE, [][2]f32{{1.0, 1.0}})
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/id.wav", root), id_wav) == nil)
	r_id, iderr := audio.compile_rack(
		[]model.Effect {
			{
				id = "vi",
				track = "t",
				kind = "convolver",
				asset = "id",
				parameters = []model.Parameter{{"wet", 1.0}},
			},
		},
		"t",
		root,
		RATE,
	)
	testing.expect_value(t, iderr, "")
	if r_id != nil {
		testing.expect_value(t, r_id.tail, 0)
		st, _ := audio.new_rack_state(r_id)
		buf := [4][2]f32{{0.5, -0.25}, {0.1, 0.2}, {0, 0}, {0, 0}}
		audio.rack_process(st, buf[:])
		// PCM16 32767/32768 ~= 0.9999695.
		testing.expect(t, abs(buf[0].x - 0.5) < 1e-4 && abs(buf[0].y - (-0.25)) < 1e-4)
	}
}

@(test)
rack_silence_tails_block_equivalence_and_reset :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	RATE :: 48000
	root := rack_temp_root(t)
	defer os.remove_all(root)

	effects := []model.Effect {
		{
			id = "rm",
			track = "",
			kind = "convolver",
			asset = ":studio",
			parameters = []model.Parameter{{"pre_delay_ms", 10.0}, {"wet", 0.5}},
		},
		{
			id = "lim",
			track = "",
			kind = "limiter",
			parameters = []model.Parameter{{"ceiling_db", -0.5}, {"lookahead_ms", 3.0}},
		},
	}

	r, err := audio.compile_rack(effects, "", root, RATE)
	testing.expect_value(t, err, "")
	if r == nil {return}

	TOTAL :: 4096
	src := make([][2]f32, TOTAL)
	// Short burst in first 64 frames, followed by pure silence for the rest.
	for i in 0 ..< 64 {
		v := f32(0.9 * math.sin(2.0 * math.PI * 500.0 * f64(i) / f64(RATE)))
		src[i] = {v, -0.7 * v}
	}

	ref := make([][2]f32, TOTAL)
	chunked := make([][2]f32, TOTAL)
	copy(ref, src)
	copy(chunked, src)

	s_ref, _ := audio.new_rack_state(r)
	s_chk, _ := audio.new_rack_state(r)

	audio.rack_process(s_ref, ref)

	// Process chunked across irregular block sizes, including pure-silence blocks.
	sizes := [7]int{1, 7, 13, 64, 127, 256, 333}
	pos, si := 0, 0
	for pos < TOTAL {
		n := min(sizes[si % len(sizes)], TOTAL - pos)
		si += 1
		audio.rack_process(s_chk, chunked[pos:pos + n])
		pos += n
	}

	for i in 0 ..< TOTAL {
		testing.expectf(
			t,
			ref[i] == chunked[i],
			"block-size mismatch at %d: ref=%v chk=%v",
			i,
			ref[i],
			chunked[i],
		)
	}

	// Verify tail was NOT skipped on silent input blocks (non-zero reverb energy well past frame 1000).
	tail_energy := 0.0
	for f in ref[1024:] {tail_energy += f64(f.x) * f64(f.x) + f64(f.y) * f64(f.y)}
	testing.expect(t, tail_energy > 0.001)

	// Reset reproduces bit-identical output on a second run.
	rerun := make([][2]f32, TOTAL)
	copy(rerun, src)
	audio.rack_reset(s_ref)
	testing.expect_value(t, s_ref.last_reduction_db, f32(0.0))
	audio.rack_process(s_ref, rerun)
	for i in 0 ..< TOTAL {
		testing.expect(t, rerun[i] == ref[i])
	}
}

@(test)
rack_multiple_independent_states_and_oversized :: proc(t: ^testing.T) {
	rack_arena, s1_arena, s2_arena: vm.Arena
	defer vm.arena_destroy(&rack_arena)
	defer vm.arena_destroy(&s1_arena)
	defer vm.arena_destroy(&s2_arena)

	RATE :: 48000
	root := rack_temp_root(t, vm.arena_allocator(&rack_arena))
	defer os.remove_all(root)

	effects := []model.Effect {
		{
			id = "c",
			track = "",
			kind = "compressor",
			parameters = []model.Parameter{{"threshold_db", -24.0}, {"ratio", 8.0}},
		},
		{id = "v", track = "", kind = "convolver", asset = ":plate"},
		{id = "l", track = "", kind = "limiter"},
	}

	r: ^audio.Rack
	err: string
	{
		context.allocator = vm.arena_allocator(&rack_arena)
		r, err = audio.compile_rack(effects, "", root, RATE)
	}
	testing.expect(t, r != nil && err == "")
	if r == nil {return}

	s1, s1_err := audio.new_rack_state(r, vm.arena_allocator(&s1_arena))
	s2, s2_err := audio.new_rack_state(r, vm.arena_allocator(&s2_arena))
	testing.expect(t, s1 != nil && s1_err == "" && s2 != nil && s2_err == "")
	if s1 == nil || s2 == nil {return}

	// Drive s1 hard while s2 processes silence; s2 must remain completely silent.
	loud := make([][2]f32, 1024, vm.arena_allocator(&s1_arena))
	silent := make([][2]f32, 1024, vm.arena_allocator(&s2_arena))
	for &f, i in loud {
		v := f32(0.95 * math.sin(2.0 * math.PI * 440.0 * f64(i) / f64(RATE)))
		f = {v, v}
	}
	audio.rack_process(s1, loud)
	audio.rack_process(s2, silent)

	testing.expect(t, s1.last_reduction_db < -6.0)
	testing.expect_value(t, s2.last_reduction_db, f32(0.0))
	for f in silent {
		testing.expect(t, f == {0, 0})
	}

	// Oversized WAV IR (> 10s @ 48 kHz after pre_delay or resample) must fail cleanly.
	{
		over_arena: vm.Arena
		defer vm.arena_destroy(&over_arena)
		context.allocator = vm.arena_allocator(&over_arena)

		// 9.9 s mono16 WAV at 48 kHz + 200 ms pre_delay = 10.1 s > CONVOLVER_MAX_IR.
		big_wav := rack_make_wav_mono16_constant(RATE, 475_200, 1000)
		testing.expect(
			t,
			os.write_entire_file(fmt.aprintf("%s/assets/big.wav", root), big_wav) == nil,
		)
		_, oerr := audio.compile_rack(
			[]model.Effect {
				{
					id = "ob",
					track = "t",
					kind = "convolver",
					asset = "big",
					parameters = []model.Parameter{{"pre_delay_ms", 200.0}},
				},
			},
			"t",
			root,
			RATE,
		)
		testing.expect(t, oerr != "")

		// 10.4 s WAV at 24 kHz (250k frames < 480k raw) resampled to 48 kHz = 500k > CONVOLVER_MAX_IR.
		big24 := rack_make_wav_mono16_constant(24000, 250_000, 1000)
		testing.expect(
			t,
			os.write_entire_file(fmt.aprintf("%s/assets/big24.wav", root), big24) == nil,
		)
		_, oerr2 := audio.compile_rack(
			[]model.Effect{{id = "ob2", track = "t", kind = "convolver", asset = "big24"}},
			"t",
			root,
			RATE,
		)
		testing.expect(t, oerr2 != "")
	}

	// Non-finite audio samples are sanitized across the entire chain.
	bad := [16][2]f32 {
		0 = {math.nan_f32(), math.inf_f32(1)},
		1 = {math.inf_f32(-1), 0.5},
	}
	audio.rack_process(s1, bad[:])
	for f in bad {
		testing.expect(t, !math.is_nan(f.x) && !math.is_inf(f.x))
		testing.expect(t, !math.is_nan(f.y) && !math.is_inf(f.y))
	}
}

@(test)
rack_zero_alloc_in_callback :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	alloc := vm.arena_allocator(&a)

	root := rack_temp_root(t, alloc)
	defer os.remove_all(root)

	effects := []model.Effect {
		{id = "c", track = "", kind = "compressor"},
		{id = "v", track = "", kind = "convolver", asset = ":studio"},
		{id = "l", track = "", kind = "limiter"},
	}

	r: ^audio.Rack
	st: ^audio.Rack_State
	err: string
	{
		context.allocator = alloc
		r, err = audio.compile_rack(effects, "", root, 48000)
		testing.expect_value(t, err, "")
		if r == nil {return}
		st, err = audio.new_rack_state(r)
		testing.expect_value(t, err, "")
		if st == nil {return}
	}

	buf := make([][2]f32, 256, alloc)
	for &f, i in buf {
		v := f32(0.8 * math.sin(2.0 * math.PI * 300.0 * f64(i) / 48000.0))
		f = {v, -v}
	}

	tr: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tr, alloc)
	defer mem.tracking_allocator_destroy(&tr)
	{
		context.allocator = mem.tracking_allocator(&tr)
		audio.rack_process(st, buf)
		for &f in buf {f = {}}
		audio.rack_process(st, buf)
		audio.rack_reset(st)
		audio.rack_process(st, buf)
	}
	testing.expect_value(t, tr.total_allocation_count, 0)
	testing.expect_value(t, tr.total_free_count, 0)
}

@(private)
rack_read :: proc(t: ^testing.T, path: string) -> [][2]f32 {
	raw, err := os.read_entire_file(path, context.allocator)
	if !testing.expect(t, err == nil) {return nil}
	pcm, why := audio.parse_wave(raw)
	if !testing.expect_value(t, why, "") {return nil}
	out := make([][2]f32, pcm.frames)
	for &s, i in out {
		for &v, j in s {v = f32(i16(le.unchecked_get_u16le(pcm.data[i * 4 + j * 2:]))) / 32768}
	}
	return out
}

@(private)
rack_close :: proc(a, b: [2]f32, eps: f32 = 1e-6) -> bool {
	return abs(a.x - b.x) < eps && abs(a.y - b.y) < eps
}

// At 48 kHz and 120 BPM one tick is 25 frames. The source and dry
// reference share a sample but have different faders, inserts and routes.
@(private)
rack_project :: proc(t: ^testing.T) -> (model.Project, string) {
	p, root := project(t, rack_make_wav_mono16_constant(48000, 1, 16384))
	half_db :: -6.020599913279624
	p.patterns[0].length = 1
	p.tracks = []model.Track {
		{id = "verb"},
		{id = "dry", pan = 1},
		{id = "source", pan = -1, gain_db = half_db},
	}
	p.clips = []model.Clip {
		{id = "a", track = "source", pattern = "pattern"},
		{id = "b", track = "dry", pattern = "pattern"},
	}
	p.routes = []model.Route {
		{source = "source", destination = "verb", gain_db = half_db, send = true},
	}
	p.samples = []model.Sample{{id = "pulse"}, {id = "ir"}}
	ir := make([][2]f32, 9001)
	ir[0] = {0.125, -0.125}
	ir[len(ir) - 1] = {0.5, -0.5}
	testing.expect(
		t,
		os.write_entire_file(
			fmt.aprintf("%s/assets/ir.wav", root),
			rack_make_wav_stereo16(48000, ir),
		) ==
		nil,
	)
	p.effects = []model.Effect {
		{
			id = "c",
			track = "source",
			kind = "compressor",
			parameters = []model.Parameter{{"ratio", 1}, {"makeup_db", half_db}},
		},
		{
			id = "r",
			track = "verb",
			kind = "convolver",
			asset = "ir",
			parameters = []model.Parameter{{"wet", 1}, {"pre_delay_ms", 1}},
		},
		{id = "l", kind = "limiter", parameters = []model.Parameter{{"true_peak", 1}}},
	}
	p.tracks = slice.clone(p.tracks)
	p.clips = slice.clone(p.clips)
	p.routes = slice.clone(p.routes)
	p.samples = slice.clone(p.samples)
	p.effects = slice.clone(p.effects)
	for &fx in p.effects {fx.parameters = slice.clone(fx.parameters)}
	return p, root
}

@(test)
rack_engine_routes_latency_tails_render_and_stems :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := rack_project(t)
	defer os.remove_all(root)
	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(t, plan.length, 25)
	testing.expect_value(t, plan.latency, 192 + dsp.LIM_TP_DELAY)
	testing.expect_value(t, plan.frames, 9049)

	whole, err_a := audio.prepare_cursor(plan)
	parts, err_b := audio.prepare_cursor(plan)
	if !testing.expect(t, err_a == "" && err_b == "") {return}
	n := plan.frames + 100
	reference := make([][2]f32, n)
	live := make([][2]f32, n)
	levels := new(audio.Levels)
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		audio.process(plan, &whole, reference, false)
		sizes := [?]int{1, 3, 64, 65, 217, 513, 1025, 4096}
		for at, i := 0, 0; at < n; i += 1 {
			end := min(n, at + sizes[i % len(sizes)])
			audio.process_metered(plan, &parts, live[at:end], false, levels)
			at = end
		}
	}
	testing.expect_value(t, parts.frame, plan.frames)
	testing.expect_value(t, whole.frame, plan.frames)
	for s, i in live {
		expected: [2]f32
		switch i {
		case 0:
			expected = {0.125, 0.5}
		case 48:
			expected = {0.0078125, 0}
		case 9048:
			expected = {0.03125, 0}
		}
		if !testing.expectf(
			t,
			s == reference[i] && rack_close(s, expected, 1e-6),
			"frame %d live %v offline %v expected %v",
			i,
			s,
			reference[i],
			expected,
		) {return}
	}
	output := fmt.aprintf("%s/mix.wav", root)
	stats, why := audio.render(&p, root, output, 48000)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, stats.frames, plan.frames)
	wav := rack_read(t, output)
	stem_dir := fmt.aprintf("%s/stems", root)
	stems, stem_err := audio.stems(&p, root, stem_dir, 48000)
	if !testing.expect_value(t, stem_err, "") {return}
	testing.expect_value(t, stems.frames, plan.frames)
	source := rack_read(t, fmt.aprintf("%s/source.wav", stem_dir))
	dry := rack_read(t, fmt.aprintf("%s/dry.wav", stem_dir))
	bus := rack_read(t, fmt.aprintf("%s/verb.wav", stem_dir))
	for frame, i in wav {
		if !testing.expect(
			t,
			rack_close(frame, reference[i], 1e-5) &&
			frame == source[i] + dry[i] &&
			source[i].y == 0 &&
			dry[i].x == 0 &&
			bus[i] == {},
		) {return}
	}
}

@(test)
rack_engine_solo_return_and_muted_tail :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := rack_project(t)
	defer os.remove_all(root)
	for solo in ([?]int{0, 2, -1}) {
		p.tracks[0].muted = solo < 0
		p.tracks[0].solo = solo == 0
		p.tracks[2].solo = solo == 2
		plan, err := audio.compile(&p, root, 48000)
		if !testing.expect_value(t, err, "") {return}
		cursor, why := audio.prepare_cursor(plan)
		if !testing.expect_value(t, why, "") {return}
		buf := make([][2]f32, 9049)
		audio.process(plan, &cursor, buf, false)
		if solo < 0 {
			testing.expect_value(t, plan.frames, 25)
			testing.expect(t, rack_close(buf[0], {0.125, 0.5}) && buf[9048] == {})
		} else {
			testing.expect_value(t, plan.frames, 9049)
			testing.expect(t, rack_close(buf[9048], {0.03125, 0}))
			testing.expect(t, rack_close(buf[0], {0.125 if solo == 2 else 0, 0}))
		}
	}
}

@(test)
rack_engine_seek_short_regions_and_reset :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := rack_project(t)
	defer os.remove_all(root)
	p.patterns[0].length = 3
	p.patterns[0].notes[0].tick = 1
	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, err, "") {return}
	one, err_a := audio.prepare_cursor(plan)
	two, err_b := audio.prepare_cursor(plan)
	if !testing.expect(t, err_a == "" && err_b == "") {return}
	// Warm the first cursor past all four IR tiers. Start the second cold.
	warm := make([][2]f32, plan.frames)
	audio.process(plan, &one, warm, false)
	a1, b1: [1073][2]f32
	levels := new(audio.Levels)
	region := audio.Region{25, 50}
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		audio.seek(plan, &one, 25)
		audio.process_region(plan, &one, a1[:], region)
		for at := 0; at < len(b1); {
			end := min(len(b1), at + 1 + at % 133)
			audio.process_region(plan, &two, b1[at:end], region, levels)
			at = end
		}
	}
	for s, i in a1 {
		expected: [2]f32
		if i % 25 == 0 {expected = {0.125, 0.5}}
		if !testing.expectf(
			t,
			s == b1[i] && rack_close(s, expected, 1e-6),
			"frame %d: %v vs %v",
			i,
			s,
			b1[i],
		) {return}
	}
	testing.expect_value(t, one.frame, 25 + len(a1) % 25)
	testing.expect_value(t, two.frame, one.frame)
	audio.seek(plan, &one, 26)
	audio.process(plan, &one, a1[:], false)
	for s in a1 {if !testing.expect(t, s == {}) {return}}
	audio.seek(plan, &two, 0)
	audio.process_metered(plan, &two, b1[:], true, levels)
	for s, i in b1 {
		expected: [2]f32
		if i % 75 == 25 {expected = {0.125, 0.5}}
		if i % 75 == 73 {expected = {0.0078125, 0}}
		if !testing.expect(t, rack_close(s, expected, 1e-6)) {return}
	}
}

@(test)
rack_lookahead_meters_follow_audible_frames :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := rack_project(t)
	defer os.remove_all(root)
	p.patterns[0].length = 2
	p.patterns[0].notes[0].tick = 1
	for routed in ([2]bool{true, false}) {
		if !routed {
			p.routes = nil
			p.effects = p.effects[2:]
		}
		plan, err := audio.compile(&p, root, 48000)
		if !testing.expect_value(t, err, "") {return}
		c, why := audio.prepare_cursor(plan)
		if !testing.expect_value(t, why, "") {return}
		levels := new(audio.Levels)
		block: [25][2]f32
		for _ in 0 ..< 2 {
			audio.seek(plan, &c, 0)
			audio.process_metered(plan, &c, block[:], false, levels)
			testing.expect(t, levels.peaks[1] == {} && levels.peaks[2] == {})
			audio.process_metered(plan, &c, block[:1], false, levels)
			testing.expect(t, levels.peaks[1] == {0, 0.5})
			testing.expect(t, levels.peaks[2] == {0.125 if routed else 0.25, 0})
			audio.process_metered(plan, &c, block[:], false, levels)
			testing.expect(t, levels.peaks[1] == {} && levels.peaks[2] == {})
		}
	}
}

@(test)
rack_impulse_conversion_preserves_off_grid_reflections :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	root := rack_temp_root(t)
	defer os.remove_all(root)
	ir := make([][2]f32, 512)
	// Decimating by two with point sampling drops this reflection and
	// aliases the right channel's Nyquist component to DC.
	ir[201].x = 0.5
	for &s, i in ir {s.y = 0.25 if i % 2 == 0 else -0.25}
	wav := rack_make_wav_stereo16(96000, ir)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/offgrid.wav", root), wav) == nil)
	effects := []model.Effect {
		{
			id = "r",
			kind = "convolver",
			asset = "offgrid",
			parameters = []model.Parameter{{"wet", 1}},
		},
	}
	rack, why := audio.compile_rack(effects, "", root, 48000)
	if !testing.expect_value(t, why, "") {return}
	state, err := audio.new_rack_state(rack)
	if !testing.expect_value(t, err, "") {return}
	out: [256][2]f32
	out[0] = {1, 1}
	audio.rack_process(state, out[:])
	testing.expect(t, out[100].x > 0.3 && abs(out[100].x - out[101].x) < 1e-5)
	mass, alias: f32
	for s in out[32:224] {
		mass += s.x
		alias = max(alias, abs(s.y))
	}
	testing.expect(t, abs(mass - 0.5) < 1e-4)
	testing.expect(t, alias < 1e-4)
}

@(test)
rack_pre_fader_detector_master_link_and_bypass :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root := project(t, rack_make_wav_mono16_constant(48000, 2500, 16384))
	defer os.remove_all(root)
	QUARTER_DB :: -12.041199826559248
	p.tracks = []model.Track {
		{id = "source", gain_db = QUARTER_DB, pan = -1},
		{id = "right", pan = 1},
	}
	p.clips = []model.Clip {
		{id = "l", track = "source", pattern = "pattern"},
		{id = "r", track = "right", pattern = "pattern"},
	}
	p.effects = []model.Effect {
		{
			id = "cmp",
			track = "source",
			kind = "compressor",
			parameters = []model.Parameter {
				{"threshold_db", QUARTER_DB},
				{"knee_db", 0},
				{"attack_ms", 0.05},
			},
		},
		{id = "lim", kind = "limiter", parameters = []model.Parameter{{"ceiling_db", QUARTER_DB}}},
	}
	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, err, "") {return}
	c, why := audio.prepare_cursor(plan)
	if !testing.expect_value(t, why, "") {return}
	buf: [1024][2]f32
	levels := new(audio.Levels)
	audio.process_metered(plan, &c, buf[:], false, levels)
	audio.process_metered(plan, &c, buf[:], false, levels)
	// Input is +6.02 dB above threshold before the -12.04 dB fader.
	// A post-fader detector would see no reduction. The right channel
	// drives exactly 6.02 dB of linked gain reduction on the master.
	left := 0.125 * f32(math.pow(2.0, -0.75))
	testing.expect(t, rack_close(levels.peaks[0], {left, 0}))
	testing.expect(t, rack_close(levels.peaks[1], {0, 0.5}))
	testing.expect(t, rack_close(buf[0], {left * 0.5, 0.25}))
	for &fx in p.effects {fx.bypassed = true}
	dry, dry_err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, dry_err, "") {return}
	testing.expect(t, dry.latency == 0 && dry.frames == 2500 && dry.routing == nil)
	// An unprepared cursor cannot accidentally play unprotected material.
	unprepared: audio.Cursor
	audio.process(plan, &unprepared, buf[:], false)
	testing.expect(t, buf == {})
	audio.process(dry, &unprepared, buf[:], false)
	for frame in buf {if !testing.expect(t, frame == {0.125, 0.5}) {return}}
}

@(test)
rack_snapshot_shared_voice_ir_and_replacement :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := project(t, rack_make_wav_mono16_constant(48000, 64, 24576))
	defer os.remove_all(root)
	p.tracks = []model.Track{{id = "left", pan = -1}, {id = "right", pan = 1}}
	p.clips = []model.Clip {
		{id = "a", track = "left", pattern = "pattern"},
		{id = "b", track = "right", pattern = "pattern", tick = 3},
	}
	p.effects = []model.Effect {
		{
			id = "one",
			track = "left",
			kind = "convolver",
			asset = "pulse",
			parameters = []model.Parameter{{"wet", 1}},
		},
		{
			id = "two",
			track = "right",
			kind = "convolver",
			asset = "pulse",
			parameters = []model.Parameter{{"wet", 1}},
		},
	}
	first, why := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, why, "") {return}
	testing.expect(
		t,
		first.inserts.tracks[0].stages[0].kernel == first.inserts.tracks[1].stages[0].kernel,
	)
	testing.expect_value(t, first.lanes[0][0].source[0].x, 0.75)
	path := fmt.aprintf("%s/assets/pulse.wav", root)
	testing.expect(
		t,
		os.write_entire_file(path, rack_make_wav_mono16_constant(48000, 64, 16384)) == nil,
	)
	second, err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, err, "") {return}
	testing.expect(t, os.remove(path) == nil)
	// Render after removal. Both generations own their original audio,
	// independently normalized IR and disjoint per-track histories.
	for plan, i in ([2]^audio.Plan{first, second}) {
		cursor, problem := audio.prepare_cursor(plan)
		if !testing.expect_value(t, problem, "") {return}
		testing.expect(
			t,
			cursor.inserts.tracks[0].convolvers[0] != cursor.inserts.tracks[1].convolvers[0],
		)
		buf: [256][2]f32
		audio.process(plan, &cursor, buf[:], false)
		expected := f32(0.75 / 8) if i == 0 else f32(0.5 / 8)
		testing.expect(t, rack_close(buf[0], {expected, 0}))
		testing.expect(t, rack_close(buf[75], {expected * 52, expected}))
		testing.expect(t, rack_close(buf[201], {0, expected}))
		audio.seek(plan, &cursor, 0)
		irregular: [256][2]f32
		for at in 0 ..< len(buf) {audio.process(plan, &cursor, irregular[at:at + 1], false)}
		testing.expect(t, irregular == buf)
	}
}

@(test)
rack_dry_gain_has_no_tail_and_missing_active_ir_fails :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := rack_project(t)
	defer os.remove_all(root)
	p.effects[1].parameters = []model.Parameter{{"gain_db", -6.020599913279624}, {"wet", 0}}
	plan, why := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, plan.frames, plan.length)
	cursor, err := audio.prepare_cursor(plan)
	if !testing.expect_value(t, err, "") {return}
	testing.expect(t, cursor.inserts.tracks[0].convolvers[0] == nil)
	buf: [64][2]f32
	audio.process(plan, &cursor, buf[:], false)
	testing.expect(t, rack_close(buf[0], {0.15625, 0.5}))
	testing.expect(t, os.remove(fmt.aprintf("%s/assets/ir.wav", root)) == nil)
	p.effects[1].parameters = nil
	bad, missing := audio.compile(&p, root, 48000)
	testing.expect(t, bad == nil && strings.contains(missing, "assets/ir.wav"))
	output := fmt.aprintf("%s/bad.wav", root)
	_, failure := audio.render(&p, root, output, 48000)
	testing.expect(t, strings.contains(failure, "assets/ir.wav") && !os.exists(output))
	p.effects[1].bypassed = true
	_, bypass_err := audio.compile(&p, root, 48000)
	testing.expect_value(t, bypass_err, "")
}

@(test)
rack_listen_exclusive_bus_and_lanes :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := rack_project(t)
	defer os.remove_all(root)
	p.tracks[1].solo = true
	// Saved dry solo and explicit bus listening are independent.
	dry, err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, err, "") {return}
	testing.expect(t, dry.source_audible[1] && !dry.source_audible[2])
	only := audio.Listen {
		bus  = "verb",
		solo = []audio.Lane_ID{{"source", "pulse"}},
	}
	wet, problem := audio.compile(&p, root, 48000, only)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect(t, p.tracks[1].solo && !p.tracks[0].solo)
	testing.expect(t, wet.source_audible[2] && !wet.source_audible[1])
	testing.expect(t, !wet.source_audible[0] && audio.routed_bus_active(wet, 0))
	c, why := audio.prepare_cursor(wet)
	if !testing.expect_value(t, why, "") {return}
	buf: [128][2]f32
	audio.process(wet, &c, buf[:], false)
	testing.expect(t, buf[0] == {} && rack_close(buf[48], {0.0078125, 0}))
	stats, bounce_err := audio.render(&p, root, "", 48000, listen = only)
	testing.expect(t, bounce_err == "" && stats.frames == 9049 && abs(stats.peak - 0.03125) < 1e-6)
	only.mute = only.solo
	silent, silent_err := audio.compile(&p, root, 48000, only)
	if !testing.expect_value(t, silent_err, "") {return}
	testing.expect(t, silent.voices == 0 && silent.frames == 25)
	only.mute = nil
	p.tracks[0].muted = true
	blocked, muted_err := audio.compile(&p, root, 48000, only)
	testing.expect(t, muted_err == "" && blocked.voices == 0 && blocked.frames == 25)
}

@(test)
rack_listen_filters_before_asset_load_and_voice_limit :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := project(t, rack_make_wav_mono16_constant(48000, 1, 16384))
	defer os.remove_all(root)
	p.samples = []model.Sample{{id = "pulse"}, {id = "offline"}}
	p.tracks = []model.Track{{id = "left", pan = -1}, {id = "right", pan = 1}}
	p.clips = []model.Clip{{"a", "left", "pattern", 0, false}, {"b", "right", "pattern", 0, false}}
	p.patterns[0].notes = make([]model.Note, 66)
	for &note, i in p.patterns[0].notes {
		note = {fmt.aprintf("n%d", i), "offline" if i > 0 else "pulse", 0, 60, 127, 0}
	}
	lanes := []audio.Lane_ID{{"left", "pulse"}, {"right", "pulse"}}
	filter := audio.Listen {
		mute = lanes[1:],
		solo = lanes,
	}
	plan, err := audio.compile(&p, root, 48000, filter)
	if !testing.expect_value(t, err, "") {return}
	testing.expect(t, plan.voices == 1 && plan.frames == 2500 && plan.routing == nil)
	testing.expect(t, plan.source_audible[0] && !plan.source_audible[1])
	c: audio.Cursor
	buf: [8][2]f32
	audio.process(plan, &c, buf[:], false)
	testing.expect(t, buf[0] == {0.5, 0})
	filter.mute = nil
	both, both_err := audio.compile(&p, root, 48000, filter)
	if !testing.expect_value(t, both_err, "") {return}
	c = {}
	audio.process(both, &c, buf[:], false)
	testing.expect(t, buf[0] == {0.5, 0.5})
	for bad in ([]audio.Listen{{bus = "ghost"}, {mute = []audio.Lane_ID{{"left", "missing"}}}, {solo = []audio.Lane_ID{{"ghost", "pulse"}}}, {solo = []audio.Lane_ID{{"left", "pulse"}, {"left", "pulse"}}}}) {
		_, problem := audio.compile(&p, root, 48000, bad)
		testing.expect(t, strings.contains(problem, "listen"))
	}
}
