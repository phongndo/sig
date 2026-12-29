// Standalone DSP effect kernel benchmark (48 kHz interleaved stereo).
// Usage: odin run benchmarks/effects -o:speed [-- --smoke]
package main

import "../../src/dsp"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:time"

RATE :: 48000
SOURCE_FRAMES :: RATE
BLOCK_SIZES :: [3]int{64, 128, 512}

Bench_Stats :: struct {
	p50, p95, p99, worst: i64,
	deadline:             i64,
	missed, blocks:       int,
	ns_per_frame:         f64,
	checksum:             u64,
}

build_source :: proc() -> [][2]f32 {
	out := make([][2]f32, SOURCE_FRAMES)
	for i in 0 ..< SOURCE_FRAMES {
		t := f64(i) / f64(RATE)
		// Rich non-silent stereo signal with periodic +6 dBFS bursts.
		env := 1.8 if (i % 4800) < 960 else 0.35
		l :=
			env *
			(0.65 * math.sin(math.TAU * 220.0 * t) +
					0.25 * math.sin(math.TAU * 1117.0 * t) +
					0.10 * math.sin(math.TAU * 4321.0 * t))
		r :=
			env *
			(0.55 * math.sin(math.TAU * 220.0 * t + 0.7) +
					0.30 * math.sin(math.TAU * 997.0 * t + 1.3) +
					0.15 * math.sin(math.TAU * 3571.0 * t))
		out[i] = {f32(l), f32(r)}
	}
	return out
}

build_ir :: proc(frames: int) -> [][2]f32 {
	ir := make([][2]f32, frames)
	state: u64 = 0x9e3779b97f4a7c15
	next_f32 :: proc(s: ^u64) -> f32 {
		x := s^
		x ~= x >> 12
		x ~= x << 25
		x ~= x >> 27
		s^ = x
		v := (x * 0x2545F4914F6CDD1D) >> 40
		return f32(v) / f32(1 << 23) - 1.0
	}
	decay := 6.0 / f64(frames)
	ir[0] = {0.8, 0.8}
	for i in 1 ..< frames {
		env := f32(math.exp(-decay * f64(i))) * 0.08
		ir[i] = {env * next_f32(&state), env * next_f32(&state)}
	}
	return ir
}

hash_block :: proc(h: u64, buf: [][2]f32) -> u64 {
	acc := h
	for s in buf {
		lx := transmute(u32)s.x
		rx := transmute(u32)s.y
		if (lx & 0x7fff_ffff) == 0 {lx = 0}
		if (rx & 0x7fff_ffff) == 0 {rx = 0}
		acc ~= u64(lx) | (u64(rx) << 32)
		acc *= 1099511628211
	}
	return acc
}

fill_block :: proc(dst, src: [][2]f32, pos: ^int) {
	n := len(dst)
	off := pos^
	first := min(n, len(src) - off)
	copy(dst[:first], src[off:off + first])
	if first < n {
		copy(dst[first:], src[:n - first])
	}
	pos^ = (off + n) % len(src)
}

summarize :: proc(times: []i64, block_size: int, checksum: u64) -> Bench_Stats {
	total_ns: i64 = 0
	deadline := i64(block_size) * 1_000_000_000 / RATE
	missed := 0
	for dt in times {
		total_ns += dt
		if dt > deadline {missed += 1}
	}
	slice.sort(times)
	n := len(times)
	return Bench_Stats {
		p50 = times[(n - 1) / 2],
		p95 = times[(n * 95 - 1) / 100],
		p99 = times[(n * 99 - 1) / 100],
		worst = times[n - 1],
		deadline = deadline,
		missed = missed,
		blocks = n,
		ns_per_frame = f64(total_ns) / f64(n * block_size),
		checksum = checksum,
	}
}

print_row :: proc(label: string, block_size: int, st: Bench_Stats) {
	fmt.printf(
		"%-30s %4d %8d %8d %8d %8d  %4d/%-4d %8.1f  %016x\n",
		label,
		block_size,
		st.p50,
		st.p95,
		st.p99,
		st.worst,
		st.missed,
		st.blocks,
		st.ns_per_frame,
		st.checksum,
	)
}

print_config :: proc(label: string, init_ns, allocs, bytes: i64, latency: int) {
	fmt.printf(
		"%-30s  init=%8d ns  allocs=%-3d  bytes=%-10d  latency=%d frames\n",
		label,
		init_ns,
		allocs,
		bytes,
		latency,
	)
}

bench_compressor :: proc(src: [][2]f32, smoke: bool) {
	label :: "compressor (par+knee+hp)"
	params := dsp.Compressor_Params {
		threshold_db = -18.0,
		ratio        = 4.0,
		knee_db      = 8.0,
		attack_ms    = 5.0,
		release_ms   = 80.0,
		makeup_db    = 3.0,
		mix          = 0.5,
		detector_hp  = 80.0,
		bypass       = false,
	}

	tr: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tr, context.allocator)
	defer mem.tracking_allocator_destroy(&tr)
	t0 := time.tick_now()
	comp := new(dsp.Compressor, mem.tracking_allocator(&tr))
	ok := dsp.compressor_init(comp, RATE, params)
	t1 := time.tick_now()
	assert(ok)
	defer free(comp, mem.tracking_allocator(&tr))
	print_config(
		label,
		i64(time.tick_diff(t0, t1)),
		tr.total_allocation_count,
		tr.peak_memory_allocated,
		0,
	)

	n_blocks := 64 if smoke else 2000
	warm := 16 if smoke else 64
	times := make([]i64, n_blocks)
	defer delete(times)
	work := make([][2]f32, 512)
	defer delete(work)

	for sz in BLOCK_SIZES {
		dsp.compressor_reset(comp)
		pos := 0
		buf := work[:sz]
		checksum: u64 = 14695981039346656037
		saved_alloc, saved_temp := context.allocator, context.temp_allocator
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		for _ in 0 ..< warm {
			fill_block(buf, src, &pos)
			_ = dsp.compressor_process(comp, buf)
		}
		for i in 0 ..< n_blocks {
			fill_block(buf, src, &pos)
			s := time.tick_now()
			_ = dsp.compressor_process(comp, buf)
			times[i] = i64(time.tick_diff(s, time.tick_now()))
			checksum = hash_block(checksum, buf)
		}
		context.allocator, context.temp_allocator = saved_alloc, saved_temp
		print_row(label, sz, summarize(times, sz, checksum))
	}
}

bench_limiter :: proc(src: [][2]f32, true_peak: bool, smoke: bool) {
	label := "limiter (4x true-peak)" if true_peak else "limiter (sample-peak)"
	cfg := dsp.Limiter_Config {
		ceiling_db   = -0.3,
		drive_db     = 6.0,
		release_ms   = 80.0,
		lookahead_ms = 4.0,
		true_peak    = true_peak,
	}

	tr: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tr, context.allocator)
	defer mem.tracking_allocator_destroy(&tr)
	t0 := time.tick_now()
	lim := new(dsp.Limiter, mem.tracking_allocator(&tr))
	ok := dsp.limiter_init(lim, RATE, cfg)
	t1 := time.tick_now()
	assert(ok)
	defer free(lim, mem.tracking_allocator(&tr))
	print_config(
		label,
		i64(time.tick_diff(t0, t1)),
		tr.total_allocation_count,
		tr.peak_memory_allocated,
		dsp.limiter_latency(lim),
	)

	n_blocks := 64 if smoke else 2000
	warm := 16 if smoke else 64
	times := make([]i64, n_blocks)
	defer delete(times)
	work := make([][2]f32, 512)
	defer delete(work)

	for sz in BLOCK_SIZES {
		dsp.limiter_reset(lim)
		pos := 0
		buf := work[:sz]
		checksum: u64 = 14695981039346656037
		saved_alloc, saved_temp := context.allocator, context.temp_allocator
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		for _ in 0 ..< warm {
			fill_block(buf, src, &pos)
			_ = dsp.limiter_process(lim, buf)
		}
		for i in 0 ..< n_blocks {
			fill_block(buf, src, &pos)
			s := time.tick_now()
			_ = dsp.limiter_process(lim, buf)
			times[i] = i64(time.tick_diff(s, time.tick_now()))
			checksum = hash_block(checksum, buf)
		}
		context.allocator, context.temp_allocator = saved_alloc, saved_temp
		print_row(label, sz, summarize(times, sz, checksum))
	}
}

bench_convolver :: proc(src: [][2]f32, ir_sec: int, smoke: bool) {
	label := "convolver (10s IR)" if ir_sec == 10 else "convolver (1s IR)"
	ir := build_ir(ir_sec * RATE)
	defer delete(ir)

	tr: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tr, context.allocator)
	defer mem.tracking_allocator_destroy(&tr)
	ta := mem.tracking_allocator(&tr)

	t0 := time.tick_now()
	kernel, state, err := dsp.convolver_init(ir, 0, ta)
	t1 := time.tick_now()
	assert(err == "")
	defer dsp.convolver_kernel_destroy(kernel, ta)
	defer dsp.convolver_state_destroy(state, ta)
	print_config(
		label,
		i64(time.tick_diff(t0, t1)),
		tr.total_allocation_count,
		tr.peak_memory_allocated,
		dsp.convolver_latency(),
	)

	params := dsp.Convolver_Params {
		wet  = 0.35,
		gain = 1.0,
	}
	n_blocks := 32 if smoke else (512 if ir_sec == 10 else 1500)
	times := make([]i64, n_blocks)
	defer delete(times)
	work := make([][2]f32, 512)
	defer delete(work)

	for sz in BLOCK_SIZES {
		dsp.convolver_reset(state)
		pos := 0
		buf := work[:sz]
		// Fill the full FDL in full mode so tail MAC reflects steady-state IR length.
		fdl_blocks := (kernel.total_frames + sz - 1) / sz + 4
		warm := min(fdl_blocks, 32) if smoke else fdl_blocks
		checksum: u64 = 14695981039346656037
		saved_alloc, saved_temp := context.allocator, context.temp_allocator
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		for _ in 0 ..< warm {
			fill_block(buf, src, &pos)
			dsp.convolver_process(kernel, state, buf, params)
		}
		for i in 0 ..< n_blocks {
			fill_block(buf, src, &pos)
			s := time.tick_now()
			dsp.convolver_process(kernel, state, buf, params)
			times[i] = i64(time.tick_diff(s, time.tick_now()))
			checksum = hash_block(checksum, buf)
		}
		context.allocator, context.temp_allocator = saved_alloc, saved_temp
		print_row(label, sz, summarize(times, sz, checksum))
	}
}

main :: proc() {
	smoke := false
	for arg in os.args[1:] {
		if arg == "--smoke" {smoke = true}
	}
	fmt.printf(
		"Sig DSP kernel benchmark · 48000 Hz stereo interleaved · mode=%s\n",
		"smoke" if smoke else "full",
	)
	fmt.println("Deadlines: 64f=1333333 ns  128f=2666666 ns  256f=5333333 ns  512f=10666666 ns")
	fmt.printf(
		"%-30s %4s %8s %8s %8s %8s  %-9s %8s  %s\n",
		"kernel",
		"blk",
		"p50 ns",
		"p95 ns",
		"p99 ns",
		"worst ns",
		"missed",
		"ns/frame",
		"checksum",
	)

	src := build_source()
	defer delete(src)

	bench_compressor(src, smoke)
	bench_limiter(src, false, smoke)
	bench_limiter(src, true, smoke)
	bench_convolver(src, 1, smoke)
	bench_convolver(src, 10, smoke)
	bench_mixer(src, smoke)
}
