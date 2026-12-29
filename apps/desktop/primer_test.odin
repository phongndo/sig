package main

import "../../src/audio"
import "../../src/model"
import bridge "../../src/monitor"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:time"

// Each active track plays one staggered stereo impulse. The first 16
// tracks form the maximal serial route for the optional stress run.
@(private)
prime_fixture :: proc(
	t: ^testing.T,
	a: ^vm.Arena,
	tempo := 120000,
	count := 4,
	live := false,
	irs := false,
	limit := model.MAX_EFFECTS,
) -> ^Snapshot {
	context.allocator = vm.arena_allocator(a)
	root, err := os.mkdir_temp("", "sig-prime-*", context.allocator)
	if !testing.expect(t, err == nil) {return nil}
	defer os.remove_all(root)
	if !testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", root)) == nil) {return nil}
	wav: [48]byte
	h := audio.header(RATE, 2, 1)
	copy(wav[:], h[:])
	wav[45], wav[47] = 0x10, 0xf8
	if !testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/assets/pulse.wav", root), wav[:]) == nil,
	) {return nil}
	stages := min(limit, count)
	p := model.Project {
		name        = "Stress",
		tempo_milli = tempo,
		samples     = []model.Sample{{id = "pulse"}},
		patterns    = []model.Pattern {
			{
				id = "pattern",
				length = 300,
				notes = []model.Note{{id = "n", sample = "pulse", key = 60, velocity = 127}},
			},
		},
		tracks      = make([]model.Track, count),
		clips       = make([]model.Clip, count),
		effects     = make([]model.Effect, stages),
		routes      = make([]model.Route, stages - 1),
	}
	params := []model.Parameter{{"lookahead_ms", 5}, {"true_peak", 1}}
	for &track, i in p.tracks {
		id := fmt.aprintf("lane-%d", i)
		track.id = id
		p.clips[i] = {
			id      = id,
			track   = id,
			pattern = "pattern",
			tick    = i,
		}
		if i < stages {
			p.effects[i] = {
				id         = id,
				track      = id,
				kind       = "limiter",
				parameters = params,
			}
			if i > 0 {p.routes[i - 1] = {
					source      = p.tracks[i - 1].id,
					destination = id,
				}}
		}
	}
	if irs {
		const_frames :: RATE * 10
		impulse := make([]byte, 44 + const_frames * 4)
		ir_header := audio.header(RATE, 2, const_frames)
		copy(impulse, ir_header[:])
		impulse[45], impulse[len(impulse) - 1] = 0x10, 0x10
		if !testing.expect(
			t,
			os.write_entire_file(fmt.aprintf("%s/assets/ir.wav", root), impulse) == nil,
		) {return nil}
		p.samples = []model.Sample{{id = "pulse"}, {id = "ir"}}
		for &fx in p.effects[stages - 2:] {
			fx.kind, fx.asset, fx.parameters = "convolver", "ir", nil
		}
	}
	slot := new(Snapshot)
	slot.plan, slot.problem = audio.compile_live(&p, root, RATE, "lane-0" if live else "")
	if !testing.expect_value(t, slot.problem, "") {return nil}
	slot.seed, slot.problem = audio.prepare_cursor(slot.plan)
	if !testing.expect_value(t, slot.problem, "") {return nil}
	return slot
}

@(private)
manual_primer :: proc(rt: ^Playback) {
	rt.primer = new(Primer)
}

@(private)
release_manual :: proc(rt: ^Playback) {
	for &a in rt.primer.arena {vm.arena_destroy(&a)}
	free(rt.primer)
}

@(test)
primed_transport :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	s := prime_fixture(t, &a)
	if s == nil {return}
	rt: Playback
	manual_primer(&rt)
	defer release_manual(&rt)
	p := rt.primer
	publish(&rt, s)
	transport_play(&rt)
	buf: [512][2]f32
	process(&rt, buf[:64])
	testing.expect(t, p.status == .Busy && !rt.playing && rt.frame == 0 && s.borrows == 2)
	for frame in buf[:64] {testing.expect(t, frame == {})}
	prepare_request(p)
	process(&rt, buf[:64])
	testing.expect(
		t,
		rt.playing && rt.frame == 64 && s.borrows == 1 && buf[0] == [2]f32{0.125, -0.0625},
	)

	// An obsolete job must never acknowledge a later control, even on a
	// same-plan seek with a prepared pointer still in the outgoing graph.
	transport_seek(&rt, 333)
	process(&rt, buf[:31])
	p.status = .Claimed
	transport_seek(&rt, 0)
	process(&rt, buf[:17])
	testing.expect(t, p.obsolete && rt.frame == 112 && transport_position(&rt) == 0)
	prepare_request(p)
	process(&rt, buf[:1])
	testing.expect(t, p.status == .Busy && p.frame == 0 && rt.frame == 113 && s.borrows == 2)
	prepare_request(p)
	process(&rt, buf[:64])
	testing.expect(
		t,
		rt.frame == 64 && s.borrows == 1 && buf[0] == [2]f32{0.125 / 64, -0.0625 / 64},
	)
	// Preview changed during priming. Discard the result and re-prime.
	transport_seek(&rt, 0)
	process(&rt, buf[:64])
	prepare_request(p)
	s.mix_row = 1
	s.mix_balance[0] = transmute(u64)([2]f32{0.25, 0.125})
	process(&rt, buf[:64])
	testing.expect(t, p.status == .Busy && rt.frame == 192 && p.key.track == 0)
	prepare_request(p)
	transport_stop(&rt)
	process(&rt, buf[:128])
	testing.expect(t, p.status == .Idle && !rt.playing && rt.frame == 0 && s.borrows == 1)

	// Count-in preflight holds the worker result across paused callbacks.
	word := rt.control
	state := &rt.click.count.state
	for phase in ([3]Count_Phase{.Cancelled, .Failed, .Off}) {
		state.generation += 1
		state.phase = .Counting
		preprime(&rt, word | CTRL_PLAY)
		prepare_request(p)
		state.phase = phase
		process(&rt, buf[:43])
		testing.expect(t, !p.counting && p.status == .Idle && rt.control == word && s.borrows == 1)
	}
	state.phase = .Counting
	preprime(&rt, word | CTRL_PLAY)
	prepare_request(p)
	state.generation += 1
	state.phase = .Starting
	testing.expect(t, !count_start(&rt, word))
	state.phase = .Counting
	process(&rt, buf[:1])
	testing.expect(t, !p.counting && p.status == .Idle)
	preprime(&rt, word | CTRL_PLAY)
	state.phase = .Starting
	testing.expect(t, p.status == .Busy && !count_start(&rt, word))
	state.phase = .Counting
	prepare_request(p)
	process(&rt, buf[:43])
	preprime(&rt, word | CTRL_PLAY)
	state.phase = .Starting
	testing.expect(t, count_start(&rt, word))
	process(&rt, buf[:1])
	testing.expect(t, rt.playing && rt.frame == 1 && buf[0].x > 0 && p.status == .Idle)
	transport_pause(&rt)
	process(&rt, buf[:55])
	word = rt.control
	state.phase = .Counting
	preprime(&rt, word | CTRL_PLAY)
	prepare_request(p)
	transport_seek(&rt, 300)
	state.phase = .Starting
	testing.expect(t, !count_start(&rt, word))
	process(&rt, buf[:51])
	testing.expect(t, !rt.playing && rt.frame == 300 && s.borrows == 1)
}

@(test)
primed_roll :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	old := prime_fixture(t, &a, count = 32)
	slow := prime_fixture(t, &a, 60000, count = 32)
	other := prime_fixture(t, &a)
	if old == nil || slow == nil || other == nil {return}
	rt: Playback
	manual_primer(&rt)
	defer release_manual(&rt)
	p := rt.primer
	buf: [600][2]f32
	publish(&rt, old)
	transport_play(&rt)
	process(&rt, buf[:64])
	prepare_request(p)
	process(&rt, buf[:64])
	// A new tempo lands 512 output frames ahead, inside the third block.
	publish(&rt, slow)
	process(&rt, buf[:117])
	testing.expect(t, p.remaining == 395 && p.frame == 2 * (64 + 512) && rt.active == old)
	prepare_request(p)
	process(&rt, buf[:310])
	testing.expect(t, p.remaining == 85 && rt.frame == 491)
	process(&rt, buf[:192])
	// At 120 BPM impulses are 25 frames apart. After the boundary at
	// index 85, the 60 BPM side enters at frame 1152 with 50-frame spacing.
	impulse := [2]f32{0.125, -0.0625}
	for got, i in buf[:192] {
		want := impulse if (491 + i) % 25 == 0 else [2]f32{}
		if i >= 85 {
			incoming := impulse if (1152 + i - 85) % 50 == 0 else [2]f32{}
			want += (incoming - want) * (f32(i - 85 + 1) / 107)
		}
		if !testing.expectf(t, got == want, "handoff frame %d: %v vs %v", i, got, want) {return}
	}
	testing.expect(
		t,
		rt.frame == 2 * (64 + 512) + 107 &&
		rt.active == slow &&
		old.borrows == 0 &&
		slow.borrows == 1,
	)

	// Miss the boundary on purpose. No unbounded catch-up is allowed.
	publish(&rt, old)
	process(&rt, buf[:333])
	p.status = .Claimed
	process(&rt, buf[:255])
	testing.expect(t, p.obsolete && rt.active == slow && rt.frame == 1259 + 588)
	publish(&rt, other)
	process(&rt, buf[:64])
	testing.expect(t, old.borrows == 1 && other.borrows == 1 && slow.borrows == 1)
	prepare_request(p)
	process(&rt, buf[:14])
	testing.expect(
		t,
		p.status == .Busy && p.key.slot == other && p.remaining == 1010 && old.borrows == 0,
	)
	prepare_request(p)
	process(&rt, buf[:600])
	process(&rt, buf[:411])
	testing.expect(
		t,
		rt.active == other && other.borrows == 1 && slow.borrows == 0 && p.status == .Idle,
	)
	testing.expect_value(t, rt.frame, (1259 + 588 + 64 + 1024 + 1) / 2 + 1)

	// An exact boundary at the end of the old block wraps the old region
	// before applying the incoming tempo conversion.
	rt.loop_ticks = u64(1)
	transport_seek(&rt, 0)
	process(&rt, buf[:73])
	prepare_request(p)
	process(&rt, buf[:39])
	testing.expect(t, rt.frame == 14)
	publish(&rt, slow)
	process(&rt, buf[:512])
	testing.expect(t, p.remaining == 0 && p.frame == 2 && rt.frame == 1)
	prepare_request(p)
	process(&rt, buf[:13])
	testing.expect(
		t,
		rt.frame == 15 && rt.active == slow && p.status == .Idle && other.borrows == 0,
	)
}

@(test)
primed_live :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	s := prime_fixture(t, &a, live = true)
	if s == nil {return}
	rt: Playback
	manual_primer(&rt)
	defer release_manual(&rt)
	page := new(bridge.Page)
	defer free(page)
	for &sample in page.samples {sample = {0.1, 0.2}}
	page.write = bridge.CAPACITY
	bridge.connect(&s.input, page)
	defer bridge.connect(&s.input, nil)
	publish(&rt, s)
	buf: [1401][2]f32
	process(&rt, buf[:64])
	testing.expect(t, page.read == 64 && !rt.playing && rt.frame == 0)
	transport_play(&rt)
	process(&rt, buf[:112])
	prepare_request(rt.primer)
	testing.expect(t, page.read == 176 && rt.frame == 0)
	process(&rt, buf[:])
	testing.expect(t, page.read == 1577 && rt.frame == 1401 && rt.playing && buf[0].x == 0.125)
	transport_seek(&rt, 0)
	process(&rt, buf[:13])
	prepare_request(rt.primer)
	process(&rt, buf[:100])
	testing.expect(t, page.read == 1690 && rt.frame == 100)
	transport_pause(&rt)
	process(&rt, buf[:64])
	testing.expect(t, page.read == 1754 && !rt.playing && rt.frame == 100)
	process(&rt, buf[:])
	testing.expect(t, page.read == 3155 && rt.frame == 100)
	testing.expect(t, buf[1399].x > 0 && buf[1399].y > 0)
}

@(test)
primed_retirement :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	s := prime_fixture(t, &a)
	next := prime_fixture(t, &a)
	if s == nil || next == nil {return}
	rt: Playback
	buf: [64][2]f32
	publish(&rt, s)
	transport_play(&rt)
	if !testing.expect(t, start_primer(&rt)) {return}
	defer stop_primer(&rt)
	// Simulate a scrub storm. Reusing one publication must not steal a
	// worker or active borrow. The final seek is the only required result.
	for i in 0 ..< 512 {
		transport_seek(&rt, i * 11)
		if i % 2 == 0 {publish(&rt, next)} else {publish(&rt, s)}
		process(&rt, buf[:])
	}
	for _ in 0 ..< 1000 {
		if rt.control & CTRL_HAS_SEEK == 0 {break}
		time.sleep(time.Millisecond)
		process(&rt, buf[:])
	}
	if !testing.expect(
		t,
		rt.active == s && rt.frame == 511 * 11 + 64 && s.borrows == 1 && next.borrows == 0,
	) {return}
	publish(&rt, next)
	process(&rt, buf[:])
	publish(&rt, s)
	stop_primer(&rt)
	testing.expect(t, rt.pending == s && rt.active == s && next.borrows == 0 && s.borrows == 2)
	testing.expect(
		t,
		rt.cursor.reset &&
		rt.cursor.frame == 511 * 11 + 128 &&
		rt.cursor.inserts == s.seed.inserts,
	)
	// Reopen with a pending publication and exercise shutdown in flight.
	testing.expect(t, start_primer(&rt))
	process(&rt, buf[:])
	stop_primer(&rt)
	testing.expect(t, rt.pending == s && s.borrows == 2 && rt.primer == nil)
	transport_stop(&rt)
	process(&rt, buf[:])
	testing.expect(t, s.borrows == 1 && rt.frame == 0 && !rt.playing)
}

@(private)
prime_report :: proc(label: string, times: []i64, limit: i64 = 0) {
	slice.sort(times)
	n := len(times)
	fmt.printf(
		"%s, %d samples, ns p50/p99/max %d/%d/%d",
		label,
		n,
		times[n / 2],
		times[(99 * n - 1) / 100],
		times[n - 1],
	)
	if limit > 0 {
		late := 0
		for elapsed in times {if elapsed > limit {late += 1}}
		fmt.printf(", %d over budget", late)
	}
	fmt.println()
}

@(test)
primed_benchmark :: proc(t: ^testing.T) {
	if !#config(SIG_COMPENSATION_BENCH, false) {return}
	a: vm.Arena
	defer vm.arena_destroy(&a)
	s := prime_fixture(t, &a, count = model.MAX_ITEMS)
	if s == nil {return}
	buffer: [256][2]f32
	// Bound the largest mutable cursor even when both allowed convolvers
	// use full ten-second stereo impulse responses.
	heavy := prime_fixture(t, &a, count = model.MAX_ITEMS, irs = true)
	if heavy == nil {return}
	{
		rt: Playback
		manual_primer(&rt)
		defer release_manual(&rt)
		publish(&rt, heavy)
		transport_play(&rt)
		for _ in 0 ..< 3 {
			transport_seek(&rt, 0)
			device_output(&rt, buffer[:64])
			prepare_request(rt.primer)
			if !testing.expect(t, rt.primer.ok) {return}
			device_output(&rt, buffer[:64])
		}
		used := vm.arena_total_used(&rt.primer.arena[0])
		fmt.printfln("14 serial limiters and two 10 s IRs: %d bytes/cursor", used)
		testing.expect(t, used > 16 << 20 && used < 24 << 20)
	}
	single := prime_fixture(t, &a, count = model.MAX_ITEMS, limit = 1)
	if single == nil {return}
	for size in ([2]int{64, 256}) {
		out := buffer[:size]
		period := i64(size) * 1_000_000_000 / RATE
		fmt.printfln("48 kHz / %d frames, budget %d ns", size, period)
		rt: Playback
		rt.scope = new(Spectrum_Tap)
		defer free(rt.scope)
		transport_play(&rt)
		cold, transition, arrival: [128]i64
		warm: [1000]i64
		for slot in ([2]^Snapshot{single, s}) {
			publish(&rt, slot)
			device_output(&rt, out)
			for &elapsed in cold {
				transport_seek(&rt, 0)
				start := time.tick_now()
				device_output(&rt, out)
				elapsed = i64(time.tick_since(start))
			}
			prime_report(
				"single limiter" if slot == single else "direct cold seek",
				cold[:],
				period,
			)
		}
		if !testing.expect(t, start_primer(&rt)) {return}
		defer stop_primer(&rt)
		variable: [4096]i64
		for starting in ([2]bool{true, false}) {
			n := 0
			for &elapsed, i in arrival {
				if starting {transport_stop(&rt); device_output(&rt, out)}
				request := time.tick_now()
				if starting {transport_play(&rt)} else {transport_seek(&rt, 0)}
				for {
					start := time.tick_now()
					device_output(&rt, out)
					taken := i64(time.tick_since(start))
					if rt.playing && sync.atomic_load(&rt.control) & CTRL_HAS_SEEK == 0 {
						elapsed = i64(time.tick_since(request))
						transition[i] = taken
						if !testing.expect(t, rt.frame == size && out[0] != {}) {return}
						break
					}
					if n >= len(variable) || time.tick_since(request) > time.Second {
						testing.expect(t, false, "timed out awaiting prime")
						return
					}
					variable[n] = taken
					n += 1
					time.sleep(time.Duration(max(0, period - taken)))
				}
			}
			prime_report("worker outstanding", variable[:n], period)
			prime_report("first playback" if starting else "seek crossfade", transition[:], period)
			prime_report("request to audible block", arrival[:])
		}
		for &elapsed in warm {
			start := time.tick_now()
			device_output(&rt, out)
			elapsed = i64(time.tick_since(start))
		}
		prime_report("continuous", warm[:], period)
		fmt.printfln(
			"worker cursor arenas %d and %d bytes",
			vm.arena_total_used(&rt.primer.arena[0]),
			vm.arena_total_used(&rt.primer.arena[1]),
		)
	}
}

@(test)
primed_once :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	old := prime_fixture(t, &a)
	next := prime_fixture(t, &a)
	if old == nil || next == nil {return}
	rt := Playback {
		single = true,
		once   = true,
	}
	manual_primer(&rt)
	defer release_manual(&rt)
	p := rt.primer
	buf: [128][2]f32
	publish(&rt, old)
	transport_seek(&rt, old.plan.frames - 32)
	transport_play(&rt)
	process(&rt, buf[:8])
	prepare_request(p)
	process(&rt, buf[:8])
	testing.expect(t, rt.playing && rt.frame == old.plan.frames - 24)
	publish(&rt, next)
	process(&rt, buf[:64])
	testing.expect(t, !rt.playing && !transport_running(&rt))
	process(&rt, buf[:64])
	testing.expect(
		t,
		rt.active == next && p.status == .Idle && old.borrows == 0 && next.borrows == 1,
	)

	// A seek received while the old output drains must survive its EOF.
	transport_seek(&rt, next.plan.frames - 30)
	transport_play(&rt)
	process(&rt, buf[:8])
	prepare_request(p)
	process(&rt, buf[:8])
	transport_seek(&rt, 0)
	process(&rt, buf[:64])
	testing.expect(t, !rt.playing && transport_running(&rt))
	prepare_request(p)
	process(&rt, buf[:43])
	testing.expect(t, rt.playing && rt.frame == 43 && p.status == .Idle)

	// Simulate a worker allocation failure. An unprepared cursor can
	// never reach the graph as an accidental bypass.
	transport_seek(&rt, 99)
	process(&rt, buf[:12])
	p.ok = false
	p.status = .Ready
	process(&rt, buf[:8])
	testing.expect(t, !transport_running(&rt) && p.failed && next.borrows == 1)
	process(&rt, buf[:10])
	testing.expect(t, !rt.playing && rt.frame == 99 && p.status == .Idle)
}

@(test)
primed_count_boundary :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	s := prime_fixture(t, &a)
	if s == nil {return}
	rt: Playback
	manual_primer(&rt)
	defer release_manual(&rt)
	publish(&rt, s)
	click_set(&rt, false, 0)
	request := count_begin(&rt, 1, 0, 120000, {}, true)
	click_record(&rt, 0, 120000)
	if !testing.expect(t, count_activate(request)) {return}
	out: [137][2]f32
	device_output(&rt, out[:])
	testing.expect(t, rt.primer.counting && rt.primer.status == .Busy)
	prepare_request(rt.primer)
	for left := int(request.waiting.left) - len(out) - 13; left > 0; left -= len(out) {
		device_output(&rt, out[:min(left, len(out))])
	}
	device_output(&rt, out[:])
	testing.expect(t, rt.playing && rt.frame == 124 && rt.click.count.state.phase == .Started)
	testing.expect_value(t, out[13], [2]f32{0.125, -0.0625})
	testing.expect(t, s.borrows == 1 && !rt.primer.counting && rt.primer.status == .Idle)
}

@(test)
primed_wake :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	s := prime_fixture(t, &a)
	if s == nil {return}
	rt: Playback
	if !testing.expect(t, start_primer(&rt)) {return}
	defer stop_primer(&rt)
	out: [64][2]f32
	publish(&rt, s)
	device_output(&rt, out[:])
	for i in 0 ..< 8 {
		time.sleep(3 * time.Millisecond)
		if i % 2 == 0 {
			frame := transport_position(&rt)
			request := count_begin(&rt, 1, frame, 120000, {}, true)
			click_arm(&rt.click.anchor, sync.atomic_load(&rt.click.anchor.word), frame, 120000)
			testing.expect(t, count_activate(request))
			device_output(&rt, out[:])
			for _ in 0 ..< 500 {
				if sync.atomic_load(&rt.primer.status) == .Ready {break}
				time.sleep(time.Millisecond)
			}
			if !testing.expect(t, sync.atomic_load(&rt.primer.status) == .Ready) {return}
			count_cancel(request)
			device_output(&rt, out[:])
			click_record_stop(&rt)
			testing.expect(t, !rt.primer.counting && !transport_running(&rt))
		} else {
			transport_seek(&rt, 0)
			transport_play(&rt)
			for _ in 0 ..< 500 {
				device_output(&rt, out[:])
				if rt.playing {break}
				time.sleep(time.Millisecond)
			}
			if !testing.expect(t, rt.playing && rt.frame == 64) {return}
			transport_pause(&rt)
			device_output(&rt, out[:])
		}
		testing.expect(t, s.borrows == 1 && sync.atomic_load(&rt.primer.status) == .Idle)
	}
}
