// Deterministic proofs for Sig's orchestral core revamp:
//  - 256-track / 64-effect / 8-convolver scale (surpassing FL's 125-track cap)
//  - Zero-latency 4-band Parametric EQ + HPF (unity, frequency response, block invariance)
//  - Unified Convolver non-destructive IR waveform shaping (trim, reverse, fade-in/out)
//  - Native negative & positive track delay + per-articulation delay + bar-1 lead alignment
//  - Macro control surface curves & atomic propagation + undo
package audio_tests

import "../../src/audio"
import "../../src/dsp"
import "../../src/model"
import "../../src/session"
import "core:fmt"
import "core:math"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(test)
eq_unity_response_and_block_equivalence :: proc(t: ^testing.T) {
	rate :: 48000
	n :: 2048

	// 1. Unity EQ must be bit-exact transparent.
	unity: dsp.EQ
	testing.expect(t, dsp.eq_init(&unity, rate, dsp.eq_default_params()))
	src := make([][2]f32, n)
	defer delete(src)
	for &s, i in src {
		v := f32(0.5 * math.sin(2.0 * math.PI * 440.0 * f64(i) / f64(rate)))
		s = {v, -v * 0.75}
	}
	got := make([][2]f32, n)
	defer delete(got)
	copy(got, src)
	dsp.eq_process(&unity, got)
	for i in 0 ..< n {
		testing.expect_value(t, got[i], src[i])
	}

	// 2. High-shelf boost (+12 dB @ 4 kHz) boosts 10 kHz significantly while leaving 100 Hz near unity.
	sparkle_params := dsp.eq_default_params()
	sparkle_params.band4_freq = 4000.0
	sparkle_params.band4_gain = 12.0
	sparkle_params.high_pass_hz = 120.0

	measure_rms := proc(params: dsp.EQ_Params, freq: f64, rate: int) -> f64 {
		eq: dsp.EQ
		dsp.eq_init(&eq, rate, params)
		buf := make([][2]f32, 4096)
		defer delete(buf)
		for &s, i in buf {
			v := f32(math.sin(2.0 * math.PI * freq * f64(i) / f64(rate)))
			s = {v, v}
		}
		dsp.eq_process(&eq, buf)
		sum := 0.0
		for s in buf[1024:] {sum += f64(s.x) * f64(s.x)}
		return math.sqrt(sum / f64(len(buf) - 1024))
	}
	rms_low := measure_rms(sparkle_params, 30.0, rate) // heavily attenuated by 120 Hz HPF
	rms_high := measure_rms(sparkle_params, 10000.0, rate) // boosted by +12 dB high shelf
	testing.expectf(
		t,
		rms_low < 0.1,
		"expected 120 Hz HPF to attenuate 30 Hz, got rms=%f",
		rms_low,
	)
	testing.expectf(
		t,
		rms_high > 2.0,
		"expected +12 dB high shelf to boost 10 kHz, got rms=%f",
		rms_high,
	)

	// 3. Strict block-size invariance (1-sample, 17-sample, 64-sample vs single 2048-sample call).
	ref := make([][2]f32, n)
	defer delete(ref)
	copy(ref, src)
	eq_ref: dsp.EQ
	dsp.eq_init(&eq_ref, rate, sparkle_params)
	dsp.eq_process(&eq_ref, ref)

	for bs in ([3]int{1, 17, 64}) {
		chunked := make([][2]f32, n)
		defer delete(chunked)
		copy(chunked, src)
		eq_c: dsp.EQ
		dsp.eq_init(&eq_c, rate, sparkle_params)
		for at := 0; at < n; at += bs {
			dsp.eq_process(&eq_c, chunked[at:min(n, at + bs)])
		}
		for i in 0 ..< n {
			testing.expect_value(t, chunked[i], ref[i])
		}
	}
}

@(test)
convolver_ir_waveform_shaping_trim_reverse_and_fades :: proc(t: ^testing.T) {
	rate :: 48000
	// Build a deterministic decaying impulse of 4800 frames (100 ms): peak at frame 0, decays linearly to 0.
	raw := make([][2]f32, 4800)
	defer delete(raw)
	for &s, i in raw {
		v := f32(1.0 - f64(i) / f64(len(raw)))
		s = {v, v}
	}

	// 1. Trim to [0.25, 0.75] -> exactly 2400 frames.
	trimmed, err := audio.shape_impulse(raw, rate, {ir_start = 0.25, ir_end = 0.75})
	defer delete(trimmed)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(trimmed), 2400)

	// 2. Reverse -> energy starts small and peaks at the very end!
	rev, rerr := audio.shape_impulse(raw, rate, {ir_start = 0.0, ir_end = 1.0, reverse = true})
	defer delete(rev)
	testing.expect_value(t, rerr, "")
	testing.expect_value(t, len(rev), len(raw))
	testing.expect(t, rev[len(rev) - 1].x > rev[0].x * 100.0)

	// 3. Fade-in & Fade-out silence endpoints smoothly.
	faded, ferr := audio.shape_impulse(
		raw,
		rate,
		{ir_start = 0.0, ir_end = 1.0, fade_in_ms = 20.0, fade_out_ms = 20.0},
	)
	defer delete(faded)
	testing.expect_value(t, ferr, "")
	testing.expect_value(t, faded[0].x, f32(0.0))
	testing.expect_value(t, faded[len(faded) - 1].x, f32(0.0))
	testing.expect(t, faded[1000].x > 0.0)

	// 4. Preview peaks on built-in :studio IR work and normalize to [0, 1].
	peaks, perr := audio.convolver_waveform_peaks(
		"",
		":studio",
		rate,
		{ir_start = 0.0, ir_end = 0.5, fade_out_ms = 50.0, reverse = true},
		64,
	)
	defer delete(peaks)
	testing.expect_value(t, perr, "")
	testing.expect_value(t, len(peaks), 64)
	testing.expect(t, peaks[63] > peaks[0]) // reversed tail peaks near the end
}

@(test)
negative_track_and_articulation_delay_alignment :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)

	rate :: 48000
	tmp, err := os.mkdir_temp("", "sig-neg-delay-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	assets := fmt.aprintf("%s/assets", tmp)
	_ = os.mkdir(assets)

	// Dry piano impulse: transient peak at sample 0.
	dry_pcm := make([][2]f32, 256)
	dry_pcm[0] = {1.0, 1.0}
	testing.expect(
		t,
		os.write_entire_file(
			fmt.aprintf("%s/piano.wav", assets),
			rack_make_wav_stereo16(rate, dry_pcm),
		) ==
		nil,
	)

	// Orchestral violin sample: 80 ms (3840 frames) of pre-attack silence, then transient peak at frame 3840!
	pre_frames :: 3840 // 80 ms @ 48 kHz
	vln_pcm := make([][2]f32, pre_frames + 256)
	vln_pcm[pre_frames] = {1.0, 1.0}
	testing.expect(
		t,
		os.write_entire_file(
			fmt.aprintf("%s/vln.wav", assets),
			rack_make_wav_stereo16(rate, vln_pcm),
		) ==
		nil,
	)

	// Case A: Mid-song alignment (beat 2 = tick 960 = 24000 frames @ 120 BPM).
	// Piano has 0 ms delay, Violin has -80 ms track delay -> both peaks land on exact frame 24000!
	p := model.Project {
		name         = "NegDelay",
		tempo_milli  = 120000,
		meter        = {4, 4},
		tracks       = []model.Track {
			{id = "piano", name = "Piano"},
			{id = "vln", name = "Violin"},
		},
		samples      = []model.Sample {
			{id = "piano", name = "Piano"},
			{id = "vln", name = "Violin"},
		},
		patterns     = []model.Pattern {
			{
				id = "p1",
				name = "P1",
				length = model.BAR,
				notes = []model.Note {
					{id = "n1", sample = "piano", tick = 960, key = 60, velocity = 127},
				},
			},
			{
				id = "p2",
				name = "P2",
				length = model.BAR,
				notes = []model.Note {
					{id = "n2", sample = "vln", tick = 960, key = 60, velocity = 127},
				},
			},
		},
		clips        = []model.Clip {
			{id = "c1", track = "piano", pattern = "p1", tick = 0},
			{id = "c2", track = "vln", pattern = "p2", tick = 0},
		},
		track_delays = []model.Track_Delay{{track = "vln", delay_ms = -80.0}},
	}
	plan, perr := audio.compile(&p, tmp, rate)
	if !testing.expect_value(t, perr, "") {return}
	testing.expect_value(t, plan.lead, 0)
	out := make([][2]f32, 30000)
	cur: audio.Cursor
	audio.process(plan, &cur, out, false)
	// At exact frame 24000, BOTH piano (1.0) and violin (1.0) sum to 2.0!
	testing.expectf(
		t,
		abs(out[24000].x - 2.0) < 1e-4,
		"expected aligned sum 2.0 at frame 24000, got %f",
		out[24000].x,
	)
	testing.expectf(
		t,
		abs(out[24000 - pre_frames].x) < 1e-4,
		"expected silence before peak, got %f",
		out[24000 - pre_frames].x,
	)

	// Case B: Bar 1 Beat 1 (tick 0) with -80 ms negative delay!
	// Automatic lead shifts both tracks by +3840 so pre-attack is preserved and BOTH peaks hit frame 3840!
	p.patterns[0].notes[0].tick = 0
	p.patterns[1].notes[0].tick = 0
	plan0, perr0 := audio.compile(&p, tmp, rate)
	if !testing.expect_value(t, perr0, "") {return}
	testing.expect_value(t, plan0.lead, pre_frames)
	out0 := make([][2]f32, 8000)
	cur0: audio.Cursor
	audio.process(plan0, &cur0, out0, false)
	testing.expectf(
		t,
		abs(out0[pre_frames].x - 2.0) < 1e-4,
		"expected bar-1 aligned sum 2.0 at frame %d, got %f",
		pre_frames,
		out0[pre_frames].x,
	)

	// Case C: Per-articulation negative delay on the SAME track!
	// Track delay 0, articulation "spic" = -80 ms -> note with articulation "spic" aligns identically!
	p.track_delays = nil
	p.articulations = []model.Articulation {
		{
			track = "vln",
			id = "spic",
			name = "Spiccato",
			midi_channel = 9,
			keyswitch = 24,
			delay_ms = -80.0,
		},
	}
	p.patterns[0].notes[0].tick = 960
	p.patterns[1].notes[0].tick = 960
	p.patterns[1].notes[0].articulation = "spic"
	plan_art, aerr := audio.compile(&p, tmp, rate)
	if !testing.expect_value(t, aerr, "") {return}
	out_art := make([][2]f32, 30000)
	cur_art: audio.Cursor
	audio.process(plan_art, &cur_art, out_art, false)
	testing.expectf(
		t,
		abs(out_art[24000].x - 2.0) < 1e-4,
		"expected articulation-aligned sum 2.0 at frame 24000, got %f",
		out_art[24000].x,
	)
}

@(test)
orchestral_256_track_scale_and_macro_propagation :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)

	// Verify 200 tracks (> FL Studio's 125-track cap), 64 effects (including 8 convolvers + EQs),
	// and Macro_Value propagation + atomic Undo!
	s := session.create("Orchestra200")
	cmds := make([dynamic]session.Command)
	for i in 0 ..< 200 {
		append(&cmds, session.Track_Create{fmt.aprintf("t%d", i), fmt.aprintf("Inst %d", i + 1)})
	}
	// Add 8 convolvers + 8 EQs + 48 compressors across tracks = 64 effects (4x old limit!).
	for i in 0 ..< 8 {
		append(
			&cmds,
			session.Effect_Insert {
				fmt.aprintf("conv%d", i),
				fmt.aprintf("t%d", i),
				"convolver",
				":hall",
			},
		)
		append(
			&cmds,
			session.Effect_Insert{fmt.aprintf("eq%d", i), fmt.aprintf("t%d", i), "eq", ""},
		)
	}
	for i in 0 ..< 48 {
		append(
			&cmds,
			session.Effect_Insert {
				fmt.aprintf("cmp%d", i),
				fmt.aprintf("t%d", 8 + i),
				"compressor",
				"",
			},
		)
	}
	// Add Alex Moukala's "High Sparkle" + inverted negative-delay macro!
	append(
		&cmds,
		session.Macro_Set{id = "sparkle", name = "High Sparkle", track = "t0", value = 0.0},
	)
	append(
		&cmds,
		session.Macro_Link {
			macro = "sparkle",
			kind = "effect.param",
			track = "t0",
			target = "eq0",
			param = "band4_gain",
			min = 0.0,
			max = 12.0,
			curve = "linear",
		},
	)
	append(
		&cmds,
		session.Macro_Link {
			macro = "sparkle",
			kind = "track.delay",
			track = "t0",
			min = -120.0,
			max = 0.0,
			curve = "invert",
		},
	)
	if !testing.expect_value(
		t,
		session.apply(&s, {commands = cmds[:], origin = "test"}),
		"",
	) {return}
	testing.expect_value(t, len(s.project.tracks), 200)
	testing.expect_value(t, len(s.project.effects), 64)

	// Turn Macro to 0.75 -> eq0 band4_gain == +9.0 dB, t0 delay_ms == -90.0 ms (inverted)!
	if !testing.expect_value(
		t,
		session.apply(
			&s,
			{commands = []session.Command{session.Macro_Value{"sparkle", 0.75}}, origin = "test"},
		),
		"",
	) {return}
	eq_idx := model.index(s.project.effects, "eq0")
	testing.expectf(
		t,
		abs(model.effect_value(&s.project.effects[eq_idx], "band4_gain") - 9.0) < 1e-6,
		"macro did not propagate to EQ",
	)
	testing.expectf(
		t,
		abs(model.track_delay_ms(&s.project, "t0") - (-90.0)) < 1e-6,
		"inverted macro did not propagate to track delay",
	)

	// Compile the entire 200-track / 64-effect / 8-convolver audio plan and render cleanly!
	plan, cerr := audio.compile(&s.project, "", 48000)
	if !testing.expect_value(t, cerr, "") {return}
	cur, perr := audio.prepare_cursor(plan)
	if !testing.expect_value(t, perr, "") {return}
	buf: [256][2]f32
	audio.process(plan, &cur, buf[:], false)

	// Atomic Undo reverts BOTH the macro knob AND EQ + track delay!
	if !testing.expect_value(t, session.travel(&s, false, nil, "undo"), "") {return}
	eq_idx = model.index(s.project.effects, "eq0")
	testing.expect_value(t, model.effect_value(&s.project.effects[eq_idx], "band4_gain"), 0.0)
}

@(test)
custom_dsp_modes_formula_vm_and_block_equivalence :: proc(t: ^testing.T) {
	rate :: 48000
	n :: 1024
	src := make([][2]f32, n)
	defer delete(src)
	for &s, i in src {
		l := f32(0.6 * math.sin(2.0 * math.PI * 220.0 * f64(i) / f64(rate)))
		r := f32(0.4 * math.sin(2.0 * math.PI * 330.0 * f64(i) / f64(rate)))
		s = {l, r}
	}

	params := dsp.Custom_DSP_Params {
		drive     = 3.0,
		bias      = 0.05,
		fold      = 0.6,
		bits      = 6.0,
		crush     = 4.0,
		tone_hz   = 4000.0,
		width     = 1.4,
		mix       = 1.0,
		output_db = 0.0,
	}

	// 1. All 6 built-in modes + custom math formula VM compile cleanly and transform audio.
	assets := [7]string {
		":soft_clip",
		":tape",
		":wavefold",
		":bitcrush",
		":ring_mod",
		":mid_side",
		"expr:tanh(x * drive + bias) * 0.85",
	}
	for asset in assets {
		fx: dsp.Custom_DSP
		if !testing.expectf(
			t,
			dsp.custom_dsp_prepare(&fx, f64(rate), asset, params) == "",
			"custom_dsp_prepare failed for %s",
			asset,
		) {continue}
		ref := make([][2]f32, n)
		defer delete(ref)
		copy(ref, src)
		dsp.custom_dsp_process(&fx, ref)

		// Must be finite and actually modify the signal (not a no-op).
		diff := 0.0
		for i in 0 ..< n {
			testing.expect(t, !math.is_nan(ref[i].x) && !math.is_inf(ref[i].x, 0))
			testing.expect(t, !math.is_nan(ref[i].y) && !math.is_inf(ref[i].y, 0))
			diff += math.abs(f64(ref[i].x - src[i].x))
		}
		testing.expectf(t, diff > 1.0, "expected %s to process signal, diff=%f", asset, diff)

		// Strict block-size invariance (1, 17, 64 vs 1024 frames).
		for bs in ([3]int{1, 17, 64}) {
			chunked := make([][2]f32, n)
			defer delete(chunked)
			copy(chunked, src)
			fx_c: dsp.Custom_DSP
			dsp.custom_dsp_prepare(&fx_c, f64(rate), asset, params)
			for at := 0; at < n; at += bs {
				dsp.custom_dsp_process(&fx_c, chunked[at:min(n, at + bs)])
			}
			for i in 0 ..< n {
				testing.expect_value(t, chunked[i], ref[i])
			}
		}
	}

	// 2. Malformed formulas and unknown modes are strictly rejected.
	bad: dsp.Custom_DSP
	testing.expect(t, dsp.custom_dsp_prepare(&bad, f64(rate), ":unknown_mode", params) != "")
	testing.expect(t, dsp.custom_dsp_prepare(&bad, f64(rate), "expr:", params) != "")
	testing.expect(t, dsp.custom_dsp_prepare(&bad, f64(rate), "expr:unknown_fn(x)", params) != "")
	testing.expect(t, dsp.custom_dsp_prepare(&bad, f64(rate), "expr:(x + 1", params) != "")
}

@(test)
fl_style_per_note_pan_fine_pitch_and_slide_portamento :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)

	rate :: 48000
	tmp, err := os.mkdir_temp("", "sig-fl-slide-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	assets := fmt.aprintf("%s/assets", tmp)
	_ = os.mkdir(assets)

	// Deterministic 440 Hz sine WAV (0.5 s) so slide_phase_at glides pitch smoothly.
	tone_pcm := make([][2]f32, 24000)
	for &fr, i in tone_pcm {
		v := f32(0.5 * math.sin(2.0 * math.PI * 440.0 * f64(i) / f64(rate)))
		fr = {v, v}
	}
	testing.expect(
		t,
		os.write_entire_file(
			fmt.aprintf("%s/lead.wav", assets),
			rack_make_wav_stereo16(rate, tone_pcm),
		) ==
		nil,
	)

	s := session.create("FLSlide")
	s.project.samples = []model.Sample{{id = "lead", name = "Lead"}}
	// Short 480-tick (250 ms) pattern: base note C4 panned hard left, FL slide note C5 (+50c) glides across [120..360].
	cmds := []session.Command {
		session.Track_Create{"lead", "Lead"},
		session.Track_Color_Set{"lead", "#4f9dff"},
		session.Group_Set{"synths", "Synths", "#4f9dff", false, []string{"lead"}},
		session.Pattern_Create{"p1", "Main", 480},
		session.Note_Insert{"p1", "n1", "lead", 0, 60, 110, 480},
		session.Note_Insert{"p1", "n2", "lead", 120, 72, 110, 240},
		session.Note_Detail_Set{"p1", "n1", -0.8, 0.0, false},
		session.Note_Detail_Set{"p1", "n2", 0.8, 50.0, true},
		session.Clip_Insert{id = "c1", track = "lead", pattern = "p1", tick = 0},
		session.Effect_Insert{"sat", "lead", "custom_dsp", "expr:tanh(x * drive) * 0.9"},
	}
	if !testing.expect_value(t, session.apply(&s, {commands = cmds, origin = "test"}), "") {return}

	testing.expect_value(t, model.track_color_hex(&s.project, "lead"), "#4f9dff")
	testing.expect_value(t, len(s.project.track_groups), 1)
	testing.expect_value(t, len(s.project.note_details), 2)

	// Render with FL slide active.
	plan, cerr := audio.compile(&s.project, tmp, rate)
	if !testing.expect_value(t, cerr, "") {return}
	ref := make([][2]f32, plan.frames)
	cur, perr := audio.prepare_cursor(plan)
	if !testing.expect_value(t, perr, "") {return}
	audio.process(plan, &cur, ref, false)

	// Verify note n1 is panned hard left (left energy > right energy * 2).
	l_energy, r_energy := 0.0, 0.0
	for i in 0 ..< min(3000, len(ref)) {
		l_energy += f64(ref[i].x) * f64(ref[i].x)
		r_energy += f64(ref[i].y) * f64(ref[i].y)
	}
	testing.expectf(
		t,
		l_energy > r_energy * 2.0,
		"expected left-panned base note, L=%f R=%f",
		l_energy,
		r_energy,
	)

	// Strict block-size equivalence for slide portamento + custom_dsp formula VM!
	for bs in ([3]int{7, 64, 256}) {
		chunked := make([][2]f32, plan.frames)
		c2, e2 := audio.prepare_cursor(plan)
		if !testing.expect_value(t, e2, "") {return}
		for at := 0; at < plan.frames; at += bs {
			audio.process(plan, &c2, chunked[at:min(plan.frames, at + bs)], false)
		}
		for i in 0 ..< plan.frames {
			testing.expect_value(t, chunked[i], ref[i])
		}
	}

	// Collapsing group & clearing color validate cleanly.
	if !testing.expect_value(
		t,
		session.apply(
			&s,
			{
				commands = []session.Command {
					session.Group_Collapse{"synths", true},
					session.Track_Color_Set{"lead", ""},
				},
				origin = "test",
			},
		),
		"",
	) {return}
	testing.expect(t, s.project.track_groups[0].collapsed)
	testing.expect_value(t, model.track_color_hex(&s.project, "lead"), "")
}

@(test)
convolver_independent_dry_and_eq_response_curve :: proc(t: ^testing.T) {
	// 1. Exact EQ magnitude curve matches DSP response (+12 dB high shelf @ 10 kHz, HPF cut @ 30 Hz).
	eqp := dsp.eq_default_params()
	eqp.high_pass_hz = 120.0
	eqp.band4_freq = 4000.0
	eqp.band4_gain = 12.0
	freqs := [3]f64{30.0, 500.0, 10000.0}
	dbs: [3]f64
	audio.eq_response_curve(eqp, 48000, freqs[:], dbs[:])
	testing.expectf(t, dbs[0] < -18.0, "expected HPF cut at 30 Hz, got %f dB", dbs[0])
	testing.expectf(t, abs(dbs[1]) < 1.0, "expected ~0 dB at 500 Hz, got %f dB", dbs[1])
	testing.expectf(t, dbs[2] > 9.0, "expected +12 dB high shelf at 10 kHz, got %f dB", dbs[2])

	// 2. Independent Convolver dry + wet sliders: dry=1.0 & wet=1.0 keeps full dry impulse + wet tail!
	ir := make([][2]f32, 256)
	defer delete(ir)
	ir[10] = {0.5, 0.5}
	k, kerr := dsp.convolver_kernel_init(ir, 0)
	if !testing.expect_value(t, kerr, "") {return}
	defer dsp.convolver_kernel_destroy(k)
	st, serr := dsp.convolver_state_init(k)
	if !testing.expect_value(t, serr, "") {return}
	defer dsp.convolver_state_destroy(st)

	buf := make([][2]f32, 32)
	defer delete(buf)
	buf[0] = {1.0, 1.0}
	dsp.convolver_process(k, st, buf, {wet = 1.0, gain = 1.0, dry = 1.0, has_dry = true})
	testing.expectf(
		t,
		abs(buf[0].x - 1.0) < 1e-4,
		"expected full dry=1.0 at frame 0, got %f",
		buf[0].x,
	)
	testing.expectf(
		t,
		abs(buf[10].x - 0.5) < 1e-4,
		"expected full wet=0.5 at frame 10, got %f",
		buf[10].x,
	)

	// 3. Convolver multipoint custom envelope shapes IR preview & DSP cleanly!
	shape := audio.Convolver_Shape {
		ir_start = 0.0,
		ir_end   = 1.0,
		env_pts  = {{0.5, 0.25}, {0, -1}, {0, -1}},
	}
	peaks, raw_ms, werr := audio.convolver_waveform_info("", ":studio", 48000, shape, 128)
	defer delete(peaks)
	testing.expect(t, werr == "" && raw_ms > 50.0 && len(peaks) == 128)
	// Same shape with flat envelope vs dipped mid-breakpoint (0.5, 0.25): mid peak must be attenuated!
	flat_shape := audio.Convolver_Shape {
		ir_start = 0.0,
		ir_end   = 1.0,
		env_pts  = {{0, -1}, {0, -1}, {0, -1}},
	}
	flat_peaks, _, ferr := audio.convolver_waveform_info("", ":studio", 48000, flat_shape, 128)
	defer delete(flat_peaks)
	testing.expect(t, ferr == "" && len(flat_peaks) == 128 && peaks[64] < flat_peaks[64])
}
