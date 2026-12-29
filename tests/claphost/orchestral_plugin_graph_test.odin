// Concrete proofs for Sig's orchestral & FL-drop-in third-party plug-in revamp:
// 1. Multi-instance persistent live VST3 + CLAP graph (instruments + effects + Master + PDC + missing fallback + 0 GUI handles)
// 2. 64-slot headless plug-in graph stress test (proves immunity to FL Studio's ~60-instance GUI crash)
// 3. Live audio while an open plug-in editor processes real-time blocks
// 4. Multi-articulation negative delay + keyswitch + automatic multi-channel MIDI CC fan-out
package claphost_tests

import "../../src/model"
import h "../../src/pluginhost"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(test)
multi_instance_live_vst3_and_clap_graph :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	clap_path, vst3_path: string
	{
		fh, ok := acquire_fixture(t, "clap")
		if !ok {return}
		clap_path = fmt.aprintf("%s", fh.path)
		release_fixture(&fh)
	}
	{
		fh, ok := acquire_fixture(t, "vst3")
		if !ok {return}
		vst3_path = fmt.aprintf("%s", fh.path)
		release_fixture(&fh)
	}

	tmp, merr := os.mkdir_temp("", "sig-graph-proof-*", context.allocator)
	if !testing.expect(t, merr == nil) {return}
	defer os.remove_all(tmp)

	// Build a multi-track project mixing simultaneous live CLAP + VST3 instruments,
	// live track effects, a live Master effect, a bypassed slot, and a missing plug-in slot.
	p := model.Project {
		name         = "Orchestral Graph",
		tempo_milli  = 120_000,
		meter        = {5, 8},
		tracks       = {
			{id = "strings", name = "Strings (CLAP)", gain_db = -3.0, pan = -0.25},
			{id = "brass", name = "Brass (VST3)", gain_db = -3.0, pan = 0.25},
		},
		samples      = {
			{id = "vln_midi", name = "Violins MIDI", kind = model.SOUND_MIDI},
			{id = "hrn_midi", name = "Horns MIDI", kind = model.SOUND_MIDI},
		},
		patterns     = {
			{
				id = "p_str",
				name = "Strings Part",
				length = 960,
				notes = {
					{
						id = "n1",
						sample = "vln_midi",
						tick = 0,
						key = 60,
						velocity = 120,
						duration = 480,
					},
				},
			},
			{
				id = "p_brs",
				name = "Brass Part",
				length = 960,
				notes = {
					{
						id = "n2",
						sample = "hrn_midi",
						tick = 240,
						key = 67,
						velocity = 110,
						duration = 480,
					},
				},
			},
		},
		clips        = {
			{id = "c1", track = "strings", pattern = "p_str", tick = 0},
			{id = "c2", track = "brass", pattern = "p_brs", tick = 0},
		},
		plugin_slots = {
			{
				id = "clap_inst",
				track = "strings",
				name = "CLAP Synth",
				role = "instrument",
				format = "clap",
				module_path = clap_path,
				class_id = "dev.sig.test.tone",
				parameters = {{name = "10", value = 0.5}},
			},
			{
				id = "clap_fx",
				track = "strings",
				name = "CLAP Gain",
				role = "effect",
				format = "clap",
				module_path = clap_path,
				class_id = "dev.sig.test.gain",
				parameters = {{name = "1", value = 0.8}},
			},
			{
				id = "vst3_inst",
				track = "brass",
				name = "VST3 Synth",
				role = "instrument",
				format = "vst3",
				module_path = vst3_path,
				class_id = "BA43010274724D0EA6ED32719D412F71",
				parameters = {{name = "10", value = 0.5}},
			},
			{
				id = "master_clap",
				track = "",
				name = "Master CLAP Gain",
				role = "effect",
				format = "clap",
				module_path = clap_path,
				class_id = "dev.sig.test.gain",
				parameters = {{name = "1", value = 0.9}},
			},
			{
				id = "bypassed_slot",
				track = "brass",
				name = "Bypassed FX",
				role = "effect",
				format = "clap",
				module_path = clap_path,
				class_id = "dev.sig.test.gain",
				bypassed = true,
			},
			{
				id = "missing_slot",
				track = "strings",
				name = "Missing Third-Party Plugin",
				role = "effect",
				format = "vst3",
				module_path = "/nonexistent/MissingSynth.vst3",
				class_id = "00000000000000000000000000000000",
			},
		},
		macros       = {
			{
				id = "air",
				name = "Gain Macro",
				track = "strings",
				value = 0.5,
				targets = {
					{
						kind = "plugin.param",
						track = "strings",
						target = "clap_fx",
						param = "1",
						min = 0.2,
						max = 1.0,
						curve = "linear",
					},
				},
			},
		},
	}
	if !testing.expect_value(t, model.validate(&p), "") {return}

	// Verify open_graph + macro live update + headless guarantee (0 GUI handles).
	{
		g, gerr := h.open_graph(&p, tmp, 48000, 128)
		if !testing.expect_value(t, gerr, "") {return}
		defer h.close_graph(g)
		testing.expect_value(t, g.gui_handles, 0)
		testing.expect_value(t, h.graph_apply_macro(g, &p, "air", 0.75), 1)
	}

	// Render entire multi-plugin graph to WAV and inspect report.
	out_wav := fmt.aprintf("%s/graph.wav", tmp)
	pcm, report, rerr := h.render_graph(&p, tmp, 48000, out_wav, 128)
	if !testing.expect_value(t, rerr, "") {return}
	defer delete(pcm)

	testing.expect_value(t, report.ok, true)
	testing.expect_value(t, report.active_slots, 4)
	testing.expect_value(t, report.bypassed_slots, 1)
	testing.expect_value(t, report.missing_slots, 1)
	testing.expect_value(t, report.gui_handles, 0)
	testing.expect(
		t,
		report.peak > 0.05 && report.peak <= 1.0,
		"expected audible stereo mix from CLAP + VST3 graph",
	)
	testing.expect(t, os.exists(out_wav), "expected WAV file written")
}

@(test)
headless_64_plugin_slots_zero_gui_handles :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	clap_path, vst3_path: string
	{
		fh, ok := acquire_fixture(t, "clap")
		if !ok {return}
		clap_path = fmt.aprintf("%s", fh.path)
		release_fixture(&fh)
	}
	{
		fh, ok := acquire_fixture(t, "vst3")
		if !ok {return}
		vst3_path = fmt.aprintf("%s", fh.path)
		release_fixture(&fh)
	}

	// Prove Sig hosts 64 simultaneous live CLAP + VST3 instances across 32 tracks
	// with ZERO native GUI handles allocated (immune to FL Studio's ~60-instance GUI crash).
	// (63 live CLAP instances + 1 live VST3 instance = 64 active plug-in instances;
	//  the synthetic VST3 test fixture uses singleton globals, while real VST3s are multi-instance.)
	N_TRACKS :: 32
	tracks := make([]model.Track, N_TRACKS)
	slots := make([]model.Plugin_Slot, N_TRACKS * 2)
	for i in 0 ..< N_TRACKS {
		tid := fmt.aprintf("t%d", i)
		tracks[i] = {
			id   = tid,
			name = fmt.aprintf("Section %d", i + 1),
		}
		use_vst3 := (i == 0)
		slots[2 * i] = {
			id          = fmt.aprintf("inst_%d", i),
			track       = tid,
			name        = "Synth",
			role        = "instrument",
			format      = "vst3" if use_vst3 else "clap",
			module_path = vst3_path if use_vst3 else clap_path,
			class_id    = "BA43010274724D0EA6ED32719D412F71" if use_vst3 else "dev.sig.test.tone",
		}
		slots[2 * i + 1] = {
			id          = fmt.aprintf("fx_%d", i),
			track       = tid,
			name        = "Gain",
			role        = "effect",
			format      = "clap",
			module_path = clap_path,
			class_id    = "dev.sig.test.gain",
		}
	}
	p := model.Project {
		name         = "64-Plugin Orchestral Template",
		tempo_milli  = 120_000,
		meter        = {4, 4},
		tracks       = tracks,
		plugin_slots = slots,
	}
	if !testing.expect_value(t, model.validate(&p), "") {return}

	g, err := h.open_graph(&p, "", 48000, 256)
	if !testing.expect_value(t, err, "") {return}
	defer h.close_graph(g)

	active := 0
	for gs in g.slots {
		if gs.status == .Active {active += 1}
	}
	testing.expect_value(t, active, 64)
	testing.expect_value(t, g.gui_handles, 0)
}

@(test)
articulation_negative_delay_keyswitch_and_cc_fanout_proof :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// Reproduce Alex Moukala's exact orchestral template challenge:
	// - Violins track with Legato (ch 1, keyswitch 24, -110 ms) & Spiccato (ch 9, keyswitch 26, -45 ms)
	// - Notes stay cleanly quantized on the grid (ticks 0 and 960)
	// - CC11 Expression event at tick 480 fans out automatically to BOTH ch 1 and ch 9
	// - Automatic bar-1 lead compensation prevents negative frame clipping
	p := model.Project {
		name          = "Orchestral Violins",
		tempo_milli   = 120_000, // 500 ms per beat (960 ticks) -> 24000 frames/beat at 48 kHz
		meter         = {4, 4},
		tracks        = {{id = "vln", name = "Violins 1", midi_channel = 1}},
		samples       = {{id = "vln_s", name = "Violins MIDI", kind = model.SOUND_MIDI}},
		articulations = {
			{
				track = "vln",
				id = "leg",
				name = "Legato",
				midi_channel = 1,
				keyswitch = 24,
				delay_ms = -110.0,
			},
			{
				track = "vln",
				id = "spic",
				name = "Spiccato",
				midi_channel = 9,
				keyswitch = 26,
				delay_ms = -45.0,
			},
		},
		cc_fanout     = {{track = "vln", cc = 1}, {track = "vln", cc = 11}},
		patterns      = {
			{
				id = "mel",
				name = "Melody",
				length = 1920,
				notes = {
					{
						id = "n1",
						sample = "vln_s",
						tick = 0,
						key = 67,
						velocity = 100,
						duration = 480,
						articulation = "leg",
					},
					{
						id = "n2",
						sample = "vln_s",
						tick = 960,
						key = 72,
						velocity = 110,
						duration = 240,
						articulation = "spic",
					},
				},
				expression = {
					{id = "expr1", kind = "cc:11", phase = "before", tick = 480, value = 104},
				},
			},
		},
		clips         = {{id = "c1", track = "vln", pattern = "mel", tick = 0}},
	}
	if !testing.expect_value(t, model.validate(&p), "") {return}

	s, err := h.plan_rehearsal(&p, "", "vln", "vln_s", 48000)
	if !testing.expect_value(t, err, "") {return}

	// Verify lead compensation: Legato (-110 ms = -5280 frames) shifts timeline by +5280 frames
	// so bar-1 beat-1 Legato note lands at frame 0 (never clipped!), while Spiccato (-45 ms = -2160 frames)
	// at beat 2 (frame 24000) lands at 24000 + 5280 - 2160 = 27120 frames (65 ms later relative to Legato!).
	leg_on_frame := -1
	spic_on_frame := -1
	ks_leg_seen := false
	ks_spic_seen := false
	cc11_ch0 := false
	cc11_ch8 := false
	for ev in s.score.events {
		testing.expect(
			t,
			ev.offset >= 0,
			"no event may have negative frame after lead compensation",
		)
		if ev.midi == 0 && ev.velocity > 0 {
			if ev.key == 24 && ev.channel == 0 {ks_leg_seen = true}
			if ev.key == 26 && ev.channel == 8 {ks_spic_seen = true}
			if ev.key == 67 && ev.channel == 0 {leg_on_frame = ev.offset}
			if ev.key == 72 && ev.channel == 8 {spic_on_frame = ev.offset}
		}
		if ev.midi != 0 &&
		   (ev.midi & 0xF0) == 0xB0 &&
		   ((ev.midi >> 8) & 0x7F) == 11 &&
		   ((ev.midi >> 16) & 0x7F) == 104 {
			ch := int(ev.midi & 0x0F)
			if ch == 0 {cc11_ch0 = true}
			if ch == 8 {cc11_ch8 = true}
		}
	}
	testing.expect(t, ks_leg_seen, "expected Legato keyswitch 24 on channel 1")
	testing.expect(t, ks_spic_seen, "expected Spiccato keyswitch 26 on channel 9")
	// Keyswitch fires at frame 0 (1 frame ahead of bar-1 beat-1 Legato note at frame 1).
	// Spiccato (-45 ms vs -110 ms = +65 ms = +3120 frames relative to beat 2 at 24000) lands at 27121!
	testing.expect_value(t, leg_on_frame, 1)
	testing.expect_value(t, spic_on_frame, 1 + 24000 + 5280 - 2160)
	testing.expect(
		t,
		cc11_ch0 && cc11_ch8,
		"expected CC11 fanned out automatically to BOTH ch 1 and ch 9",
	)
}

@(test)
live_audio_on_open_editor_instance :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	// Verify activate_live_editor + process_editor_audio produce real-time audio
	// without tearing down the editor handle on both CLAP and VST3.
	for kind in ([2]string{"clap", "vst3"}) {
		fh, ok := acquire_fixture(t, kind)
		if !ok {return}
		defer release_fixture(&fh)
		id := "dev.sig.test.gain" if kind == "clap" else "BA43010174724D0EA6ED32719D412F71"
		inst, err := h.open(kind, fh.path, id, live = false)
		if !testing.expect_value(t, err, "") {return}
		defer h.close(inst)

		ed := h.Editor {
			instance = inst,
			seed     = {{1, 0.5}},
			live_on  = false,
		}
		if !testing.expect_value(t, h.activate_live_editor(&ed, 48000, 128), "") {return}
		testing.expect_value(t, ed.live_on, true)

		in_l := make([]f32, 128)
		in_r := make([]f32, 128)
		out_l := make([]f32, 128)
		out_r := make([]f32, 128)
		for i in 0 ..< 128 {
			in_l[i] = 0.5
			in_r[i] = -0.5
		}
		perr := h.process_editor_audio(&ed, {in_l, in_r}, {out_l, out_r}, nil, 0, 120.0)
		testing.expect_value(t, perr, "")
		// Gain fixture has latency or immediate gain; run a few blocks to confirm live output.
		peak: f32 = 0
		for b in 0 ..< 8 {
			perr = h.process_editor_audio(
				&ed,
				{in_l, in_r},
				{out_l, out_r},
				nil,
				(b + 1) * 128,
				120.0,
			)
			testing.expect_value(t, perr, "")
			for s in out_l {if abs(s) > peak {peak = abs(s)}}
		}
		testing.expect(t, peak > 0.1, "expected live audio output while editor is active")
	}
}
