package audio_tests

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"

// The 128-frame worker or 1024-frame offline path, excluding the external
// processor, file I/O and IPC. A shared send survives on both paths.
@(test)
track_path_benchmark :: proc(t: ^testing.T) {
	if !#config(SIG_TRACK_BENCH, false) {return}
	for n in ([3]int{4, 8, 48}) {
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		data, err := audio.studio_tone("keys")
		if !testing.expect_value(t, err, "") {return}
		p, root := project(t, data)
		defer os.remove_all(root)
		p.samples[0].loop_start, p.samples[0].loop_end = 19200, 30448
		p.patterns[0].length = 4 * model.BAR
		p.patterns[0].notes[0].duration = p.patterns[0].length
		p.tracks = make([]model.Track, n)
		p.clips = make([]model.Clip, n)
		for &track, i in p.tracks {
			track.id = fmt.aprintf("channel%d", i)
			track.pan, track.gain_db = f64(i % 7 - 3) * 0.18, -30
			p.clips[i] = {track.id, track.id, "pattern", 0, false}
		}
		if n > 4 {
			tracks := make([]model.Track, n + 2)
			copy(tracks, p.tracks)
			tracks[n].id, tracks[n + 1].id = "group", "room"
			p.tracks = tracks
			main := n * 3 / 4
			p.routes = make([]model.Route, main + 2)
			for i in 0 ..< main {
				p.routes[i] = {tracks[i].id, "group", 0, false}
			}
			p.routes[main] = {"channel0", "room", -12, true}
			p.routes[main + 1] = {"group", "room", -9, true}
			count := 4 if n == 8 else model.MAX_EFFECTS
			p.effects = make([]model.Effect, count)
			for &fx, i in p.effects[:count - 3] {
				fx = {
					id    = fmt.aprintf("c%d", i),
					track = tracks[(i + 1) * n / (count - 2)].id,
					kind  = "compressor",
				}
			}
			p.effects[count - 3] = {
				id    = "bus",
				track = "group",
				kind  = "limiter",
			}
			p.effects[count - 2] = {
				id    = "reverb",
				track = "room",
				kind  = "convolver",
				asset = ":studio",
			}
			p.effects[count - 1] = {
				id   = "master",
				kind = "limiter",
			}
		}
		measure_path(t, &p, root, "channel0")
		if n > 4 {measure_path(t, &p, root, "group")}
	}
}

@(private = "file")
measure_path :: proc(t: ^testing.T, p: ^model.Project, root, id: string) {
	stream, err := audio.open_track_stream(p, root, id, 48000, true)
	if !testing.expect_value(t, err, "") {return}
	mix, why := audio.open_track_mix(stream, 0)
	if !testing.expect_value(t, why, "") {return}
	BLOCK :: #config(SIG_TRACK_BLOCK, 128)
	#assert(BLOCK == 128 || BLOCK == 1024)
	N :: 262144 / BLOCK
	src, dst: [2][BLOCK]f32
	input, output := [2][]f32{src[0][:], src[1][:]}, [2][]f32{dst[0][:], dst[1][:]}
	tap, total: [N]i64
	check: f64
	for i in -8192 / BLOCK ..< len(tap) {
		ok: bool
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			start := time.tick_now()
			ok = audio.read_track_stream(stream, input)
			next := time.tick_now()
			ok = ok && audio.process_track_mix(mix, input, output)
			end := time.tick_now()
			if i >= 0 {
				tap[i] = i64(time.tick_diff(start, next))
				total[i] = i64(time.tick_diff(start, end))
			}
		}
		if !testing.expect(t, ok) {return}
		for v, j in src[0] {check += f64(abs(v)) + f64(abs(dst[1][j]))}
	}
	testing.expect(t, check > 0 && stream.cursor.frame < stream.frames)
	slice.sort(tap[:])
	slice.sort(total[:])
	fmt.printfln(
		"%d voices %d FX %s %d frames ns p50/p95/p99 tap %d/%d/%d total %d/%d/%d checksum %.12f",
		len(p.clips),
		len(p.effects),
		id,
		BLOCK,
		tap[N / 2],
		tap[N * 95 / 100],
		tap[N * 99 / 100],
		total[N / 2],
		total[N * 95 / 100],
		total[N * 99 / 100],
		check,
	)
}
