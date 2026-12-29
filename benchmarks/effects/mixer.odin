package main

import "../../src/audio"
import "../../src/model"
import le "core:encoding/endian"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:time"

write_test_asset :: proc(root, id: string, frames: [][2]f32) {
	wav := make([]byte, 44 + 4 * len(frames))
	h := audio.header(RATE, 2, len(frames))
	copy(wav, h[:])
	for sample, i in frames {
		for x, ch in sample {
			q := i16(clamp(x * 32768, -32768, 32767))
			le.unchecked_put_u16le(wav[44 + 4 * i + 2 * ch:], u16(q))
		}
	}
	err := os.write_entire_file(fmt.aprintf("%s/assets/%s.wav", root, id), wav)
	assert(err == nil)
}

// Saturate the voice count, both long partitioned IRs and the final
// lookahead path in the same graph. Measure the metered callback directly.
bench_mixer :: proc(src: [][2]f32, smoke: bool) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	root, err := os.mkdir_temp("", "sig-rack-bench-*", context.allocator)
	assert(err == nil)
	defer os.remove_all(root)
	dir_err := os.mkdir(fmt.aprintf("%s/assets", root))
	assert(dir_err == nil)
	write_test_asset(root, "tone", src)
	ir := build_ir(10 * RATE)
	write_test_asset(root, "room", ir)
	for &f in ir {f.x, f.y = f.y, f.x}
	write_test_asset(root, "plate", ir)
	p := model.Project {
		name        = "Metered rack",
		tempo_milli = 120000,
		samples     = []model.Sample {
			{id = "tone", loop_end = len(src)},
			{id = "room"},
			{id = "plate"},
		},
		patterns    = []model.Pattern {
			{id = "held", length = 96000, notes = make([]model.Note, 8)},
		},
		tracks      = make([]model.Track, 10),
		clips       = make([]model.Clip, 8),
		routes      = make([]model.Route, 8),
		effects     = make([]model.Effect, 11),
	}
	for &note, i in p.patterns[0].notes {
		note = {
			id       = fmt.aprintf("n%d", i),
			sample   = "tone",
			key      = 54 + i,
			velocity = 100,
			duration = 96000,
		}
	}
	for id, i in ([2]string{"room", "plate"}) {
		p.tracks[8 + i] = {
			id = id,
		}
		p.effects[8 + i] = {
			id         = fmt.aprintf("verb%d", i),
			track      = id,
			kind       = "convolver",
			asset      = id,
			parameters = []model.Parameter{{"wet", 1}},
		}
	}
	for &clip, i in p.clips {
		id := fmt.aprintf("t%d", i)
		p.tracks[i] = {
			id      = id,
			gain_db = -12,
		}
		clip = {
			id      = fmt.aprintf("c%d", i),
			track   = id,
			pattern = "held",
		}
		p.routes[i] = {
			source      = id,
			destination = p.tracks[8 + i % 2].id,
			send        = true,
			gain_db     = -12,
		}
		p.effects[i] = {
			id         = fmt.aprintf("comp%d", i),
			track      = id,
			kind       = "compressor",
			parameters = []model.Parameter{{"detector_hp", 70}},
		}
	}
	p.effects[10] = {
		id         = "limit",
		kind       = "limiter",
		parameters = []model.Parameter{{"true_peak", 1}},
	}
	tr: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tr, context.allocator)
	defer mem.tracking_allocator_destroy(&tr)
	plan: ^audio.Plan
	cursor: audio.Cursor
	start := time.tick_now()
	{
		context.allocator = mem.tracking_allocator(&tr)
		problem: string
		plan, problem = audio.compile(&p, root, RATE)
		assert(problem == "" && plan.voices == 64, problem)
		cursor, problem = audio.prepare_cursor(plan)
		assert(problem == "", problem)
	}
	print_config(
		"64 voices + 8 comps + 2 IRs",
		i64(time.tick_since(start)),
		tr.total_allocation_count,
		tr.peak_memory_allocated,
		plan.latency,
	)
	levels := new(audio.Levels)
	work: [256][2]f32
	for label, i in ([3]string{"metered, 10 s IRs full", "seek + re-prime", "25-frame loop"}) {
		blocks := 32 if smoke else 1536 if i == 0 else 512
		times := make([]i64, blocks)
		checksum: u64 = 14695981039346656037
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			if i == 0 {
				warm := 32 if smoke else (10 * RATE + 8192) / len(work) + 1
				for _ in 0 ..< warm {audio.process_metered(plan, &cursor, work[:], false, levels)}
			}
			for &dt, k in times {
				tick := time.tick_now()
				if i == 1 {audio.seek(plan, &cursor, (k * 4703) % plan.length)}
				if i == 2 {
					audio.process_region(plan, &cursor, work[:], {0, 25}, levels)
				} else {
					audio.process_metered(plan, &cursor, work[:], false, levels)
				}
				dt = i64(time.tick_since(tick))
				checksum = hash_block(checksum, work[:])
			}
		}
		print_row(label, len(work), summarize(times, len(work), checksum))
	}
}
