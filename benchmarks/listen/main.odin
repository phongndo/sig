// Optional real VST3 probe run by tests/pluginhost_real.py --listen.
// The harness supplies all paths and runs this binary in a private directory.
package main

import "../../src/audio"
import "../../src/files"
import m "../../src/monitor"
import h "../../src/pluginhost"
import "../../src/store"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:time"

when ODIN_OS != .Linux && ODIN_OS != .Darwin {
	thread_ns :: proc() -> i64 {return 0}
}

main :: proc() {
	if len(os.args) != 7 &&
	   len(os.args) != 8 {panic("Use tests/pluginhost_real.py build/sig --listen")}
	root, track, module, id, reference, mode :=
		os.args[1], os.args[2], os.args[3], os.args[4], os.args[5], os.args[6]
	if mode != "wet" && mode != "dry" {panic("Unknown bypass mode")}
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	data, why := files.read(reference, audio.MAX_FILE_BYTES)
	if why != "" {panic(why)}
	pcm, err := audio.parse_wave(data)
	if err != "" {panic(err)}
	if pcm.channels != 2 ||
	   pcm.width != 2 ||
	   pcm.rate != m.RATE {panic("Expected 48 kHz stereo PCM16")}
	state, load_err := store.load(root)
	if load_err != "" {panic(load_err)}
	preinsert := len(os.args) == 8
	preset := os.args[7] if preinsert else ""
	s, issue := h.plan_listener(&state.project, root, track, m.RATE, preinsert)
	if issue != "" {panic(issue)}
	inst, problem := h.open("vst3", module, id, preset, live = true)
	if problem != "" {panic(problem)}
	defer h.close(inst)
	wet := u32(1000) if mode == "wet" else 0
	if msg := h.prepare_listener(s, inst, m.BLOCK, nil, wet); msg != "" {panic(msg)}
	if inst.latency != 512 || s.frames != pcm.frames {panic("Unexpected timing")}
	ns := make([]i64, 16 + (s.frames + s.mix.latency + inst.latency) / m.BLOCK)
	cpu := make([]i64, len(ns))
	worst, cpu_over := 0, 0
	peak, delta: f32
	count, at, misses := 0, 0, 0
	deadline :: m.BLOCK * 1_000_000_000 / m.RATE
	for at < s.frames {
		block: [2][]f32
		start := time.tick_now()
		used := thread_ns()
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			block, problem = h.listen_block(s, nil, wet)
		}
		cpu[count] = thread_ns() - used
		ns[count] = i64(time.tick_since(start))
		if cpu[count] > deadline {cpu_over += 1}
		if ns[count] > ns[worst] {worst = count}
		if ns[count] > deadline {misses += 1}
		count += 1
		if problem != "" {panic(problem)}
		for lane, ch in block {
			for v, i in lane {
				ref := audio.decode_channel(pcm.data[(at + i) * 4 + ch * 2:], 2)
				delta = max(delta, abs(clamp(v, -1, 1) - ref))
				peak = max(peak, abs(v))
			}
		}
		at += len(block[0])
	}
	if preinsert {mode = fmt.tprintf("source-%s", mode)}
	if count > 100 {
		// Time only processing. Decode, startup, reference comparison, ring
		// transfer and device scheduling are outside the measured interval.
		when ODIN_OS == .Darwin || ODIN_OS == .Linux {
			paired := cpu[worst]
			slice.sort(cpu[:count])
			fmt.printf(
				"%s %s, thread CPU ns p50 %d p99 %d max %d over budget %d, worst wall block %d CPU %d wall %d\n",
				track,
				mode,
				cpu[(count - 1) / 2],
				cpu[(count * 99 - 1) / 100],
				cpu[count - 1],
				cpu_over,
				worst,
				paired,
				ns[worst],
			)
		}
		slice.sort(ns[:count])
		fmt.printf(
			"%s %s, %d calls at 48 kHz/128, processing ns p50 %d p95 %d p99 %d max %d over budget %d\n",
			track,
			mode,
			count,
			ns[(count - 1) / 2],
			ns[(count * 95 - 1) / 100],
			ns[(count * 99 - 1) / 100],
			ns[count - 1],
			misses,
		)
	}
	fmt.printf(
		"%s %s, %d frames, peak %.6f, max error %.5f PCM16 steps\n",
		track,
		mode,
		at,
		peak,
		delta * 32768,
	)
	if at != pcm.frames ||
	   peak <= 0 ||
	   !(delta <= 1.01 / 32768) {panic("Listen differs from the reference")}
}
