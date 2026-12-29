package main

import "../src/api"
import "../src/audio"
import "../src/files"
import "../src/session"
import "../src/store"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:time"

DEPTH_NOTES :: 10000
DEPTH_WARMUP :: 1
DEPTH_REPEATS :: 7

// Measure durable click-to-plan latency on the 10k-note fixture at requested
// history depths 0, 8 and 16 without growing the project across repetitions.
depth_benchmark :: proc() {
	bundle_arena: vm.Arena
	defer vm.arena_destroy(&bundle_arena)
	bundle_alloc := vm.arena_allocator(&bundle_arena)
	context.allocator = bundle_alloc

	dir, mk_err := os.mkdir_temp("", "sig-depth-*", bundle_alloc)
	if mk_err != nil {panic("cannot create depth benchmark directory")}
	defer os.remove_all(dir)

	root := fmt.aprintf("%s/session.sigproj", dir)
	if store.create(root, "Bench") != "" ||
	   os.write_entire_file(fmt.aprintf("%s/assets/pulse.wav", root), audio.fixture()) != nil {
		panic("cannot create depth benchmark fixture")
	}
	manifest := fmt.aprintf("%s/project.json", root)

	fmt.printf(
		"%-31s %9s %9s %9s %9s\n",
		"durable click · 48 kHz · ns",
		"p50",
		"p95",
		"p99",
		"max",
	)
	for requested in ([3]int{0, 8, 16}) {
		depth_measure(root, manifest, requested, false)
		depth_measure(root, manifest, requested, true)
	}
}

@(private = "file")
depth_measure :: proc(root, manifest: string, requested: int, retained: bool) {
	depth_arena, iter_arena, temp_arena: vm.Arena
	defer vm.arena_destroy(&depth_arena)
	defer vm.arena_destroy(&iter_arena)
	defer vm.arena_destroy(&temp_arena)

	depth_alloc := vm.arena_allocator(&depth_arena)
	iter_alloc := vm.arena_allocator(&iter_arena)
	temp_alloc := vm.arena_allocator(&temp_arena)

	context.allocator = depth_alloc
	context.temp_allocator = temp_alloc

	s := project(DEPTH_NOTES)
	for step in 0 ..< requested {
		cmd := session.Note_Update {
			pattern  = "lane",
			id       = "n0",
			sample   = "pulse",
			tick     = 0,
			key      = 60,
			velocity = 70 + step,
		}
		err := session.apply(
			&s,
			session.Batch {
				commands = []session.Command{cmd},
				origin = "bench",
				expected_revision = s.revision,
			},
		)
		if err != "" {panic(err)}
	}
	if err := store.save(root, &s); err != "" {panic(err)}

	expected_rev := s.revision
	before_undo := len(s.undo)
	initial_bytes, read_err := files.read(manifest, 16 << 20)
	if read_err != "" {panic(read_err)}
	before_bytes := len(initial_bytes)
	cache: api.Validated
	previous: ^api.Validated
	if retained {
		if _, why := api.head(root, &cache); why != "" {panic(why)}
		previous = &cache
	}

	req_str := fmt.aprint(
		`{"version":1,"expected_revision":`,
		expected_rev,
		`,"commands":[{"op":"note.update","pattern":"lane","id":"n0","sample":"pulse","tick":0,"key":60,"velocity":96}]}`,
		sep = "",
	)
	req := transmute([]byte)req_str

	total_times, api_times, compile_times: [DEPTH_REPEATS]i64
	after_undo, after_bytes, after_notes, after_samples := -1, -1, -1, -1

	for i in -DEPTH_WARMUP ..< DEPTH_REPEATS {
		// Untimed setup: restore exact initial manifest bytes atomically.
		vm.arena_free_all(&iter_arena)
		vm.arena_free_all(&temp_arena)
		{
			context.allocator = iter_alloc
			context.temp_allocator = temp_alloc
			if why := files.publish(manifest, initial_bytes, true); why != "" {panic(why)}
		}
		vm.arena_free_all(&iter_arena)
		vm.arena_free_all(&temp_arena)

		// Timed durable click path: api.call -> api.Commit -> audio.compile.
		{
			context.allocator = iter_alloc
			context.temp_allocator = temp_alloc
			receipt: api.Commit
			t0 := time.tick_now()
			resp, ok := api.call(
				root,
				"apply",
				req,
				"desktop",
				committed = &receipt,
				previous = previous,
			)
			t1 := time.tick_now()
			if !ok || receipt.state.project == nil {
				panic(
					fmt.tprintf(
						"depth benchmark apply failed: %s (req=%q)",
						string(resp),
						req_str,
					),
				)
			}
			plan, problem := audio.compile(receipt.state.project, root, RATE)
			t2 := time.tick_now()
			if problem != "" || plan == nil || plan.voices != 16 {
				panic("depth benchmark compile failed")
			}
			if receipt.state.revision != expected_rev + 1 {
				panic("depth benchmark unexpected revision")
			}

			if i >= 0 {
				api_times[i] = i64(time.tick_diff(t0, t1))
				compile_times[i] = i64(time.tick_diff(t1, t2))
				total_times[i] = i64(time.tick_diff(t0, t2))
			}

			// Untimed post-commit verification.
			info, stat_err := os.lstat(manifest, temp_alloc)
			if stat_err != nil {panic("depth benchmark cannot stat manifest")}
			if len(receipt.state.project.patterns) != 1 {
				panic("depth benchmark unexpected pattern count")
			}
			cur_undo := receipt.state.undo_depth
			cur_bytes := int(info.size)
			cur_notes := len(receipt.state.project.patterns[0].notes)
			cur_samples := len(receipt.state.project.samples)
			if cur_notes != DEPTH_NOTES || cur_samples != 1 {
				panic("depth benchmark unexpected project size")
			}
			if after_undo < 0 {
				after_undo = cur_undo
				after_bytes = cur_bytes
				after_notes = cur_notes
				after_samples = cur_samples
			} else if cur_undo != after_undo || cur_bytes != after_bytes {
				panic("depth benchmark iteration state drifted")
			}
		}
	}

	vm.arena_free_all(&temp_arena)
	trimmed := ""
	if before_undo < requested || after_undo < min(before_undo + 1, session.MAX_HISTORY) {
		trimmed = " (trimmed to wire budget)"
	}
	fmt.printf(
		"# depth req=%d undo=%d->%d bytes=%d->%d notes=%d samples=%d reps=%d warmup=%d%s\n",
		requested,
		before_undo,
		after_undo,
		before_bytes,
		after_bytes,
		after_notes,
		after_samples,
		DEPTH_REPEATS,
		DEPTH_WARMUP,
		trimmed,
	)
	mode := "retained" if retained else "reload"
	report(fmt.tprintf("depth %d %s total", requested, mode), total_times[:])
	report(fmt.tprintf("depth %d %s api", requested, mode), api_times[:])
	report(fmt.tprintf("depth %d %s compile", requested, mode), compile_times[:])
}
