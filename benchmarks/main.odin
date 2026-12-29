package main

import "../src/audio"
import "../src/model"
import "../src/session"
import "../src/store"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:time"

RATE :: 48000
REPEATS :: 51

report :: proc(label: string, ns: []i64, deadline: i64 = 0) {
	slice.sort(ns)
	n := len(ns)
	fmt.printf(
		"%-31s %9d %9d %9d %9d",
		label,
		ns[(n - 1) / 2],
		ns[(n * 95 - 1) / 100],
		ns[(n * 99 - 1) / 100],
		ns[n - 1],
	)
	if deadline > 0 {
		misses := 0
		for dt in ns {if dt > deadline {misses += 1}}
		fmt.printf("   %d/%d over %d ns", misses, n, deadline)
	}
	fmt.println()
}

project :: proc(count: int) -> session.State {
	s := session.create("Bench")
	p := &s.project
	p.tracks = make([]model.Track, 1)
	p.tracks[0] = {
		id      = "main",
		name    = "Main",
		gain_db = -24,
		pan     = 0,
	}
	p.patterns = make([]model.Pattern, 1)
	p.patterns[0] = {"lane", "Lane", count * 6, make([]model.Note, count), nil}
	for &n, i in p.patterns[0].notes {
		// Consecutive groups of 16 start together every 96 ticks (50 ms).
		n = {fmt.aprintf("n%d", i), "pulse", (i / 16) * 96, 60, 80, 0, ""}
	}
	p.clips = make([]model.Clip, 1)
	p.clips[0] = {"clip", "main", "lane", 0, false}
	p.samples = make([]model.Sample, 1)
	p.samples[0] = {
		id   = "pulse",
		name = "Pulse",
	}
	return s
}

edits :: proc(count, changes: int) {
	initial := project(count)
	ops := make([]session.Command, changes)
	for &op, i in ops {
		op = session.Note_Insert{"lane", fmt.aprintf("b%d", i), "pulse", i * 6, 60, 100, nil}
	}
	times, history: [REPEATS]i64
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	for i in -5 ..< REPEATS {
		vm.arena_free_all(&arena)
		context.allocator = vm.arena_allocator(&arena)
		s := initial
		start := time.tick_now()
		err := session.apply(&s, {commands = ops, origin = "bench"})
		stop := time.tick_now()
		if err != "" {panic(err)}
		if i >= 0 {times[i] = i64(time.tick_diff(start, stop))}
		start = time.tick_now()
		back := session.travel(&s, false, nil, "bench")
		next := session.travel(&s, true, nil, "bench")
		stop = time.tick_now()
		if back != "" ||
		   next != "" ||
		   len(s.project.patterns[0].notes) != count + changes {panic("undo/redo failed")}
		if i >= 0 {history[i] = i64(time.tick_diff(start, stop))}
	}
	report(fmt.tprintf("insert %d into %d", changes, count), times[:])
	if changes > 1 {report("undo + redo (in memory)", history[:])}
}

storage :: proc(root: string, s: ^session.State) {
	saves, loads, compiles: [REPEATS]i64
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	for i in -5 ..< REPEATS {
		vm.arena_free_all(&arena)
		context.allocator = vm.arena_allocator(&arena)
		t0 := time.tick_now()
		err := store.save(root, s)
		t1 := time.tick_now()
		copy, why := store.load(root)
		t2 := time.tick_now()
		if err != "" || why != "" {panic("benchmark persistence failed")}
		plan, problem := audio.compile(&copy.project, root, RATE)
		t3 := time.tick_now()
		if problem != "" || plan.voices != 16 {panic("benchmark compile failed")}
		if i >= 0 {
			saves[i] = i64(time.tick_diff(t0, t1))
			loads[i] = i64(time.tick_diff(t1, t2))
			compiles[i] = i64(time.tick_diff(t2, t3))
		}
	}
	report("serialize + sync + publish", saves[:])
	report("read + decode + validate", loads[:])
	report("compile incl. sample load", compiles[:])
}

blocks :: proc(plan: ^audio.Plan, size: int, metered := false) {
	levels := new(audio.Levels)
	buf := make([][2]f32, size)
	cursor: audio.Cursor
	samples: [10000]i64
	checksum: f64
	for i in -200 ..< len(samples) {
		start := time.tick_now()
		if metered {audio.process_metered(plan, &cursor, buf, true, levels)} else {audio.process(plan, &cursor, buf, true)}
		nanos := i64(time.tick_since(start))
		if i >= 0 {samples[i] = nanos}
		checksum += f64(abs(buf[0][0]))
	}
	if checksum <= 0 {panic("empty output")}
	report(
		fmt.tprintf("%s 16 voices x %d", "metered" if metered else "process", size),
		samples[:],
		i64(size) * 1_000_000_000 / RATE,
	)
}

main :: proc() {
	if #config(SIG_BENCH_TILES, false) {bench_tiles(); return}
	if #config(SIG_BENCH_DEPTH, false) {depth_benchmark(); return}
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	dir, err := os.mkdir_temp("", "sig-bench-*", context.allocator)
	if err != nil {panic("cannot create benchmark directory")}
	defer os.remove_all(dir)
	root := fmt.aprintf("%s/session.sigproj", dir)
	if store.create(root, "Bench") != "" ||
	   os.write_entire_file(fmt.aprintf("%s/assets/pulse.wav", root), audio.fixture()) !=
		   nil {panic("cannot create benchmark fixture")}
	fmt.println("1 thread · 48 kHz · ns                p50       p95       p99       max")
	for n in ([3]int{100, 1000, 10000}) {edits(n, 1)}
	edits(10000, 1000)
	bench_takes(8, 128)
	bench_takes(session.MAX_TAKES, model.MAX_CLIPS - 2 * session.MAX_TAKES)
	s := project(10000)
	storage(root, &s)
	plan, problem := audio.compile(&s.project, root, RATE)
	if problem != "" {panic(problem)}
	for n in ([3]int{64, 128, 256}) {blocks(plan, n); blocks(plan, n, true)}
	start := time.tick_now()
	stats, why := audio.render(&s.project, root, fmt.aprintf("%s/bench.wav", dir), RATE)
	elapsed := time.duration_seconds(time.tick_since(start))
	if why != "" {panic(why)}
	fmt.printf(
		"Exported %d frames in %.3f s (%.1f audio seconds per second)\n",
		stats.frames,
		elapsed,
		f64(stats.frames) / RATE / elapsed,
	)
}
