package main

import "../../src/audio"
import "../../src/model"
import bridge "../../src/monitor"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:slice"
import "core:testing"
import "core:time"

// See docs/played-notes.md. No device, plug-in, worker or file access.
when #config(SIG_TAKE_BENCH, false) {
	@(test)
	instrument_callback :: proc(t: ^testing.T) {
		fmt.println("callback ns")
		fmt.println("frames mode p50 p95 p99 max")
		for n in ([?]int{64, 128, 379, 1024, 1057}) {
			for mode in Take_Path {measure_take(t, n, mode)}
		}
	}
}

@(private = "file")
Take_Path :: enum {
	Monitor,
	WAV,
	Held,
	Dense,
	Expression,
	Handoff,
}

@(private = "file")
measure_take :: proc(t: ^testing.T, n: int, mode: Take_Path) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	rt := new(Playback)
	rt.scope = new(Spectrum_Tap)
	page := new(bridge.Page)
	bridge.connect(&rt.monitor, page)
	// Identical stateless plans. The dry and return pan laws give an
	// independent oracle for every frame, including both sides of a fade.
	project := model.Project {
		name        = "Performance",
		tempo_milli = 120000,
		tracks      = []model.Track {
			{id = "keys", name = "Keys", pan = 0.5},
			{id = "bus", name = "Return", pan = -0.5},
		},
		routes      = []model.Route{{source = "keys", destination = "bus", send = true}},
		patterns    = []model.Pattern{{id = "p", name = "Empty", length = 8 * model.BAR}},
		clips       = []model.Clip{{id = "c", track = "keys", pattern = "p"}},
	}
	slots := [2]^Snapshot{new(Snapshot), new(Snapshot)}
	for s in slots {
		s.plan, s.problem = audio.compile_live(&project, "", RATE, "keys")
		if !testing.expect_value(t, s.problem, "") {return}
		s.seed, s.problem = audio.prepare_cursor(s.plan)
		if !testing.expect_value(t, s.problem, "") {return}
		bridge.connect(&s.input, page)
	}
	got := make([][2]f32, bridge.CAPACITY)
	want := make([][2]f32, bridge.CAPACITY)
	pcm := make([]i16, 2 * bridge.CAPACITY)
	seed := u32(0x5123abcd)
	for &v, i in page.samples {
		for &x in v {
			seed = seed * 1664525 + 1013904223
			x = f32(int(seed >> 16) - 32768) / 65536
		}
		dry := v * audio.CONTROLLER_GAIN
		for x, k in dry {pcm[2 * i + k] = i16(math.round(x * 32768))}
		strip := dry * [2]f32{0.5, 1}
		want[i] = strip + strip * [2]f32{1, 0.5}
	}
	// One held gate across punch-in, or one attack/release at each
	// sample, reaching the 256-event limit in every 128-frame block.
	events: [bridge.MAX_NOTES]bridge.Note
	for i in 0 ..< bridge.BLOCK {
		events[2 * i] = {0, 60, 90, i, 2}
		events[2 * i + 1] = {0, 60, 0, i, 2}
	}
	dense := mode == .Dense || mode == .Expression
	wheels: [bridge.PACKET_GESTURES]bridge.Gesture
	for &g, i in wheels {g = {0, 0, 0xd2 | (u32(i % 128) << 8)}}
	controls := wheels[:] if mode == .Expression else nil
	keys: bridge.Played_Keys
	for at := 0; at < bridge.CAPACITY; at += bridge.BLOCK {
		count := len(events) if dense else int(at == 0)
		bridge.publish_played(page, &keys, u32(at), events[:count], controls)
	}
	page.write = bridge.CAPACITY
	publish(rt, slots[0])
	transport_play(rt)
	device_output(rt, got[:bridge.BLOCK]) // settle the input ramp
	if !testing.expect(t, rt.playing) {return}
	job := new(Capture_Job)
	armed := mode == .WAV || mode == .Held || dense
	if armed {
		job.instrument = slots[0]
		job.clock = {
			anchor = &rt.click.anchor,
			tempo  = project.tempo_milli,
		}
		if mode != .WAV {
			job.transcript = new(bridge.Transcript)
			job.transcript.expression = new(bridge.Expression_Take)
		}
		slots[0].tap.current = job
	}

	FIRST :: 13 // deliberately straddle worker block and 1024-frame tile boundaries
	WARM :: 128
	COUNT :: 2048
	elapsed := make([]i64, WARM + COUNT)
	for i := 0; i < len(elapsed); {
		// Replay one prefilled page in batches small enough for
		// the capture ring and transcript. No disk thread is needed.
		page.read = FIRST
		job.produced = 0
		if job.transcript != nil {
			x := job.transcript.expression
			x.count = 0
			job.transcript^ = {
				expression = x,
			}
		}
		start_frame := rt.cursor.frame % slots[0].plan.length
		packets := min((bridge.CAPACITY - FIRST) / n, len(elapsed) - i)
		for k in 0 ..< packets {
			if mode == .Handoff {
				// After a take the old tap has retired. Alternate plans
				// on the same page every callback to stress that boundary.
				publish(rt, slots[(i + 1) % 2])
			}
			out := got[k * n:][:n]
			{
				context.allocator, context.temp_allocator =
					mem.panic_allocator(), mem.panic_allocator()
				start := time.tick_now()
				device_output(rt, out)
				elapsed[i] = i64(time.tick_since(start))
			}
			if mode == .Handoff && (rt.active != slots[(i + 1) % 2] || slots[i % 2].borrows != 0) {
				testing.expect(t, false, "missed plan handoff")
				return
			}
			i += 1
		}
		frames := packets * n
		end := FIRST + frames
		if !testing.expect(
			t,
			int(page.read) == end &&
			page.underruns == 0 &&
			slice.equal(mem.slice_to_bytes(got[:frames]), mem.slice_to_bytes(want[FIRST:end])),
			"unexpected monitor output",
		) {return}
		if !armed {continue}
		if !testing.expect(
			t,
			!job.stop &&
			!slots[0].tap.writing &&
			job.start_frame == start_frame &&
			job.produced == frames &&
			slice.equal(job.pcm[:2 * frames], pcm[2 * FIRST:2 * end]),
			"unexpected capture PCM",
		) {return}
		if job.transcript != nil {
			bridge.finish_performance(job.transcript, job.start_frame, frames)
			take, why := instrument_job_performance(job)
			if !testing.expect_value(t, why, "") {return}
			if !testing.expect(
				t,
				!take.expression_lost && (len(take.gestures) > 0) == (mode == .Expression),
			) {return}
			expected := frames if dense else 1
			if !testing.expect_value(t, len(take.notes), expected) {return}
			for note, j in take.notes {
				held := mode == .Held
				duration := u32(frames) if held else 0
				if note != (bridge.Played_Note{u32(j), duration, 60, 90, 2, held, held}) {
					testing.expect(t, false, "unexpected captured gate")
					return
				}
			}
		}
	}
	times := elapsed[WARM:]
	slice.sort(times)
	fmt.printfln(
		"%d %v %d %d %d %d",
		n,
		mode,
		times[COUNT / 2],
		times[COUNT * 95 / 100],
		times[COUNT * 99 / 100],
		times[COUNT - 1],
	)
}
