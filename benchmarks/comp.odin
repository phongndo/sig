package main

import "../src/model"
import "../src/session"
import "core:fmt"
import vm "core:mem/virtual"
import "core:time"

// Isolate the session edit from file access. Each mic already has a
// full-length linear recording. Other placements precede it in storage.
bench_takes :: proc(count, rows: int) {
	initial := project(1)
	p := &initial.project
	p.patterns[0].length = model.BAR
	p.tracks = make([]model.Track, count)
	p.clips = make([]model.Clip, rows)
	p.audio_clips = make([]model.Audio_Clip, count)
	ids := make([]string, count)
	for &id, i in ids {
		id = fmt.aprintf("mic-%02d", i)
		p.tracks[i] = {
			id   = id,
			name = id,
		}
		p.clips[rows - count + i] = {id, id, "lane", 0, i > 0}
		p.audio_clips[i] = {
			id        = id,
			sample    = "pulse",
			rate      = RATE,
			frames    = 2 * RATE,
			end_frame = 2 * RATE,
			fade_end  = 2 * RATE,
		}
	}
	for &c, i in p.clips[:rows - count] {
		c = {
			fmt.aprintf("take-%d", i + 1),
			ids[i % count],
			"lane",
			(1 + i / count) * model.BAR,
			false,
		}
	}
	lookup := session.Recording_Lookup {
		read = proc(data: rawptr, id: string) -> (rate, frames: int, err: string) {
			return RATE, 2 * RATE, ""
		},
	}
	change := session.Clip_Comp{ids[count - 1], ids, model.PPQ, 3 * model.PPQ, nil, nil}
	first := session.Batch {
		commands = []session.Command{change},
		origin   = "bench",
	}
	change.id = ids[0]
	second := session.Batch {
		commands = []session.Command{change},
		origin   = "bench",
	}
	cuts, swaps: [REPEATS]i64
	a: vm.Arena
	defer vm.arena_destroy(&a)
	for i in -5 ..< REPEATS {
		vm.arena_free_all(&a)
		context.allocator = vm.arena_allocator(&a)
		s := initial
		start := time.tick_now()
		err := session.apply(&s, first, lookup)
		middle := time.tick_now()
		if err != "" {panic(err)}
		err = session.apply(&s, second, lookup)
		end := time.tick_now()
		if err != "" {panic(err)}
		if len(s.project.clips) != rows + 2 * count ||
		   s.project.clips[rows - count].muted {panic("invalid take switch")}
		if i >= 0 {
			cuts[i] = i64(time.tick_diff(start, middle))
			swaps[i] = i64(time.tick_diff(middle, end))
		}
	}
	report(fmt.tprintf("cut %d takes in %d clips", count, rows), cuts[:])
	report(fmt.tprintf("switch %d takes in %d clips", count, rows + 2 * count), swaps[:])
}
