package audio_tests

import "../../src/audio"
import "../../src/model"
import le "core:encoding/endian"
import "core:fmt"
import "core:math"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(private = "file")
dc_wav :: proc(rate, frames: int, value: f64) -> []byte {
	out := make([]byte, 44 + frames * 2)
	copy(out[0:4], "RIFF")
	le.unchecked_put_u32le(out[4:8], u32(36 + frames * 2))
	copy(out[8:16], "WAVEfmt ")
	le.unchecked_put_u32le(out[16:20], 16)
	le.unchecked_put_u16le(out[20:22], 1)
	le.unchecked_put_u16le(out[22:24], 1)
	le.unchecked_put_u32le(out[24:28], u32(rate))
	le.unchecked_put_u32le(out[28:32], u32(rate * 2))
	le.unchecked_put_u16le(out[32:34], 2)
	le.unchecked_put_u16le(out[34:36], 16)
	copy(out[36:40], "data")
	le.unchecked_put_u32le(out[40:44], u32(frames * 2))
	q := i16(clamp(math.round(value * 32768.0), -32768.0, 32767.0))
	for i in 0 ..< frames {
		le.unchecked_put_u16le(out[44 + 2 * i:], u16(q))
	}
	return out
}

@(private = "file")
near_stereo :: proc(a, b: [2]f32, eps: f32 = 1e-4) -> bool {
	return abs(a.x - b.x) <= eps && abs(a.y - b.y) <= eps
}

@(private = "file")
read_pcm16_stereo :: proc(t: ^testing.T, path: string) -> [][2]f32 {
	raw, err := os.read_entire_file(path, context.allocator)
	testing.expect(t, err == nil && len(raw) >= 44)
	if err != nil || len(raw) < 44 {return nil}
	n := (len(raw) - 44) / 4
	out := make([][2]f32, n)
	for i in 0 ..< n {
		l := i16(le.unchecked_get_u16le(raw[44 + i * 4:]))
		r := i16(le.unchecked_get_u16le(raw[44 + i * 4 + 2:]))
		out[i] = {f32(l) / 32768.0, f32(r) / 32768.0}
	}
	return out
}

@(test)
route_submix_send_and_post_bus_meters :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// Constant 0.5 mono WAV at 48 kHz; velocity 127 preserves exact 0.5 amplitude.
	p, root := project(t, dc_wav(48000, 1024, 0.5))
	defer os.remove_all(root)

	// Graph (deliberately out of topological order in tracks[] to verify topo sort):
	//   master_bus (idx 0): -6 dB, pan +0.5 -> Master
	//   fx_bus     (idx 1):  0 dB, pan -0.5 -> Master
	//   drums      (idx 2): -6 dB, pan  0.0 -> main to master_bus, send -6 dB to fx_bus
	//   dry        (idx 3):  0 dB, pan  0.0 -> direct to Master + send -12 dB to fx_bus
	p.tracks = []model.Track {
		{id = "sub", name = "Sub", gain_db = -6, pan = 0.5},
		{id = "fx", name = "FX", gain_db = 0, pan = -0.5},
		{id = "drums", name = "Drums", gain_db = -6, pan = 0},
		{id = "dry", name = "Dry", gain_db = 0, pan = 0},
	}
	p.clips = []model.Clip {
		{id = "c_drums", track = "drums", pattern = "pattern", tick = 0},
		{id = "c_dry", track = "dry", pattern = "pattern", tick = 0},
	}
	p.routes = []model.Route {
		{source = "drums", destination = "sub", gain_db = 0, send = false},
		{source = "drums", destination = "fx", gain_db = -6, send = true},
		{source = "dry", destination = "fx", gain_db = -12, send = true},
	}

	plan, why := audio.compile(&p, root, 48000)
	if !testing.expect(t, why == "", why) {return}

	out_off, out_rt: [128][2]f32
	c_off, c_rt: audio.Cursor
	levels := new(audio.Levels)
	audio.process(plan, &c_off, out_off[:], false)
	audio.process_metered(plan, &c_rt, out_rt[:], false, levels)

	// Offline process() and real-time process_metered() must match bit-for-bit.
	for i in 0 ..< len(out_off) {
		testing.expect(t, out_off[i] == out_rt[i])
	}

	// Verify exact post-fader linear math:
	g6 := f32(math.pow(10.0, -6.0 / 20.0))
	g12 := f32(math.pow(10.0, -12.0 / 20.0))
	drums_post := [2]f32{0.5 * g6, 0.5 * g6}
	dry_post := [2]f32{0.5, 0.5}
	sub_post := drums_post * [2]f32{g6 * 0.5, g6 * 1.0}
	fx_in := drums_post * g6 + dry_post * g12
	fx_post := fx_in * [2]f32{1.0, 0.5}
	master_expected := sub_post + fx_post + dry_post

	testing.expect(t, near_stereo(out_off[0], master_expected))
	// Post-bus level metering matches post-fader bus outputs.
	testing.expect(t, near_stereo(levels.peaks[0], sub_post))
	testing.expect(t, near_stereo(levels.peaks[1], fx_post))
	testing.expect(t, near_stereo(levels.peaks[2], drums_post))
	testing.expect(t, near_stereo(levels.peaks[3], dry_post))
}

@(test)
route_mute_and_solo_propagation :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p, root := project(t, dc_wav(48000, 512, 0.5))
	defer os.remove_all(root)

	base_tracks := [3]model.Track {
		{id = "src", name = "Src", gain_db = 0, pan = 0},
		{id = "bus", name = "Bus", gain_db = -6, pan = 0},
		{id = "other", name = "Other", gain_db = 0, pan = 0},
	}
	p.clips = []model.Clip {
		{id = "c0", track = "src", pattern = "pattern", tick = 0},
		{id = "c1", track = "other", pattern = "pattern", tick = 0},
	}
	p.routes = []model.Route{{source = "src", destination = "bus", gain_db = 0, send = false}}

	// 1. Muting downstream bus silences upstream src; unrouted other still plays.
	tracks := base_tracks
	tracks[1].muted = true
	p.tracks = tracks[:]
	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect(t, err == "", err) {return}
	buf: [64][2]f32
	cur: audio.Cursor
	audio.process(plan, &cur, buf[:], false)
	testing.expect(t, near_stereo(buf[0], {0.5, 0.5}))

	// 2. Soloing downstream bus keeps src -> bus audible and silences other.
	tracks = base_tracks
	tracks[1].solo = true
	p.tracks = tracks[:]
	plan, err = audio.compile(&p, root, 48000)
	if !testing.expect(t, err == "", err) {return}
	cur = {}
	audio.process(plan, &cur, buf[:], false)
	g6 := f32(math.pow(10.0, -6.0 / 20.0))
	testing.expect(t, near_stereo(buf[0], {0.5 * g6, 0.5 * g6}))

	// 3. Soloing upstream src passes through downstream bus to Master and silences other.
	tracks = base_tracks
	tracks[0].solo = true
	p.tracks = tracks[:]
	plan, err = audio.compile(&p, root, 48000)
	if !testing.expect(t, err == "", err) {return}
	cur = {}
	audio.process(plan, &cur, buf[:], false)
	testing.expect(t, near_stereo(buf[0], {0.5 * g6, 0.5 * g6}))

	// 4. Muting a soloed bus produces silence (mute wins).
	tracks = base_tracks
	tracks[1].solo = true
	tracks[1].muted = true
	p.tracks = tracks[:]
	plan, err = audio.compile(&p, root, 48000)
	if !testing.expect(t, err == "", err) {return}
	cur = {}
	audio.process(plan, &cur, buf[:], false)
	testing.expect(t, buf[0] == [2]f32{0, 0})
}

@(test)
route_block_split_and_live_preview_equivalence :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p, root := project(t, audio.fixture())
	defer os.remove_all(root)

	p.tracks = []model.Track {
		{id = "src", name = "Src", gain_db = -3, pan = -0.25},
		{id = "bus", name = "Bus", gain_db = -6, pan = 0.25},
		{id = "aux", name = "Aux", gain_db = -4, pan = -0.5},
	}
	p.clips = []model.Clip{{id = "c0", track = "src", pattern = "pattern", tick = 0}}
	p.routes = []model.Route {
		{source = "src", destination = "bus", gain_db = 0, send = false},
		{source = "src", destination = "aux", gain_db = -6, send = true},
	}

	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect(t, err == "", err) {return}

	// Block-size equivalence across irregular splits and loop boundaries.
	N :: 4096
	ref, split_off, split_rt: [N][2]f32
	c_ref, c_off, c_rt: audio.Cursor
	levels := new(audio.Levels)
	audio.process(plan, &c_ref, ref[:], true)
	sizes := [8]int{1, 7, 17, 63, 64, 65, 129, 513}
	for at, k := 0, 0; at < N; k += 1 {
		step := min(sizes[k % len(sizes)], N - at)
		audio.process(plan, &c_off, split_off[at:at + step], true)
		audio.process_metered(plan, &c_rt, split_rt[at:at + step], true, levels)
		at += step
	}
	for i in 0 ..< N {
		testing.expect(t, ref[i] == split_off[i] && ref[i] == split_rt[i])
	}

	// Live preview on a pure bus (track 1) matches an offline recompiled plan bit-for-bit after 5 ms ramp.
	p_bus := p
	bus_tracks := []model.Track {
		p.tracks[0],
		{id = "bus", name = "Bus", gain_db = -12, pan = -0.5},
		p.tracks[2],
	}
	p_bus.tracks = bus_tracks
	plan_bus, berr := audio.compile(&p_bus, root, 48000)
	if !testing.expect(t, berr == "", berr) {return}

	audio.reset_mix(levels)
	audio.preview_mix(levels, plan, 1, audio.balance(-12, -0.5))
	c_live, c_baked: audio.Cursor
	warm, post_live, post_baked: [512][2]f32
	// Advance 512 frames (> 240 frame 5 ms ramp) then compare steady-state output bit-exact.
	audio.process_metered(plan, &c_live, warm[:], true, levels)
	audio.process(plan_bus, &c_baked, warm[:], true)
	audio.process_metered(plan, &c_live, post_live[:], true, levels)
	audio.process(plan_bus, &c_baked, post_baked[:], true)
	for i in 0 ..< len(post_live) {
		testing.expect(t, post_live[i] == post_baked[i])
	}

	// Live preview on source track (track 0) propagates through both submix bus and send!
	p_src := p
	src_tracks := []model.Track {
		{id = "src", name = "Src", gain_db = -9, pan = 0.5},
		p.tracks[1],
		p.tracks[2],
	}
	p_src.tracks = src_tracks
	plan_src, serr := audio.compile(&p_src, root, 48000)
	if !testing.expect(t, serr == "", serr) {return}

	audio.reset_mix(levels)
	audio.preview_mix(levels, plan, 0, audio.balance(-9, 0.5))
	c_live, c_baked = {}, {}
	audio.process_metered(plan, &c_live, warm[:], true, levels)
	audio.process(plan_src, &c_baked, warm[:], true)
	audio.process_metered(plan, &c_live, post_live[:], true, levels)
	audio.process(plan_src, &c_baked, post_baked[:], true)
	for i in 0 ..< len(post_live) {
		testing.expect(t, post_live[i] == post_baked[i])
	}
}

@(test)
route_stems_additive_sum_and_cycle_rejection :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	p, root := project(t, audio.fixture())
	defer os.remove_all(root)

	// Two source tracks feeding a shared submix bus plus a parallel send bus.
	p.tracks = []model.Track {
		{id = "kick", name = "Kick", gain_db = -3, pan = -0.3},
		{id = "snare", name = "Snare", gain_db = -2, pan = 0.4},
		{id = "drumbus", name = "Drum Bus", gain_db = -4, pan = 0.1},
		{id = "fx", name = "FX", gain_db = -6, pan = -0.5},
	}
	p.clips = []model.Clip {
		{id = "c0", track = "kick", pattern = "pattern", tick = 0},
		{id = "c1", track = "snare", pattern = "pattern", tick = 240},
	}
	p.routes = []model.Route {
		{source = "kick", destination = "drumbus", gain_db = 0, send = false},
		{source = "snare", destination = "drumbus", gain_db = 0, send = false},
		{source = "drumbus", destination = "fx", gain_db = -6, send = true},
		{source = "snare", destination = "fx", gain_db = -12, send = true},
	}

	master_wav := fmt.aprintf("%s/master.wav", root)
	stem_dir := fmt.aprintf("%s/stems", root)
	mstats, merr := audio.render(&p, root, master_wav, 48000)
	if !testing.expect(t, merr == "", merr) {return}
	srep, serr := audio.stems(&p, root, stem_dir, 48000)
	if !testing.expect(t, serr == "", serr) {return}
	testing.expect(t, srep.tracks == 4 && srep.frames == mstats.frames)

	master := read_pcm16_stereo(t, master_wav)
	kick := read_pcm16_stereo(t, fmt.aprintf("%s/kick.wav", stem_dir))
	snare := read_pcm16_stereo(t, fmt.aprintf("%s/snare.wav", stem_dir))
	drumbus := read_pcm16_stereo(t, fmt.aprintf("%s/drumbus.wav", stem_dir))
	fx := read_pcm16_stereo(t, fmt.aprintf("%s/fx.wav", stem_dir))

	// Pure buses without own source clips are silent; source stems sum to Master!
	max_diff: f32 = 0
	kick_peak, snare_peak: f32 = 0, 0
	for i in 0 ..< len(master) {
		testing.expect(t, drumbus[i] == [2]f32{0, 0} && fx[i] == [2]f32{0, 0})
		kick_peak = max(kick_peak, abs(kick[i].x), abs(kick[i].y))
		snare_peak = max(snare_peak, abs(snare[i].x), abs(snare[i].y))
		sum := kick[i] + snare[i] + drumbus[i] + fx[i]
		max_diff = max(max_diff, abs(sum.x - master[i].x), abs(sum.y - master[i].y))
	}
	testing.expect(t, kick_peak > 0.01 && snare_peak > 0.01)
	// PCM16 quantization bound across summed stems (<= 2 LSB).
	testing.expect(t, max_diff <= 2.0 / 32768.0)

	// Cycle rejection (2-node cycle, 3-node cycle, self-route) fails compilation cleanly.
	p_cycle := p
	p_cycle.routes = []model.Route {
		{source = "kick", destination = "drumbus", gain_db = 0, send = false},
		{source = "drumbus", destination = "kick", gain_db = -6, send = true},
	}
	_, cyc_err := audio.compile(&p_cycle, root, 48000)
	testing.expect(t, cyc_err != "")

	p_cycle.routes = []model.Route {
		{source = "kick", destination = "drumbus", gain_db = 0, send = false},
		{source = "drumbus", destination = "fx", gain_db = 0, send = false},
		{source = "fx", destination = "kick", gain_db = -6, send = true},
	}
	_, cyc3_err := audio.compile(&p_cycle, root, 48000)
	testing.expect(t, cyc3_err != "")

	p_cycle.routes = []model.Route {
		{source = "kick", destination = "kick", gain_db = -6, send = true},
	}
	_, self_err := audio.compile(&p_cycle, root, 48000)
	testing.expect(t, self_err != "")
}
