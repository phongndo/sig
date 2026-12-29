package audio_tests

import "../../src/audio"
import "../../src/model"
import le "core:encoding/endian"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"

// Identical left channels expose any dip or doubling. Opposite right
// channels independently reveal each side's exact gain and fade direction.
@(private = "file")
blend_wave :: proc(rate: int, invert, vary: bool) -> []byte {
	frames := rate / 4
	wav := make([]byte, 44 + 4 * frames)
	h := audio.header(rate, 2, frames)
	copy(wav, h[:])
	for i in 0 ..< frames {
		amp := 8192 + (i * 37) % 16384 if vary else 24576
		le.unchecked_put_u16le(wav[44 + 4 * i:], u16(amp))
		le.unchecked_put_u16le(wav[46 + 4 * i:], u16(-amp if invert else amp))
	}
	return wav
}

// Both center cuts retain the original clocks and ramps. The two outside
// pieces of the old recording still play up to and from their native cuts.
@(private = "file")
blend_project :: proc(
	t: ^testing.T,
	old, new_rate: int,
	vary := false,
) -> (
	p: model.Project,
	root: string,
) {
	p, root = project(t, blend_wave(old, false, vary))
	path := fmt.aprintf("%s/assets/alt.wav", root)
	testing.expect(t, os.write_entire_file(path, blend_wave(new_rate, true, vary)) == nil)
	p.samples = make([]model.Sample, 2)
	p.tracks = make([]model.Track, 2)
	p.patterns = make([]model.Pattern, 2)
	p.clips = make([]model.Clip, 4)
	p.audio_clips = make([]model.Audio_Clip, 4)
	p.blends = make([]model.Blend, 1)
	p.blends[0] = {
		from         = "a",
		to           = "b",
		start_tick   = 1,
		end_tick     = 423,
		milliseconds = 5,
	}
	for id, i in ([2]string{"pulse", "alt"}) {
		p.samples[i].id = id
		p.tracks[i].id = id
		n := make([]model.Note, 1)
		n[0] = {id, id, 0, 60, 127, 0, ""}
		p.patterns[i] = {
			id     = id,
			length = 480,
			notes  = n,
		}
	}
	for id, i in ([4]string{"a", "b", "left", "right"}) {
		rate, track := old, "pulse"
		if i == 1 {rate, track = new_rate, "alt"}
		a := &p.audio_clips[i]
		a^ = {
			id       = id,
			sample   = track,
			rate     = rate,
			frames   = rate / 4,
			fade_end = rate / 4,
		}
		a.start_frame = model.source_at_tick(a^, p.tempo_milli, 1)
		a.end_frame = model.source_at_tick(a^, p.tempo_milli, 423)
		if i == 2 {a.start_frame, a.end_frame = 0, a.start_frame}
		if i == 3 {a.start_frame, a.end_frame = a.end_frame, a.frames}
		start := model.tick_at_source(a^, p.tempo_milli, a.start_frame)
		p.clips[i] = {id, track, track, start, false}
	}
	return
}

@(test)
blend_comp_shared_phase :: proc(t: ^testing.T) {
	for pair in ([3][2]int{{48000, 44100}, {44100, 48000}, {8000, 192000}}) {
		a: vm.Arena
		defer vm.arena_destroy(&a)
		context.allocator = vm.arena_allocator(&a)
		p, root := blend_project(t, pair[0], pair[1])
		defer os.remove_all(root)
		for rate in ([6]int{8000, 11025, 44100, 48000, 96000, 192000}) {
			for ms in ([2]int{1, 100}) {
				p.blends[0].milliseconds = ms
				plan, why := audio.compile(&p, root, rate)
				if !testing.expect_value(t, why, "") {return}
				testing.expect_value(t, plan.voices, 2)
				dst := make([][2]f32, plan.frames)
				c: audio.Cursor
				audio.process(plan, &c, dst, false)
				left, right :=
					model.frame(1, p.tempo_milli, rate), model.frame(423, p.tempo_milli, rate)
				// Walk the sample phases directly, independent of the compiler's ceiling division.
				for x in p.audio_clips[:2] {
					step := u64(((x.rate << 32) + rate / 2) / rate)
					for u64(left) * step >> 32 < u64(x.start_frame) {left += 1}
					for u64(right - 1) * step >> 32 >= u64(x.end_frame) {right -= 1}
				}
				if pair[0] == 48000 && rate == 48000 {
					testing.expect_value(t, left, 26) // output frame 25 is still old-only
				}
				n := (ms * rate + 500) / 1000
				for x, j in dst[:right + 3] {
					v := clamp(f64(min(j - left, right - 1 - j)) / f64(n - 1), 0, 1)
					g := v * v * (3 - 2 * v)
					if !(abs(f64(x[0]) - 0.75) <= 2e-7 &&
						   abs(f64(x[1]) - 0.75 * (1 - 2 * g)) <= 4e-7) {
						testing.expectf(
							t,
							false,
							"%v -> %d, %dms at %d got %v (incoming %.9f)",
							pair,
							rate,
							ms,
							j,
							x,
							g,
						)
						return
					}
				}
			}
		}
	}
}

@(test)
blend_comp_seek_and_meter :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := blend_project(t, 48000, 48000, true)
	defer os.remove_all(root)
	for &x in p.audio_clips {
		x.fade_in, x.fade_out = 2400, 3200
		x.origin_tick, x.origin_frame = 240, 6000
	}
	plan, why := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, why, "") {return}
	ref := make([][2]f32, plan.frames)
	c: audio.Cursor
	audio.process(plan, &c, ref, false)
	// Left stays on the exact pre-cut envelope across both ramps.
	for x, j in ref {
		v := min(1.0, f64(j) / 2400, f64(11999 - j) / 3200)
		amp := f64(8192 + (j * 37) % 16384) / 32768
		if !testing.expect(t, abs(f64(x[0]) - amp * v * v * (3 - 2 * v)) <= 2e-7) {return}
	}
	buf: [317][2]f32
	levels := new(audio.Levels)
	context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
	audio.seek(plan, &c, 0)
	for i := 0; i < len(ref); {
		n := min(1 + (i * 73) % len(buf), len(ref) - i)
		audio.process_metered(plan, &c, buf[:n], false, levels)
		if !testing.expect(t, slice.equal(ref[i:i + n], buf[:n])) {return}
		i += n
	}
	for i in 0 ..< 256 {
		start := (i * 7919) % (len(ref) - len(buf))
		audio.seek(plan, &c, start)
		audio.process(plan, &c, buf[:], false)
		if !testing.expect(t, slice.equal(ref[start:start + len(buf)], buf[:])) {return}
	}
	for &x in levels.buses[0] {x = {9, 9}}
	audio.seek(plan, &c, 4200)
	audio.process_metered(plan, &c, buf[:], false, levels)
	testing.expect_value(t, levels.peaks[0], [2]f32{})
	testing.expect(t, levels.peaks[1][0] > 0.5)
	// An offset live preview must advance with the fader's timeline even
	// when the replaced interior skips the first part of the buffer.
	audio.seek(plan, &c, 10255)
	audio.preview_mix(levels, plan, 0, {0, 0})
	audio.process_metered(plan, &c, buf[:], false, levels)
	for x, i in buf {
		expected := ref[10255 + i]
		r := min(1.0, f32(i + 1) / 240)
		if !testing.expect(
			t,
			abs(x[0] - (expected[0] - r * (expected[0] + expected[1]) * 0.5)) <= 2e-7,
		) {return}
	}
}

@(test)
blend_comp_masks_and_short_window :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := blend_project(t, 48000, 44100)
	defer os.remove_all(root)
	for i in 0 ..< 5 {
		p.clips[1].muted = i == 0
		p.tracks[1].muted = i == 1
		p.tracks[0].solo = i == 2
		listen: audio.Listen
		mute := [1]audio.Lane_ID{{"alt", "alt"}}
		if i == 3 {listen.mute = mute[:]}
		route := [1]model.Route{{"alt", "pulse", 0, false}}
		if i == 4 {p.routes = route[:]}
		plan, why := audio.compile(&p, root, 48000, listen)
		if !testing.expect_value(t, why, "") {return}
		c: audio.Cursor
		buf: [320][2]f32
		audio.process(plan, &c, buf[:], false)
		testing.expect_value(t, buf[26][0], 0.75)
		if i == 4 {
			testing.expect_value(t, buf[300], [2]f32{0.75, -0.75})
		} else {
			testing.expect(t, buf[146][0] > 0.36 && buf[146][0] < 0.38)
			testing.expect_value(t, buf[300], [2]f32{})
		}
	}
	p.routes = nil
	for &x in p.audio_clips[:2] {x.end_frame = model.source_at_tick(x, p.tempo_milli, 10)}
	p.blends[0].end_tick = 10
	p.clips[0].muted, p.clips[1].muted = true, true
	plan, why := audio.compile(&p, root, 48000)
	testing.expect(t, plan == nil && why != "")
}

@(test)
blend_comp_voice_budget :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := blend_project(t, 44100, 48000)
	defer os.remove_all(root)
	// Earlier voices on the same track must survive the skipped center.
	others :: audio.MAX_VOICES - 2
	clips := make([]model.Clip, len(p.clips) + others + 1)
	copy(clips[others:], p.clips)
	for &clip, i in clips[:others] {clip = {fmt.aprintf("other%d", i), "pulse", "pulse", 0, false}}
	p.clips = clips[:len(clips) - 1]
	plan, why := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, plan.voices, audio.MAX_VOICES)
	levels := new(audio.Levels)
	c: audio.Cursor
	buf: [16][2]f32
	// The incoming shot starts one frame early. Overwrite the tapped
	// sliver even though no input from it reaches the output yet.
	levels.buses[1][0] = {9, 9}
	audio.seek(plan, &c, 25)
	audio.process_metered(plan, &c, buf[:1], false, levels)
	testing.expect_value(t, levels.peaks[1], [2]f32{})
	audio.seek(plan, &c, 4200)
	audio.process_metered(plan, &c, buf[:], false, levels)
	testing.expect_value(t, levels.peaks[0][0], 0.75 * others)
	testing.expect_value(t, buf[0][0], 0.75 * (others + 1))
	clips[len(clips) - 1] = {"extra", "pulse", "pulse", 0, false}
	p.clips = clips
	_, err := audio.compile(&p, root, 48000)
	testing.expect(t, err != "")
}

@(test)
blend_comp_benchmark :: proc(t: ^testing.T) {
	if !#config(SIG_BLEND_BENCH, false) {return}
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := blend_project(t, 48000, 44100, true)
	defer os.remove_all(root)
	p.blends[0].milliseconds = 20
	levels := new(audio.Levels)
	buf: [128][2]f32
	for name, i in ([3]string{"blend", "both", "single"}) {
		if i > 0 {p.blends = nil}
		if i == 2 {p.clips[0].muted = true}
		plan, err := audio.compile(&p, root, 48000)
		if !testing.expect_value(t, err, "") {return}
		for offset in ([2]int{27, 4200}) {
			c: audio.Cursor
			audio.seek(plan, &c, offset)
			// No event starts or ends in either 128-frame block.
			BATCH :: 2048
			times: [21]i64
			sum: f64
			for j in -1 ..< len(times) {
				start := time.tick_now()
				for k in 0 ..< BATCH {
					c.frame = offset
					audio.process_metered(plan, &c, buf[:], false, levels)
					sum += f64(buf[k % len(buf)][0])
				}
				if j >= 0 {times[j] = i64(time.tick_since(start)) / BATCH}
			}
			slice.sort(times[:])
			fmt.printfln(
				"%s @ %d, ns/128 p50 %d p95 %d sum %.6f",
				name,
				offset,
				times[10],
				times[19],
				sum,
			)
		}
	}
}
