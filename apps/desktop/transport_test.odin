package main

import "core:fmt"
import "core:math"
import vm "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:testing"

import "../../src/audio"
import "../../src/model"

@(private)
make_test_bundle :: proc(
	t: ^testing.T,
	allocator := context.allocator,
) -> (
	root: string,
	ok: bool,
) {
	dir, err := os.mkdir_temp("", "sig-transport-*", allocator)
	if !testing.expect(t, err == nil) {return "", false}
	assets := fmt.aprintf("%s/assets", dir, allocator = allocator)
	if !testing.expect(t, os.make_directory(assets) == nil) {
		os.remove_all(dir)
		return "", false
	}
	kick, kerr := audio.percussion("kick")
	if !testing.expect(t, kerr == "") {
		os.remove_all(dir)
		return "", false
	}
	defer delete(kick)
	snare, serr := audio.percussion("snare")
	if !testing.expect(t, serr == "") {
		os.remove_all(dir)
		return "", false
	}
	defer delete(snare)
	if !testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/kick.wav", assets, allocator = allocator), kick) ==
		nil,
	) {
		os.remove_all(dir)
		return "", false
	}
	if !testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/snare.wav", assets, allocator = allocator), snare) ==
		nil,
	) {
		os.remove_all(dir)
		return "", false
	}
	pulse := audio.fixture()
	defer delete(pulse)
	if !testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/pulse.wav", assets, allocator = allocator), pulse) ==
		nil,
	) {
		os.remove_all(dir)
		return "", false
	}
	return dir, true
}

@(private = "file")
compile_test_plan :: proc(
	t: ^testing.T,
	root: string,
	sample: string,
	tempo_milli, bars, note_tick: int,
	arena: ^vm.Arena,
) -> ^audio.Plan {
	tracks := [1]model.Track{{id = "t", name = "Track"}}
	notes := [1]model.Note{{id = "n", sample = sample, tick = note_tick, key = 60, velocity = 127}}
	patterns := [1]model.Pattern {
		{id = "p", name = "Pattern", length = bars * model.BAR, notes = notes[:]},
	}
	samples := [1]model.Sample{{id = sample, name = sample}}
	clips := [1]model.Clip{{id = "c", track = "t", pattern = "p", tick = 0}}
	project := model.Project {
		name        = "Transport",
		tempo_milli = tempo_milli,
		tracks      = tracks[:],
		patterns    = patterns[:],
		clips       = clips[:],
		samples     = samples[:],
	}
	context.allocator = vm.arena_allocator(arena)
	plan, err := audio.compile(&project, root, RATE)
	testing.expect(t, err == "" && plan != nil, err)
	return plan
}

@(private = "file")
samples_close :: proc(a, b: [2]f32, eps: f32 = 1e-5) -> bool {
	return math.abs(a.x - b.x) <= eps && math.abs(a.y - b.y) <= eps
}

@(private = "file")
has_signal :: proc(buf: [][2]f32) -> bool {
	for s in buf {
		if math.abs(s.x) > 1e-6 || math.abs(s.y) > 1e-6 {return true}
	}
	return false
}

@(test)
transport_seek_pause_resume_stop :: proc(t: ^testing.T) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	root, ok := make_test_bundle(t, vm.arena_allocator(&scratch))
	if !ok {return}
	defer os.remove_all(root)

	plan_arena: vm.Arena
	defer vm.arena_destroy(&plan_arena)
	plan := compile_test_plan(t, root, "kick", 120_000, 1, 0, &plan_arena)
	if plan == nil {return}
	plan_slow := compile_test_plan(t, root, "kick", 60_000, 1, 0, &plan_arena)
	if plan_slow == nil {return}

	rt: Playback
	defer release_audition(&rt)
	snap := Snapshot {
		plan = plan,
	}
	snap_slow := Snapshot {
		plan = plan_slow,
	}
	buf, ref, old_ref: [256][2]f32

	// Seek before any snapshot is published is retained until a plan arrives.
	transport_seek(&rt, 300)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 300)
	testing.expect(t, !has_signal(buf[:]))

	publish(&rt, &snap)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 300)
	testing.expect(t, !rt.playing && !has_signal(buf[:]))

	// Play resumes from the pre-sought frame with exact sample match.
	transport_play(&rt)
	process(&rt, buf[:])
	ref_cursor: audio.Cursor
	audio.seek(plan, &ref_cursor, 300)
	audio.process(plan, &ref_cursor, ref[:], true)
	testing.expect_value(t, sync.atomic_load(&rt.frame), 556)
	testing.expect(t, rt.playing && has_signal(buf[:]))
	for i in 0 ..< len(buf) {
		testing.expect(t, samples_close(buf[i], ref[i]))
	}

	// Pause fades out over FADE frames and holds the playhead without resetting.
	transport_pause(&rt)
	process(&rt, buf[:])
	testing.expect(t, !rt.playing && !transport_running(&rt))
	testing.expect_value(t, sync.atomic_load(&rt.frame), 556)
	testing.expect_value(t, rt.cursor.frame, 556)
	testing.expect(t, has_signal(buf[:FADE]) && !has_signal(buf[FADE:]))

	// Subsequent blocks while paused remain silent and hold position.
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 556)
	testing.expect(t, !has_signal(buf[:]))

	// Snapshot edit while paused preserves musical position with tempo scaling.
	publish(&rt, &snap_slow)
	process(&rt, buf[:])
	testing.expect(t, snap.borrows == 0 && snap_slow.borrows == 1)
	testing.expect_value(t, sync.atomic_load(&rt.frame), 1112)
	publish(&rt, &snap)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 556)

	// Seek clamping while paused (negative -> 0, overflow -> plan.length).
	transport_seek(&rt, -42)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 0)
	transport_seek(&rt, plan.length + 5000)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), plan.length)
	transport_seek(&rt, 1200)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 1200)

	// Resume from paused seek, then seek while playing and verify crossfade.
	transport_play(&rt)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 1456)

	transport_seek(&rt, 200)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 456)
	old_cursor, new_cursor: audio.Cursor
	audio.seek(plan, &old_cursor, 1456)
	audio.process(plan, &old_cursor, old_ref[:FADE], true)
	audio.seek(plan, &new_cursor, 200)
	audio.process(plan, &new_cursor, ref[:], true)
	for i in 0 ..< FADE {
		want := old_ref[i] + (ref[i] - old_ref[i]) * (f32(i + 1) / f32(FADE))
		testing.expect(t, samples_close(buf[i], want))
	}
	for i in FADE ..< len(buf) {
		testing.expect(t, samples_close(buf[i], ref[i]))
	}

	// Stop followed immediately by play (before process) restarts from frame 0.
	transport_stop(&rt)
	transport_play(&rt)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 256)
	testing.expect(t, rt.playing)

	// Stop from paused resets cursor to 0.
	transport_pause(&rt)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 256)
	transport_stop(&rt)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 0)
	testing.expect(t, !rt.playing && !transport_running(&rt))

	// Pause while stopped must not leak keep_pos into a subsequent play + stop.
	transport_pause(&rt)
	transport_play(&rt)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 256)
	transport_stop(&rt)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 0)
	testing.expect(t, !rt.playing)

	// Coalesced stop + seek before process parks at sought frame; seek + stop parks at 0.
	transport_play(&rt)
	process(&rt, buf[:])
	transport_stop(&rt)
	transport_seek(&rt, 400)
	process(&rt, buf[:])
	testing.expect(t, !rt.playing && !transport_running(&rt))
	testing.expect_value(t, sync.atomic_load(&rt.frame), 400)

	transport_play(&rt)
	process(&rt, buf[:])
	transport_seek(&rt, 900)
	transport_stop(&rt)
	process(&rt, buf[:])
	testing.expect(t, !rt.playing && !transport_running(&rt))
	testing.expect_value(t, sync.atomic_load(&rt.frame), 0)
}

@(test)
transport_loop_and_once :: proc(t: ^testing.T) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	root, ok := make_test_bundle(t, vm.arena_allocator(&scratch))
	if !ok {return}
	defer os.remove_all(root)

	plan_arena: vm.Arena
	defer vm.arena_destroy(&plan_arena)
	// Fast tempo (300 BPM): 1 bar = 0.8s = 38400 frames. Kick at beat 4 (28800)
	// rings for 21600 frames -> plan.frames (50400) > plan.length (38400).
	plan := compile_test_plan(t, root, "kick", 300_000, 1, 3 * model.PPQ, &plan_arena)
	if plan == nil {return}
	if !testing.expect(t, plan.length == 38400 && plan.frames > plan.length) {return}

	rt: Playback
	defer release_audition(&rt)
	snap := Snapshot {
		plan = plan,
	}
	publish(&rt, &snap)

	// Default once == false loops across plan.length.
	testing.expect(t, !sync.atomic_load(&rt.once))
	transport_seek(&rt, plan.length - 100)
	transport_play(&rt)
	buf: [256][2]f32
	process(&rt, buf[:])
	testing.expect(t, rt.playing && transport_running(&rt))
	testing.expect_value(t, sync.atomic_load(&rt.frame), 156)

	// Switch to one-shot (once = true): plays past plan.length through full decay tail,
	// then automatically stops and resets to 0 at plan.frames.
	sync.atomic_store(&rt.once, true)
	transport_seek(&rt, plan.length - 100)
	process(&rt, buf[:])
	testing.expect(t, rt.playing && transport_running(&rt))
	testing.expect_value(t, sync.atomic_load(&rt.frame), plan.length + 156)
	testing.expect(t, has_signal(buf[100:]))

	// Advance until one-shot completes.
	blocks := 0
	for transport_running(&rt) && blocks < 500 {
		process(&rt, buf[:])
		blocks += 1
	}
	testing.expect(t, blocks > 0 && blocks < 500)
	testing.expect(t, !transport_running(&rt) && !rt.playing)
	testing.expect_value(t, sync.atomic_load(&rt.frame), 0)

	// Re-triggering play in one-shot mode plays again from frame 0.
	transport_play(&rt)
	process(&rt, buf[:])
	testing.expect(t, rt.playing && transport_running(&rt))
	testing.expect_value(t, sync.atomic_load(&rt.frame), 256)

	// Switching from once=true mid-tail back to loop=true wraps safely.
	transport_seek(&rt, plan.length + 200)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), plan.length + 456)
	sync.atomic_store(&rt.once, false)
	process(&rt, buf[:])
	testing.expect(t, rt.playing)
	testing.expect_value(t, sync.atomic_load(&rt.frame), 256)
}

@(test)
audition_independent_and_mixing :: proc(t: ^testing.T) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	root, ok := make_test_bundle(t, vm.arena_allocator(&scratch))
	if !ok {return}
	defer os.remove_all(root)

	plan_arena: vm.Arena
	defer vm.arena_destroy(&plan_arena)
	main_plan := compile_test_plan(t, root, "snare", 120_000, 1, 0, &plan_arena)
	if main_plan == nil {return}

	rt: Playback
	defer release_audition(&rt)
	snap := Snapshot {
		plan = main_plan,
	}
	publish(&rt, &snap)

	// Error cases leave audition idle and slots unborrowed.
	testing.expect(t, audition_sample(&rt, root, "missing", 60) != "")
	testing.expect(t, audition_sample(&rt, root, "kick", 200) != "")
	testing.expect_value(t, sync.atomic_load(&rt.preview_frame), 0)
	for &slot in rt.preview_slots {
		testing.expect(t, !sync.atomic_load(&slot.borrowed))
	}

	// Audition while main transport is stopped.
	err := audition_sample(&rt, root, "kick", 60)
	if !testing.expect(t, err == "", err) {return}
	buf, solo_aud, solo_main: [256][2]f32
	process(&rt, buf[:])
	testing.expect(t, !rt.playing && sync.atomic_load(&rt.frame) == 0)
	testing.expect_value(t, sync.atomic_load(&rt.preview_frame), 256)
	testing.expect(t, has_signal(buf[:]))
	testing.expect(t, sync.atomic_load(&rt.peak[0]) > 0)

	// Run audition to EOF and verify slot release and preview_frame == 0.
	for blocks := 0; sync.atomic_load(&rt.preview_frame) > 0 && blocks < 200; blocks += 1 {
		process(&rt, buf[:])
	}
	testing.expect_value(t, sync.atomic_load(&rt.preview_frame), 0)
	testing.expect(t, !rt.preview_playing)
	for &slot in rt.preview_slots {
		testing.expect(t, !sync.atomic_load(&slot.borrowed))
	}

	// Simultaneous main playback + audition mixes additively without interference.
	aud_arena: vm.Arena
	defer vm.arena_destroy(&aud_arena)
	aud_plan: ^audio.Plan
	{
		context.allocator = vm.arena_allocator(&aud_arena)
		aud_plan, err = audio.audition(root, "kick", 60, RATE)
		if !testing.expect(t, err == "" && aud_plan != nil, err) {return}
	}
	main_cur, aud_cur: audio.Cursor
	audio.process(main_plan, &main_cur, solo_main[:], true)
	audio.process(aud_plan, &aud_cur, solo_aud[:], false)

	transport_play(&rt)
	err = audition_sample(&rt, root, "kick", 60)
	if !testing.expect(t, err == "", err) {return}
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 256)
	testing.expect_value(t, sync.atomic_load(&rt.preview_frame), 256)
	for i in 0 ..< len(buf) {
		testing.expect(t, samples_close(buf[i], solo_main[i] + solo_aud[i]))
	}

	// Main transport stop/pause/seek do not interrupt audition playback.
	transport_stop(&rt)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.frame), 0)
	testing.expect(t, !rt.playing)
	testing.expect_value(t, sync.atomic_load(&rt.preview_frame), 512)
	// After main's 128-frame fade-out, frames 128..255 are pure audition.
	audio.process(aud_plan, &aud_cur, solo_aud[:], false)
	for i in FADE ..< len(buf) {
		testing.expect(t, samples_close(buf[i], solo_aud[i]))
	}

	// Superseding a pending audition releases the stale slot; retrigger crossfades
	// over FADE frames and renders pure new audition thereafter.
	testing.expect(t, audition_sample(&rt, root, "snare", 60) == "")
	testing.expect(t, audition_sample(&rt, root, "pulse", 60) == "")
	borrowed_count := 0
	for &slot in rt.preview_slots {
		if sync.atomic_load(&slot.borrowed) {borrowed_count += 1}
	}
	// Only active kick and pending pulse are borrowed; superseded snare is free.
	testing.expect_value(t, borrowed_count, 2)

	// Retrigger with a longer sample so we can verify crossfade + post-fade.
	testing.expect(t, audition_sample(&rt, root, "snare", 60) == "")
	snare_plan: ^audio.Plan
	{
		context.allocator = vm.arena_allocator(&aud_arena)
		snare_plan, err = audio.audition(root, "snare", 60, RATE)
		if !testing.expect(t, err == "" && snare_plan != nil, err) {return}
	}
	old_tail, new_ref: [256][2]f32
	audio.process(aud_plan, &aud_cur, old_tail[:FADE], false)
	snare_cur: audio.Cursor
	audio.process(snare_plan, &snare_cur, new_ref[:], false)
	process(&rt, buf[:])
	testing.expect_value(t, sync.atomic_load(&rt.preview_frame), 256)
	for i in 0 ..< FADE {
		want := old_tail[i] + (new_ref[i] - old_tail[i]) * (f32(i + 1) / f32(FADE))
		testing.expect(t, samples_close(buf[i], want))
	}
	for i in FADE ..< len(buf) {
		testing.expect(t, samples_close(buf[i], new_ref[i]))
	}
	borrowed_count = 0
	for &slot in rt.preview_slots {
		if sync.atomic_load(&slot.borrowed) {borrowed_count += 1}
	}
	testing.expect_value(t, borrowed_count, 1)

	// Audition that finishes within a single block completes cleanly and releases its slot.
	testing.expect(t, audition_sample(&rt, root, "pulse", 72) == "")
	wide: [2048][2]f32
	process(&rt, wide[:])
	testing.expect_value(t, sync.atomic_load(&rt.preview_frame), 0)
	testing.expect(t, !rt.preview_playing)
	testing.expect(t, has_signal(wide[:]))
	for &slot in rt.preview_slots {
		testing.expect(t, !sync.atomic_load(&slot.borrowed))
	}

	// Stress rapid retriggers across varied block sizes including 0 and > FADE.
	big: [513][2]f32
	sizes := [5]int{0, 17, 128, 256, 513}
	for i in 0 ..< 40 {
		id := "kick" if i % 2 == 0 else "snare"
		testing.expect(t, audition_sample(&rt, root, id, 60 + (i % 5)) == "")
		if i % 3 != 0 {
			process(&rt, big[:sizes[i % len(sizes)]])
		}
	}
	release_audition(&rt)
	testing.expect_value(t, sync.atomic_load(&rt.preview_frame), 0)
	for &slot in rt.preview_slots {
		testing.expect(t, !sync.atomic_load(&slot.borrowed))
	}
}

@(test)
transport_handoff_compat :: proc(t: ^testing.T) {
	rt: Playback
	a := audio.Plan {
		rate        = RATE,
		length      = 48000,
		frames      = 48000,
		tempo_milli = 120000,
	}
	b := audio.Plan {
		rate        = RATE,
		length      = 96000,
		frames      = 96000,
		tempo_milli = 60000,
	}
	old := Snapshot {
		plan = &a,
	}
	stale := Snapshot {
		plan = &a,
	}
	newer := Snapshot {
		plan = &b,
	}
	buf: [128][2]f32
	publish(&rt, &old)
	transport_play(&rt)
	process(&rt, buf[:])
	testing.expect(t, rt.cursor.frame == 128 && old.borrows == 1)
	publish(&rt, &stale)
	publish(&rt, &newer)
	testing.expect(t, stale.borrows == 0 && old.borrows == 1 && newer.borrows == 1)
	process(&rt, buf[:17])
	testing.expect(t, old.borrows == 0 && newer.borrows == 1 && rt.cursor.frame == 273)
	transport_stop(&rt)
	process(&rt, buf[:])
	testing.expect(t, rt.frame == 0 && !rt.playing && !transport_running(&rt))
}
