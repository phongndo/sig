package main

import "core:fmt"
import "core:math"
import vm "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"

import "../../src/audio"
import "../../src/model"

@(private = "file")
make_atomic_test_plan :: proc(
	t: ^testing.T,
	arena: ^vm.Arena,
	tempo_milli, bars, note_tick: int,
) -> (
	root: string,
	plan: ^audio.Plan,
	ok: bool,
) {
	alloc := vm.arena_allocator(arena)
	dir, err := os.mkdir_temp("", "sig-rt-atomic-*", alloc)
	if !testing.expect(t, err == nil) {return "", nil, false}
	assets := fmt.aprintf("%s/assets", dir, allocator = alloc)
	if !testing.expect(t, os.make_directory(assets) == nil) {
		os.remove_all(dir)
		return "", nil, false
	}
	kick, kerr := audio.percussion("kick")
	if !testing.expect(t, kerr == "") {
		os.remove_all(dir)
		return "", nil, false
	}
	defer delete(kick)
	if !testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/kick.wav", assets, allocator = alloc), kick) == nil,
	) {
		os.remove_all(dir)
		return "", nil, false
	}
	tracks := [1]model.Track{{id = "t", name = "Track"}}
	notes := [1]model.Note{{id = "n", sample = "kick", tick = note_tick, key = 60, velocity = 127}}
	patterns := [1]model.Pattern {
		{id = "p", name = "Pattern", length = bars * model.BAR, notes = notes[:]},
	}
	samples := [1]model.Sample{{id = "kick", name = "kick"}}
	clips := [1]model.Clip{{id = "c", track = "t", pattern = "p", tick = 0}}
	project := model.Project {
		name        = "Atomic",
		tempo_milli = tempo_milli,
		tracks      = tracks[:],
		patterns    = patterns[:],
		clips       = clips[:],
		samples     = samples[:],
	}
	context.allocator = alloc
	compiled, cerr := audio.compile(&project, dir, RATE)
	if !testing.expect(t, cerr == "" && compiled != nil, cerr) {
		os.remove_all(dir)
		return "", nil, false
	}
	return dir, compiled, true
}

@(test)
transport_control_packing_and_clamping :: proc(t: ^testing.T) {
	rt: Playback
	testing.expect(t, !transport_running(&rt))

	// Negative seek clamps to 0; oversized seek clamps to CTRL_MAX_FRAME without clobbering flags.
	transport_seek(&rt, -999)
	testing.expect_value(t, sync.atomic_load(&rt.frame), 0)
	testing.expect(t, !transport_running(&rt))

	transport_seek(&rt, max(int))
	testing.expect_value(t, sync.atomic_load(&rt.frame), int((u64(1) << 45) - 1))
	testing.expect(t, !transport_running(&rt))

	// Epoch wraps cleanly across 16-bit boundary without corrupting flags or seek frame.
	transport_play(&rt)
	testing.expect(t, transport_running(&rt))
	for i in 0 ..< 65_600 {
		transport_seek(&rt, i % 1024)
	}
	testing.expect(t, transport_running(&rt))
	buf: [64][2]f32
	plan := audio.Plan {
		length      = 48000,
		frames      = 48000,
		tempo_milli = 120_000,
	}
	snap := Snapshot {
		plan = &plan,
	}
	publish(&rt, &snap)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), (65_599 % 1024) + 64)
}

@(test)
transport_deterministic_eof_vs_play_and_seek :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	root, plan, ok := make_atomic_test_plan(t, &arena, 300_000, 1, 0)
	if !ok {return}
	defer os.remove_all(root)

	rt: Playback
	defer release_audition(&rt)
	snap := Snapshot {
		plan = plan,
	}
	publish(&rt, &snap)
	sync.atomic_store(&rt.once, true)
	buf: [256][2]f32

	// Case 1: One-shot EOF CAS fails when concurrent transport_seek arrives during final block.
	transport_seek(&rt, plan.frames - 100)
	transport_play(&rt)
	process(&rt, buf[:64]) // Consume initial seek; now playing near EOF with clear_mask == 0.
	testing.expect(t, rt.playing && transport_running(&rt))
	eof_expected := sync.atomic_load(&rt.control)

	// Simulate producer calling transport_seek while callback is mid-block before EOF CAS.
	transport_seek(&rt, 300)
	testing.expect(t, !transport_complete_once(&rt, eof_expected))
	testing.expect(t, transport_running(&rt))

	// Next block must consume seek(300) and keep playing from 300.
	process(&rt, buf[:])
	testing.expect(t, rt.playing && transport_running(&rt))
	testing.expect_value(t, sync.atomic_load(&rt.frame), 556)

	// Case 2: One-shot EOF CAS fails on concurrent transport_play (or stop + play ABA).
	eof_expected = sync.atomic_load(&rt.control)
	transport_stop(&rt)
	transport_play(&rt)
	testing.expect(t, !transport_complete_once(&rt, eof_expected))
	testing.expect(t, transport_running(&rt))
	process(&rt, buf[:])
	testing.expect(t, rt.playing && transport_running(&rt))
	testing.expect_value(t, sync.atomic_load(&rt.frame), 256)

	// Case 3: Direct transport_play while already playing also advances epoch and defeats EOF CAS.
	eof_expected = sync.atomic_load(&rt.control)
	transport_play(&rt)
	testing.expect(t, !transport_complete_once(&rt, eof_expected))
	testing.expect(t, transport_running(&rt))

	// Case 4: Concurrent transport_pause during final block keeps transport stopped at 0.
	eof_expected = sync.atomic_load(&rt.control)
	transport_pause(&rt)
	testing.expect(t, !transport_complete_once(&rt, eof_expected))
	testing.expect(t, !transport_running(&rt))
	rt.cursor = {}
	rt.playing = false
	sync.atomic_store(&rt.frame, 0)
	process(&rt, buf[:])
	testing.expect(t, !transport_running(&rt) && !rt.playing)
	testing.expect_value(t, sync.atomic_load(&rt.frame), 0)

	// Case 5: Uncontested EOF CAS succeeds and stops cleanly at 0 (even when entry + EOF CAS run in one block).
	transport_seek(&rt, plan.frames - 100)
	transport_play(&rt)
	process(&rt, buf[:])
	testing.expect(t, !transport_running(&rt) && !rt.playing)
	testing.expect_value(t, sync.atomic_load(&rt.frame), 0)
}

@(test)
transport_deterministic_entry_cas_contention :: proc(t: ^testing.T) {
	plan := audio.Plan {
		length      = 48000,
		frames      = 48000,
		tempo_milli = 120_000,
	}
	snap := Snapshot {
		plan = &plan,
	}
	rt: Playback
	publish(&rt, &snap)
	buf: [64][2]f32

	// Load control after seek(500), then race transport_play before single entry CAS.
	transport_seek(&rt, 500)
	stale_ctrl := sync.atomic_load(&rt.control)
	transport_play(&rt)

	// Single entry CAS must fail and leave both PLAY and HAS_SEEK(500) intact.
	_, ok := transport_consume(&rt, stale_ctrl, (u64(1) << 61) | ((u64(1) << 45) - 1))
	testing.expect(t, !ok)
	testing.expect(t, transport_running(&rt))

	// Next callback observes PLAY + HAS_SEEK(500) atomically and starts at 500.
	process(&rt, buf[:])
	testing.expect(t, rt.playing && transport_running(&rt))
	testing.expect_value(t, sync.atomic_load(&rt.frame), 564)

	// While playing, a superseding seek beats entry CAS: stale seek is not applied, new seek wins.
	transport_seek(&rt, 1000)
	stale_ctrl = sync.atomic_load(&rt.control)
	transport_seek(&rt, 2000)
	_, ok = transport_consume(&rt, stale_ctrl, (u64(1) << 61) | ((u64(1) << 45) - 1))
	testing.expect(t, !ok)
	process(&rt, buf[:])
	testing.expect(t, rt.playing && transport_running(&rt))
	testing.expect_value(t, sync.atomic_load(&rt.frame), 2064)
}

@(test)
transport_concurrent_seek_play_atomic :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	// 120 BPM, 1 bar = 96000 frames; kick at frame 0 ends at 21600; 50000..96000 is dead silent.
	root, plan, ok := make_atomic_test_plan(t, &arena, 120_000, 1, 0)
	if !ok {return}
	defer os.remove_all(root)

	State :: struct {
		rt:          Playback,
		done:        bool,
		stopped_ack: bool,
		played_ack:  bool,
		heard_leak:  bool,
	}
	st := new(State)
	defer free(st)
	snap := Snapshot {
		plan = plan,
	}
	publish(&st.rt, &snap)
	// One-shot mode ensures playing past 50000 stops cleanly at 96000 instead of
	// wrapping to frame 0's kick if the producer is briefly preempted.
	sync.atomic_store(&st.rt.once, true)

	consumer := thread.create_and_start_with_poly_data(st, proc(s: ^State) {
		buf: [128][2]f32
		for !sync.atomic_load(&s.done) {
			process(&s.rt, buf[:])
			if s.rt.playing {
				if s.rt.cursor.frame >= 50_128 {
					sync.atomic_store(&s.played_ack, true)
				}
				for sample in buf {
					if math.abs(sample.x) > 1e-6 || math.abs(sample.y) > 1e-6 {
						sync.atomic_store(&s.heard_leak, true)
					}
				}
			} else if s.rt.cursor.frame == 0 && !transport_running(&s.rt) {
				sync.atomic_store(&s.stopped_ack, true)
			}
		}
	})
	if !testing.expect(t, consumer != nil) {return}
	defer {
		sync.atomic_store(&st.done, true)
		thread.join(consumer)
		thread.destroy(consumer)
	}

	// Repeatedly park at frame 0 (loud kick), then seek to silent region (50000) + play.
	// A torn read between seek and play would render loud kick audio from frame 0.
	for _ in 0 ..< 300 {
		sync.atomic_store(&st.stopped_ack, false)
		transport_stop(&st.rt)
		for !sync.atomic_load(&st.stopped_ack) {thread.yield()}

		sync.atomic_store(&st.played_ack, false)
		transport_seek(&st.rt, 50_000)
		transport_play(&st.rt)
		for !sync.atomic_load(&st.played_ack) {thread.yield()}
	}
	testing.expect(t, !sync.atomic_load(&st.heard_leak))
}
