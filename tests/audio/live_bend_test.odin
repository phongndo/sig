package audio_tests

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:slice"
import "core:testing"
import "core:time"

@(private)
wheel_message :: proc(ch, value: int) -> u32 {
	return u32(0xe0 | ch | (value & 127) << 8 | (value >> 7) << 16)
}

@(test)
live_bend_matches_arranged :: proc(t: ^testing.T) {
	for rate in ([?]int{8000, 48000, 192000}) {
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		p := keys_song()
		p.tempo_milli = 125000 // two ticks per ms
		key := 93 if rate == 8000 else 69
		pat := &p.patterns[0]
		pat.notes[0].key = key
		pat.notes[0].duration = 26 // pedal up at 8ms plus the live 5ms release
		pat.expression = []model.Expression_Event {
			{"a", "bend", "before", 0, 0},
			{"b", "bend", "before", 4, 16383},
			{"c", "bend", "before", 8, 8192},
			{"d", "bend", "before", 12, 4500},
		}
		plan, why := audio.compile(&p, "", rate)
		if !testing.expect_value(t, why, "") {return}
		full := make([][2]f32, rate * 14 / 1000)
		cursor: audio.Cursor
		audio.process(plan, &cursor, full, false)
		for block in ([?]int{1, 95, 256, len(full)}) {
			c := new(audio.Controller)
			defer audio.destroy_controller(c)
			if !testing.expect_value(
				t,
				audio.bind_controller(c, "", "k", rate, 0, 0, model.SOUND_KEYS),
				"",
			) {return}
			out := make([][2]f32, len(full))
			base := u32(0xffff_fffc)
			{
				context.allocator, context.temp_allocator =
					mem.panic_allocator(), mem.panic_allocator()
				audio.controller_push_at(c, wheel_message(3, 0), 0, base)
				audio.controller_push_at(c, u32(0x93 | key << 8 | 127 << 16), 0, base)
				audio.controller_push_at(c, wheel_message(3, 14000), 0, base + 2)
				audio.controller_push_at(c, wheel_message(3, 16383), 0, base + 2)
				audio.controller_push_at(c, wheel_message(4, 4000), 0, base + 3)
				audio.controller_push_at(c, 0x0079b3, 0, base + 4) // CC121
				audio.controller_push_at(c, 0x7f40b3, 0, base + 5)
				audio.controller_push_at(c, u32(0x83 | key << 8), 0, base + 5)
				audio.controller_push_at(c, wheel_message(3, 4500), 0, base + 6)
				audio.controller_push_at(c, 0x0040b3, 0, base + 8)
				audio.controller_push_at(c, wheel_message(3, 8000), 0, base + 9) // release pitch stays fixed
				for at := 0; at < len(out); at += block {
					audio.controller_mix(
						c,
						out[at:min(at + block, len(out))],
						300 + at,
						true,
						p.tempo_milli,
					)
				}
			}
			testing.expect(t, slice.equal(out, full) && c.active_voices == 0)
			for val, i in ([?]i16{-8192, 8191, 0, -3692, 0}) {
				ev, ok := audio.next_performance(c)
				testing.expect(t, ok && !ev.dropped && ev.wheel == val && ev.channel == 3)
				testing.expect(
					t,
					ev.clock == i * rate * 2 / 1000 &&
					ev.frame == 300 + ev.clock &&
					ev.playing &&
					ev.tempo_milli == 125000,
				)
				testing.expect(t, ev.moved == (i > 0 && i < 4))
			}
			_, extra := audio.next_performance(c)
			testing.expect(t, !extra)
		}
	}
}

@(test)
live_bend_queues :: proc(t: ^testing.T) {
	c := new(audio.Controller)
	defer free(c)
	defer audio.destroy_controller(c)
	if !testing.expect_value(
		t,
		audio.bind_controller(c, "", "k", 48000, 0, 0, model.SOUND_KEYS),
		"",
	) {return}
	buf: [64][2]f32
	audio.controller_push(c, wheel_message(1, 12000))
	audio.controller_push(c, 0x7f3c91)
	audio.controller_push(c, 0x7f3c90)
	audio.controller_mix(c, buf[:], 0, false)
	first, _ := audio.next_performance(c)
	second, _ := audio.next_performance(c)
	testing.expect(t, first.wheel == 3808 && second.wheel == 0)
	// A flooded wheel cannot consume all note-off slots, stick at its
	// last value or block a fresh bend sent after the queue drains.
	for _ in 0 ..< audio.CONTROLLER_EVENT_CAP {audio.controller_push(c, wheel_message(1, 100))}
	audio.controller_push(c, 0x003c80)
	audio.controller_mix(c, buf[:], 0, false)
	release, _ := audio.next_performance(c)
	center, _ := audio.next_performance(c)
	testing.expect(t, release.channel == 0 && release.key == 60 && !release.moved)
	testing.expect(t, center.channel == 1 && center.moved && center.wheel == 0)
	// Stall only the capture consumer. Keep sounding at the actual pitch,
	// flag a single gap and leave room for the final release.
	for i in 0 ..< audio.CONTROLLER_CAPTURE_CAP + 1 {
		audio.controller_push(c, wheel_message(1, i))
		audio.controller_mix(c, buf[:], 0, false)
	}
	audio.controller_push(c, 0x003c81)
	audio.controller_mix(c, buf[:], 0, false)
	gaps, ends := 0, 0
	for {
		ev, ok := audio.next_performance(c)
		if !ok {break}
		if ev.dropped && ev.moved {gaps += 1}
		if !ev.moved && ev.key == 60 && ev.channel == 1 && ev.velocity == 0 {ends += 1}
	}
	testing.expect(t, gaps == 1 && ends == 1)
	audio.controller_handoff(c)
	audio.controller_push_at(c, wheel_message(1, 16383), 0)
	audio.controller_push(c, 0x7f3c91)
	audio.controller_mix(c, buf[:], 0, false)
	panic, _ := audio.next_performance(c)
	attack, _ := audio.next_performance(c)
	testing.expect(t, panic.key < 0 && attack.key == 60 && attack.wheel == 0)
	audio.controller_push(c, wheel_message(1, 1000))
	audio.controller_mix(c, buf[:], 0, false)
	audio.controller_panic(c)
	audio.controller_mix(c, buf[:], 0, false)
	testing.expect(t, c.wheel == {})
	testing.expect_value(t, audio.bind_controller(c, "", "m", 48000, 0, 0, model.SOUND_MIDI), "")
	saved := c.event_write
	for _ in 0 ..< 1024 {audio.controller_push(c, wheel_message(0, 1))}
	testing.expect(t, c.event_write == saved)
}

@(test)
live_bend_benchmark :: proc(t: ^testing.T) {
	if !#config(SIG_KEYS_BENCH, false) {return}
	for moves in ([?]int{0, 1, 16}) {
		c := new(audio.Controller)
		defer free(c)
		defer audio.destroy_controller(c)
		begin := time.tick_now()
		if !testing.expect_value(
			t,
			audio.bind_controller(c, "", "k", 48000, 0, 0, model.SOUND_KEYS),
			"",
		) {return}
		bind := time.tick_since(begin)
		for i in 0 ..< audio.CONTROLLER_VOICES {
			audio.controller_push(c, u32(0x90 | (i % 16) | (48 + i) << 8 | 127 << 16))
		}
		N :: 4096
		times: [N]i64
		sum: f64
		out: [64][2]f32
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			for i in -128 ..< N {
				out = {}
				for ch in 0 ..< moves {audio.controller_push(c, wheel_message(ch, (i * 37 + ch * 11) & 16383))}
				start := time.tick_now()
				audio.controller_mix(c, out[:], 0, false)
				stop := time.tick_now()
				if i >= 0 {times[i] = i64(time.tick_diff(start, stop))}
				for {_, ok := audio.next_performance(c); if !ok {break}}
				for f in out {sum += f64(abs(f.x) + abs(f.y))}
			}
		}
		testing.expect(t, sum > 0 && c.active_voices == audio.CONTROLLER_VOICES)
		slice.sort(times[:])
		fmt.printfln(
			"Live Keys 32 voices 48k @64, %d wheel channels. ns p50/p95/p99/max %d/%d/%d/%d, bind %v, checksum %.7f",
			moves,
			times[N / 2],
			times[N * 95 / 100],
			times[N * 99 / 100],
			times[N - 1],
			bind,
			sum,
		)
	}
}

@(test)
live_bend_steal :: proc(t: ^testing.T) {
	c := new(audio.Controller)
	defer free(c)
	defer audio.destroy_controller(c)
	if !testing.expect_value(
		t,
		audio.bind_controller(c, "", "k", 48000, 0, 0, model.SOUND_KEYS),
		"",
	) {return}
	buf: [64][2]f32
	audio.controller_push(c, wheel_message(0, 16383))
	for i in 0 ..< audio.CONTROLLER_VOICES {audio.controller_push(c, u32(0x7f0090 | (i + 48) << 8))}
	audio.controller_mix(c, buf[:], 0, false)
	for _ in 0 ..< audio.CONTROLLER_VOICES {_, _ = audio.next_performance(c)}
	audio.controller_push(c, 0x0080e1) // invalid data byte
	audio.controller_push(c, 0x7f3c91)
	audio.controller_mix(c, buf[:], 0, false)
	off, _ := audio.next_performance(c)
	on, _ := audio.next_performance(c)
	testing.expect(t, off.key == 48 && off.channel == 0 && off.velocity == 0)
	testing.expect(t, on.key == 60 && on.channel == 1 && on.wheel == 0)
	testing.expect(t, c.active_voices == audio.CONTROLLER_VOICES)
	testing.expect(t, c.voices[0].phase == u64(64) << 32 && c.voices[1].wheel == 8191)
}
