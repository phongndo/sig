package convolution_tests

import "../../src/dsp"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:slice"
import "core:testing"
import "core:time"

@(private = "file")
direct_convolve :: proc(
	input: [][2]f32,
	ir: [][2]f32,
	pre_delay: int,
	out: [][2]f32,
	params: dsp.Convolver_Params,
) {
	wet := clamp(params.wet, 0, 1)
	dry := 1 - wet
	for n in 0 ..< len(input) {
		xl := input[n].x if (!math.is_nan(input[n].x) && !math.is_inf(input[n].x)) else 0
		xr := input[n].y if (!math.is_nan(input[n].y) && !math.is_inf(input[n].y)) else 0
		wl, wr: f64
		for m in 0 ..< len(ir) {
			idx := n - pre_delay - m
			if idx < 0 {break}
			s := input[idx]
			sl := f64(s.x) if (!math.is_nan(s.x) && !math.is_inf(s.x)) else 0
			sr := f64(s.y) if (!math.is_nan(s.y) && !math.is_inf(s.y)) else 0
			wl += sl * f64(ir[m].x)
			wr += sr * f64(ir[m].y)
		}
		out[n].x = (dry * xl + wet * f32(wl)) * params.gain
		out[n].y = (dry * xr + wet * f32(wr)) * params.gain
	}
}

@(private = "file")
next_rand :: proc(seed: ^u32) -> f32 {
	x := seed^
	x ~= x << 13
	x ~= x >> 17
	x ~= x << 5
	seed^ = x
	return f32(f64(x) / 2147483648.0 - 1.0)
}

@(test)
convolver_validation_and_latency :: proc(t: ^testing.T) {
	testing.expect_value(t, dsp.convolver_latency(), 0)
	a: vm.Arena
	defer vm.arena_destroy(&a)
	alloc := vm.arena_allocator(&a)

	_, _, err := dsp.convolver_init(nil, 0, alloc)
	testing.expect(t, err != "")

	one := [1][2]f32{{1, 1}}
	_, _, err = dsp.convolver_init(one[:], -1, alloc)
	testing.expect(t, err != "")
	_, _, err = dsp.convolver_init(one[:], dsp.CONVOLVER_MAX_IR, alloc)
	testing.expect(t, err != "")

	bad_nan := [2][2]f32{{1, 0}, {math.nan_f32(), 0}}
	_, _, err = dsp.convolver_init(bad_nan[:], 0, alloc)
	testing.expect(t, err != "")

	bad_inf := [2][2]f32{{0, math.inf_f32(1)}, {0, 0}}
	_, _, err = dsp.convolver_init(bad_inf[:], 0, alloc)
	testing.expect(t, err != "")
}

@(test)
convolver_impulse_exact_spontaneous_tail_and_silence :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	alloc := vm.arena_allocator(&a)

	// Asymmetric stereo IR crossing multiple partition boundaries (length = 3*BLOCK + 37).
	ir_len := dsp.CONVOLVER_BLOCK * 3 + 37
	ir := make([][2]f32, ir_len, alloc)
	seed: u32 = 0x1357_2468
	for i in 0 ..< ir_len {
		decay := f32(math.exp(-3.0 * f64(i) / f64(ir_len)))
		ir[i] = {next_rand(&seed) * decay, next_rand(&seed) * decay * 0.5}
	}

	kernel, state, err := dsp.convolver_init(ir, 0, alloc)
	if !testing.expect(t, err == "" && kernel != nil && state != nil, err) {return}

	// Unit impulse at sample 0 followed by silence: must reproduce IR + decay to silence!
	total := ir_len + 2 * dsp.CONVOLVER_BLOCK
	buf := make([][2]f32, total, alloc)
	buf[0] = {1, 1}
	params := dsp.Convolver_Params {
		wet  = 1,
		gain = 1,
	}
	// Process in irregular blocks crossing partition boundaries.
	splits := [?]int{1, 7, 17, 63, 64, 127, 128, 255, 256, 313}
	at := 0
	si := 0
	for at < total {
		n := min(splits[si % len(splits)], total - at)
		dsp.convolver_process(kernel, state, buf[at:at + n], params)
		at += n
		si += 1
	}

	max_err := f32(0)
	for i in 0 ..< ir_len {
		max_err = max(max_err, abs(buf[i].x - ir[i].x), abs(buf[i].y - ir[i].y))
	}
	testing.expect(t, max_err < 1e-5, fmt.tprintf("impulse max_err=%g", max_err))
	for i in ir_len ..< total {
		testing.expect(t, abs(buf[i].x) < 1e-5 && abs(buf[i].y) < 1e-5)
	}

	// Silence after reset stays strictly zero.
	dsp.convolver_reset(state)
	silent: [512][2]f32
	dsp.convolver_process(kernel, state, silent[:], params)
	for s in silent {
		testing.expect(t, s == [2]f32{})
	}
}

@(test)
convolver_random_differential_blocks_reset_predelay_and_nan :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	alloc := vm.arena_allocator(&a)

	// Test short direct-only IR, boundary IR, multi-partition IR, and pre-delay cases.
	Case :: struct {
		ir_len:    int,
		pre_delay: int,
		wet:       f32,
		gain:      f32,
	}
	cases := [?]Case {
		{ir_len = 1, pre_delay = 0, wet = 1, gain = 1},
		{ir_len = 63, pre_delay = 0, wet = 0.5, gain = 0.8},
		{ir_len = dsp.CONVOLVER_BLOCK, pre_delay = 0, wet = 1, gain = 1},
		{ir_len = dsp.CONVOLVER_BLOCK + 1, pre_delay = 0, wet = 1, gain = 1},
		{ir_len = dsp.CONVOLVER_BLOCK * 4 + 73, pre_delay = 0, wet = 0.7, gain = 1.2},
		{ir_len = 300, pre_delay = 100, wet = 1, gain = 1},
		{ir_len = 300, pre_delay = dsp.CONVOLVER_BLOCK + 50, wet = 0.6, gain = 1},
	}

	seed: u32 = 0xCAFE_BABE
	sig_len := dsp.CONVOLVER_BLOCK * 6 + 91
	input := make([][2]f32, sig_len, alloc)
	for i in 0 ..< sig_len {
		input[i] = {next_rand(&seed) * 0.5, next_rand(&seed) * 0.5}
	}
	// Inject NaN and +/-Inf into signal to verify finite sanitization matches reference.
	input[13] = {math.nan_f32(), math.inf_f32(1)}
	input[dsp.CONVOLVER_BLOCK + 5] = {math.inf_f32(-1), math.nan_f32()}

	ref := make([][2]f32, sig_len, alloc)
	out_a := make([][2]f32, sig_len, alloc)
	out_b := make([][2]f32, sig_len, alloc)

	for tc in cases {
		ir := make([][2]f32, tc.ir_len, alloc)
		for i in 0 ..< tc.ir_len {
			decay :=
				f32(math.exp(-2.5 * f64(i) / f64(max(1, tc.ir_len)))) /
				f32(math.sqrt(f64(tc.ir_len)))
			ir[i] = {next_rand(&seed) * decay, next_rand(&seed) * decay}
		}
		params := dsp.Convolver_Params {
			wet  = tc.wet,
			gain = tc.gain,
		}
		direct_convolve(input, ir, tc.pre_delay, ref, params)

		kernel, err := dsp.convolver_kernel_init(ir, tc.pre_delay, alloc)
		if !testing.expect(t, err == "" && kernel != nil, err) {return}
		// Two independent states sharing one read-only kernel.
		st_a, err_a := dsp.convolver_state_init(kernel, alloc)
		st_b, err_b := dsp.convolver_state_init(kernel, alloc)
		if !testing.expect(t, err_a == "" && err_b == "") {return}

		// Monolithic block on st_a vs tiny/irregular blocks on st_b.
		copy(out_a, input)
		dsp.convolver_process(kernel, st_a, out_a, params)

		copy(out_b, input)
		sizes := [?]int{1, 3, 17, 64, 127, 128, 256, 513}
		for at, si := 0, 0; at < sig_len; si += 1 {
			n := min(sizes[si % len(sizes)], sig_len - at)
			dsp.convolver_process(kernel, st_b, out_b[at:at + n], params)
			at += n
		}

		max_err := f32(0)
		for i in 0 ..< sig_len {
			testing.expect(t, !math.is_nan(out_a[i].x) && !math.is_inf(out_a[i].x))
			testing.expect(t, !math.is_nan(out_a[i].y) && !math.is_inf(out_a[i].y))
			// Differing block sizes must agree bit-for-bit!
			testing.expect(t, out_a[i] == out_b[i])
			max_err = max(max_err, abs(out_a[i].x - ref[i].x), abs(out_a[i].y - ref[i].y))
		}
		testing.expect(
			t,
			max_err < 1e-4,
			fmt.tprintf("case ir=%d pre=%d max_err=%g", tc.ir_len, tc.pre_delay, max_err),
		)

		// Reset clears ringing state and reproduces identical output on second pass.
		dsp.convolver_reset(st_a)
		copy(out_b, input)
		dsp.convolver_process(kernel, st_a, out_b, params)
		for i in 0 ..< sig_len {
			testing.expect(t, out_a[i] == out_b[i])
		}
	}
}

@(test)
convolver_long_ir_bounded_reset_and_zero_alloc :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	alloc := vm.arena_allocator(&a)

	// 1) Verify full 10s @ 48 kHz IR compiles, executes with 0 RT allocs, and resets in O(1).
	ir10 := make([][2]f32, dsp.CONVOLVER_MAX_IR, alloc)
	ir10[0] = {0.8, 0}
	ir10[4095] = {0, 0.5}
	ir10[len(ir10) - 1] = {-0.375, 0.25}
	k10, st10, err10 := dsp.convolver_init(ir10, 0, alloc)
	if !testing.expect(t, err10 == "" && k10 != nil && st10 != nil, err10) {return}

	// 2) Verify exact final tap across a full 1s (48,000-frame) IR.
	ir1 := make([][2]f32, 48_000, alloc)
	ir1[0] = {0.75, 0}
	ir1[len(ir1) - 1] = {0, 0.5}
	k1, st1, err1 := dsp.convolver_init(ir1, 0, alloc)
	if !testing.expect(t, err1 == "" && k1 != nil && st1 != nil, err1) {return}

	// Enforce zero heap allocations inside convolver_process and convolver_reset.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	prev := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = prev

	params := dsp.Convolver_Params {
		wet  = 1,
		gain = 1,
	}
	blk: [256][2]f32
	blk[0] = {1, 1}
	dsp.convolver_process(k10, st10, blk[:], params)
	testing.expect(t, abs(blk[0].x - 0.8) < 1e-6 && abs(blk[0].y) < 1e-6)
	found_10s, found_10s_end := false, false
	for total := 256; total < len(ir10) + 256; total += len(blk) {
		blk = {}
		dsp.convolver_process(k10, st10, blk[:], params)
		for s, j in blk {
			if total + j == 4095 {
				testing.expect(t, abs(s.y - 0.5) < 1e-5)
				found_10s = true
			}
			if total + j == len(ir10) - 1 {
				testing.expect(t, abs(s.x + 0.375) < 1e-5 && abs(s.y - 0.25) < 1e-5)
				found_10s_end = true
			}
		}
	}
	testing.expect(t, found_10s && found_10s_end)
	for tier in st10.tiers {testing.expect(t, tier.fdl_valid == tier.parts && tier.parts > 0)}

	// Reset on 10s IR must be O(1) and immediately silence any in-flight FDL tail.
	dsp.convolver_reset(st10)
	for tier in st10.tiers {
		testing.expect_value(t, tier.fdl_valid, 0)
		testing.expect(
			t,
			!tier.tail_valid && !tier.next_ready && !tier.overlap_valid && !tier.work_active,
		)
	}
	blk = {}
	dsp.convolver_process(k10, st10, blk[:], params)
	for s in blk {testing.expect(t, s == [2]f32{})}

	// Advance through full 1s IR to verify exact final tap at sample 47,999.
	blk = {}
	blk[0] = {1, 1}
	dsp.convolver_process(k1, st1, blk[:], params)
	testing.expect(t, abs(blk[0].x - 0.75) < 1e-6)
	found_1s_end := false
	for total := 256; total < len(ir1) + 256; total += len(blk) {
		blk = {}
		dsp.convolver_process(k1, st1, blk[:], params)
		for s, j in blk {
			if total + j == len(ir1) - 1 {
				testing.expect(t, abs(s.y - 0.5) < 1e-4)
				found_1s_end = true
			}
		}
	}
	testing.expect(t, found_1s_end)

	testing.expect_value(t, track.total_allocation_count, 0)
	testing.expect_value(t, len(track.allocation_map), 0)
}

// A sparse FIR reference lets us check the entire stereo response, including
// overlapping partitions and frequency-domain ring wrap, without quadratic cost.
@(test)
convolver_tier_boundaries_and_stereo_overlap :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	DELAY :: 9
	taps := [?]int{9, 63, 64, 65, 511, 512, 513, 2047, 2048, 2049, 8191, 8192, 8193, 27026}
	ir := make([][2]f32, taps[len(taps) - 1] + 1 - DELAY)
	seed: u32 = 0xA12B_4321
	for lag in taps {
		ir[lag - DELAY] = {next_rand(&seed), next_rand(&seed)}
	}
	k, state, why := dsp.convolver_init(ir, DELAY)
	if !testing.expect_value(t, why, "") {return}
	signal := make([][2]f32, 60001)
	for &s in signal {s = {next_rand(&seed), next_rand(&seed)}}
	total := len(signal) + k.total_frames + 8192
	whole := make([][2]f32, total)
	chunks := make([][2]f32, total)
	copy(whole, signal)
	copy(chunks, signal)
	dsp.convolver_process(k, state, whole, {wet = 1, gain = 1})
	dsp.convolver_reset(state)
	sizes := [?]int{1, 3, 17, 63, 64, 65, 257, 1024, 4095}
	for at, i := 0, 0; at < total; i += 1 {
		end := min(total, at + sizes[i % len(sizes)])
		dsp.convolver_process(k, state, chunks[at:end], {wet = 1, gain = 1})
		at = end
	}
	for actual, i in chunks {
		expected: [2]f32
		for lag in taps {
			if i >= lag && i - lag < len(signal) {expected += signal[i - lag] * ir[lag - DELAY]}
		}
		if !testing.expectf(
			t,
			actual == whole[i] &&
			abs(actual.x - expected.x) < 1e-5 &&
			abs(actual.y - expected.y) < 1e-5,
			"frame %d: %v vs %v, ref %v",
			i,
			actual,
			whole[i],
			expected,
		) {return}
	}
}

@(test)
convolver_benchmark :: proc(t: ^testing.T) {
	if !#config(SIG_CONV_BENCH, false) {return}
	a: vm.Arena
	defer vm.arena_destroy(&a)
	alloc := vm.arena_allocator(&a)

	seed: u32 = 0x5160_1234
	bench_one :: proc(label: string, ir_len, blk_size: int, alloc: mem.Allocator, seed: ^u32) {
		ir := make([][2]f32, ir_len, alloc)
		for i in 0 ..< ir_len {
			d := f32(math.exp(-4.0 * f64(i) / f64(ir_len))) / f32(math.sqrt(f64(ir_len)))
			ir[i] = {next_rand(seed) * d, next_rand(seed) * d}
		}
		kernel, state, err := dsp.convolver_init(ir, 0, alloc)
		assert(err == "")
		buf := make([][2]f32, blk_size, alloc)
		// Warm up FDL completely so all tail partitions are active.
		params := dsp.Convolver_Params {
			wet  = 1,
			gain = 1,
		}
		warm_blocks := max(200, (ir_len / blk_size) + 16)
		for _ in 0 ..< warm_blocks {
			for &s in buf {s = {0.1, -0.1}}
			dsp.convolver_process(kernel, state, buf, params)
		}
		N :: 1000
		times: [N]i64
		sum: f64
		for i in 0 ..< N {
			for &s in buf {s = {0.25, -0.25}}
			t0 := time.tick_now()
			dsp.convolver_process(kernel, state, buf, params)
			times[i] = i64(time.tick_since(t0))
			sum += f64(abs(buf[0].x))
		}
		assert(sum > 0)
		slice.sort(times[:])
		fmt.printfln(
			"%-28s p50=%6d  p95=%6d  p99=%6d  max=%7d ns (B=%d)",
			label,
			times[(N - 1) / 2],
			times[(N * 95 - 1) / 100],
			times[(N * 99 - 1) / 100],
			times[N - 1],
			dsp.CONVOLVER_BLOCK,
		)
	}

	bench_one("short 128f IR x 128", 128, 128, alloc, &seed)
	bench_one("short 128f IR x 256", 128, 256, alloc, &seed)
	bench_one("short 256f IR x 256", 256, 256, alloc, &seed)
	bench_one("1s (48k) IR x 64", 48000, 64, alloc, &seed)
	bench_one("1s (48k) IR x 128", 48000, 128, alloc, &seed)
	bench_one("1s (48k) IR x 256", 48000, 256, alloc, &seed)
	bench_one("10s (480k) IR x 256", 480000, 256, alloc, &seed)
}
