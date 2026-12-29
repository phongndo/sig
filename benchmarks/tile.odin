package main

import "../src/audio"
import "../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:time"

@(private = "file")
TILE_WARMUP :: 200
@(private = "file")
TILE_SAMPLES :: 2000

@(private = "file")
tile_plan :: proc(
	root: string,
	tracks, active_tracks, voices, tempo_milli, length_ticks: int,
) -> ^audio.Plan {
	tr := make([]model.Track, tracks)
	for &t, i in tr {
		t = {
			id      = fmt.aprintf("t%d", i),
			name    = fmt.aprintf("T%d", i),
			gain_db = -24,
			pan     = 0,
		}
	}
	notes := make([]model.Note, voices)
	per_track := max(1, voices / active_tracks)
	pats := make([]model.Pattern, active_tracks)
	clips := make([]model.Clip, active_tracks)
	for i in 0 ..< active_tracks {
		from := i * per_track
		to := voices if i + 1 == active_tracks else min(voices, from + per_track)
		for j in from ..< to {
			notes[j] = {fmt.aprintf("n%d", j), "pulse", 0, 60, 100, 0, ""}
		}
		pid := fmt.aprintf("p%d", i)
		pats[i] = {pid, pid, length_ticks, notes[from:to], nil}
		clips[i] = {fmt.aprintf("c%d", i), tr[i].id, pid, 0, false}
	}
	samples := make([]model.Sample, 1)
	samples[0] = {
		id   = "pulse",
		name = "Pulse",
	}
	p := model.Project {
		name        = "Tiles",
		tempo_milli = tempo_milli,
		tracks      = tr,
		patterns    = pats,
		clips       = clips,
		samples     = samples,
	}
	plan, err := audio.compile(&p, root, RATE)
	if err != "" {panic(err)}
	return plan
}

@(private = "file")
measure_tile :: proc(
	label: string,
	plan: ^audio.Plan,
	size: int,
	metered: bool,
	changing := false,
) {
	levels := new(audio.Levels)
	buf := make([][2]f32, size)
	cursor: audio.Cursor
	times: [TILE_SAMPLES]i64
	checksum: f64
	targets := [2][2]f32{audio.balance(-6, -0.75), audio.balance(0, 0.75)}
	for i in -TILE_WARMUP ..< len(times) {
		start := time.tick_now()
		if metered {
			if changing {audio.preview_mix(levels, plan, 0, targets[i & 1])}
			audio.process_metered(plan, &cursor, buf, true, levels)
		} else {
			audio.process(plan, &cursor, buf, true)
		}
		dt := i64(time.tick_since(start))
		if i >= 0 {times[i] = dt}
		checksum += f64(abs(buf[0][0]))
	}
	if checksum <= 0 {panic("empty tile benchmark output")}
	report(label, times[:], i64(size) * 1_000_000_000 / RATE)
}

// Focused 48 kHz benchmarks for process_metered tile overhead across normal
// 64/128-frame blocks, sparse active tracks, and 1-tick (8-frame) short loops.
bench_tiles :: proc() {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	dir, err := os.mkdir_temp("", "sig-tile-bench-*", context.allocator)
	if err != nil {panic("cannot create tile benchmark directory")}
	defer os.remove_all(dir)
	if os.mkdir(fmt.aprintf("%s/assets", dir)) != nil ||
	   os.write_entire_file(fmt.aprintf("%s/assets/pulse.wav", dir), audio.fixture()) != nil {
		panic("cannot create tile benchmark fixture")
	}

	// 96 ticks at 120 BPM = 2400 frames = exact pulse.wav length (100% active voices).
	sparse := tile_plan(dir, 128, 1, 16, 120_000, 96)
	dense := tile_plan(dir, 128, 64, 64, 120_000, 96)
	short4 := tile_plan(dir, 128, 4, 4, 400_000, 1) // 8-frame loop at 48 kHz
	short64 := tile_plan(dir, 128, 64, 64, 400_000, 1) // 8-frame loop, 64 tracks

	fmt.println("Tile benchmark · 1 thread · 48 kHz · ns    p50       p95       p99       max")
	for size in ([2]int{64, 128}) {
		measure_tile(fmt.tprintf("metered 16v/1t/128t x %d", size), sparse, size, true)
		measure_tile(fmt.tprintf("metered 64v/64t/128t x %d", size), dense, size, true)
		measure_tile(fmt.tprintf("metered 8f 4v/4t/128t x %d", size), short4, size, true)
		measure_tile(fmt.tprintf("metered 8f 64v/64t x %d", size), short64, size, true)
		measure_tile(fmt.tprintf("drag 64v/64t/128t x %d", size), dense, size, true, true)
		measure_tile(fmt.tprintf("drag 8f 64v/64t x %d", size), short64, size, true, true)
		measure_tile(fmt.tprintf("process 8f 64v/64t x %d", size), short64, size, false)
	}
}
