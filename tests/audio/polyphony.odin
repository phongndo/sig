package audio_tests

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:slice"
import "core:testing"
import "core:time"

// Many simultaneous starts after an earlier group. Sorting must be stable
// across clips and notes so existing projects sum in the same order.
@(private = "file")
poly_song :: proc(count: int) -> model.Project {
	p := model.Project {
		name        = "Spread",
		tempo_milli = 120000,
		tracks      = make([]model.Track, count),
		patterns    = make([]model.Pattern, count),
		clips       = make([]model.Clip, count),
		samples     = make([]model.Sample, 1),
	}
	p.samples[0] = {
		id   = "k",
		name = "Keys",
		kind = model.SOUND_KEYS,
	}
	for &track, i in p.tracks {
		id := fmt.aprintf("row%03d", i)
		track = {
			id      = id,
			name    = id,
			gain_db = -32,
		}
		p.clips[i] = {
			id      = id,
			track   = id,
			pattern = id,
		}
		p.patterns[i] = {
			id     = id,
			name   = id,
			length = model.BAR,
			notes  = make([]model.Note, 1),
		}
		tick := (5 * i + 1) % 3
		p.patterns[i].notes[0] = {
			id       = "attack",
			sample   = "k",
			tick     = tick,
			key      = 33 + i % 64,
			velocity = 64 + i % 64,
			duration = model.PPQ - tick,
		}
	}
	return p
}

@(test)
polyphony_order :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	keys, why := audio.prepare_keyboard("", "k", 48000, kind = model.SOUND_KEYS)
	if !testing.expect_value(t, why, "") {return}
	for count in ([3]int{8, 64, audio.MAX_VOICES}) {
		p := poly_song(count)
		if !testing.expect_value(t, model.validate(&p), "") {return}
		plan, err := audio.compile(&p, "", 48000)
		if !testing.expect(t, err == "" && plan.voices == count, err) {return}
		// Independent scalar schedule using the same prepared instrument.
		want, got := make([][2]f32, 4096), make([][2]f32, 4096)
		m := new(audio.Levels)
		cur: audio.Cursor
		gain := audio.balance(-32, 0).x
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			for tick in 0 ..< 3 {
				at := model.frame(tick, p.tempo_milli, 48000)
				for pattern in p.patterns {
					n := pattern.notes[0]
					if n.tick != tick {continue}
					v := f32(n.velocity) / 127
					voice := audio.trigger(keys, n.key, gain * v, true, v)
					audio.play_voice(&voice, want[at:])
				}
			}
			steps := [?]int{1, 7, 64, 128, 259, 1025}
			for i, j := 0, 0; i < len(got); j += 1 {
				end := min(len(got), i + steps[j % len(steps)])
				audio.process_metered(plan, &cur, got[i:end], false, m)
				i = end
			}
		}
		testing.expect(t, got[100] != {} && slice.equal(want, got))
		for peak in m.peaks[:count] {testing.expect(t, peak.x > 0)}
		for peak in m.peaks[count:] {testing.expect(t, peak == {})}
	}
}

@(private = "file")
poly_route :: proc(p: ^model.Project) {
	half := len(p.tracks) / 2
	p.routes = make([]model.Route, half)
	p.automation = make([]model.Automation_Lane, 2 * len(p.tracks))
	for track, i in p.tracks {
		if i < half {p.routes[i] = {track.id, p.tracks[i + half].id, -12, true}}
		for name, j in ([2]string{"gain_db", "pan"}) {
			pts := make([]model.Automation_Point, 16)
			for &pt, k in pts {
				v := f64(k % 2)
				pt = {k, (-36 + 6 * v) if j == 0 else (v - 0.5), "linear"}
			}
			p.automation[2 * i + j] = {track.id, name, false, pts}
		}
	}
}

@(test)
polyphony_benchmark :: proc(t: ^testing.T) {
	if !#config(SIG_POLY_BENCH, false) {return}
	for rate in ([2]int{48000, 192000}) {
		a: vm.Arena
		defer vm.arena_destroy(&a)
		context.allocator = vm.arena_allocator(&a)
		p := poly_song(audio.MAX_VOICES)
		for routed in ([2]bool{false, true}) {
			if routed {poly_route(&p)}
			plan, err := audio.compile(&p, "", rate)
			if !testing.expect_value(t, err, "") {return}
			for span in ([3]int{1, 17, rate / 4}) {
				m := new(audio.Levels)
				cursor: audio.Cursor
				stats: [512]i64
				out: [64][2]f32
				first := rate / 200
				region := audio.Region{first, first + span}
				check: f64
				{
					context.allocator, context.temp_allocator =
						mem.panic_allocator(), mem.panic_allocator()
					for i in -32 ..< len(stats) {
						start := time.tick_now()
						audio.process_region(plan, &cursor, out[:], region, m)
						stop := time.tick_now()
						if i >= 0 {stats[i] = i64(time.tick_diff(start, stop))}
						for f in out {check += f64(abs(f.x) + abs(f.y))}
					}
				}
				testing.expect(t, check > 0)
				fmt.printfln(
					"%d Hz %d tracks routed %v loop %d checksum %.8f",
					rate,
					plan.voices,
					routed,
					span,
					check,
				)
				report_compensation("64 frames", stats[:], 64_000_000_000 / i64(rate))
			}
		}
	}
}
