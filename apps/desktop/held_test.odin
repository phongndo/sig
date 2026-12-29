package main

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import s "vendor:sdl3"

@(private = "file")
block_peak :: proc(buf: [][2]f32) -> f32 {
	peak: f32
	for frame in buf {
		peak = max(peak, abs(frame.x), abs(frame.y))
	}
	return peak
}

@(private = "file")
active_voice_count :: proc(player: ^Key_Player) -> int {
	n := 0
	for &v in player.voices {
		if sync.atomic_load(&v.active) {n += 1}
	}
	return n
}

@(private)
init_held_editor :: proc(
	t: ^testing.T,
	e: ^Editor,
	dir: string,
	loop_start := 0,
	loop_end := 0,
) -> bool {
	root := fmt.aprintf("%s/Held.sigproj", dir)
	manifest := fmt.aprintf("%s/project.json", root)
	wav_path := fmt.aprintf("%s/tone.wav", dir)
	defer delete(wav_path)
	data := audio.fixture()
	defer delete(data)
	if !testing.expect(t, os.write_entire_file(wav_path, data) == nil) {
		delete(root)
		delete(manifest)
		return false
	}
	e^ = Editor {
		root       = root,
		manifest   = manifest,
		owned_root = true,
		device     = true,
		octave     = 4,
		take_size  = 1,
	}
	if !testing.expect(t, request(e, "new", `{"name":"Held"}`) && refresh(e, true)) {
		close_editor(e)
		return false
	}
	dispatch(e, {op = .First})
	drop(e, wav_path)
	if !testing.expect(t, len(e.current.project.samples) == 1) {
		close_editor(e)
		return false
	}
	if loop_start != 0 || loop_end != 0 {
		id := e.current.project.samples[0].id
		edit(e, encode(struct {
				op, sample:           string,
				loop_start, loop_end: int,
			}{"sample.loop", id, loop_start, loop_end}))
		if !testing.expect(
			t,
			!e.error &&
			e.current.project.samples[0].loop_start == loop_start &&
			e.current.project.samples[0].loop_end == loop_end,
			string(e.hint[:e.hint_size]),
		) {
			close_editor(e)
			return false
		}
	}
	return true
}

@(test)
held_voice_loop_release_and_bank_key :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-held-voice-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)

	e: Editor
	if !init_held_editor(t, &e, dir, 128, 1024) {return}
	defer close_editor(&e)

	e.typing = true
	e.hold = true
	play_typing(&e, s.K_Z, 60)
	testing.expect_value(t, active_voice_count(&e.rt.keys), 1)

	// Fixture is 2400 frames; looped gated voice sustains far past 2400 frames.
	buf: [512][2]f32
	for _ in 0 ..< 20 {
		buf = {}
		testing.expect(t, mix_keys(&e.rt.keys, buf[:]))
	}
	testing.expect(t, block_peak(buf[:]) > 0.01)
	testing.expect_value(t, active_voice_count(&e.rt.keys), 1)

	// Releasing triggers a 5 ms (240 frame) taper that spans two 128-frame blocks cleanly.
	end_typing_note(&e, s.K_Z)
	small: [128][2]f32
	testing.expect(t, mix_keys(&e.rt.keys, small[:]))
	testing.expect(t, block_peak(small[:]) > 0.001)
	testing.expect_value(t, active_voice_count(&e.rt.keys), 1)
	small = {}
	testing.expect(t, mix_keys(&e.rt.keys, small[:]))
	testing.expect_value(t, active_voice_count(&e.rt.keys), 0)
	small = {}
	testing.expect(t, !mix_keys(&e.rt.keys, small[:]))
	testing.expect(t, block_peak(small[:]) == 0)

	// Press and release before the first audio callback still retires without sticking.
	play_typing(&e, s.K_Z, 60)
	end_typing_note(&e, s.K_Z)
	buf = {}
	testing.expect(t, mix_keys(&e.rt.keys, buf[:]))
	testing.expect_value(t, active_voice_count(&e.rt.keys), 0)

	// With e.hold disabled, the same looped sample reuses the bank and finishes as a one-shot.
	e.hold = false
	play_typing(&e, s.K_Z, 60)
	testing.expect_value(t, active_voice_count(&e.rt.keys), 1)
	loaded_banks := 0
	for &b in e.rt.keys.banks {
		if b.keys != nil {loaded_banks += 1}
	}
	testing.expect_value(t, loaded_banks, 1)
	for _ in 0 ..< 6 {
		buf = {}
		mix_keys(&e.rt.keys, buf[:])
	}
	testing.expect_value(t, active_voice_count(&e.rt.keys), 0)

	// Bank key includes actual (loop_start, loop_end): changing loop bounds loads a fresh bank.
	id := e.current.project.samples[0].id
	edit(&e, encode(struct {
			op, sample:           string,
			loop_start, loop_end: int,
		}{"sample.loop", id, 0, 0}))
	testing.expect(t, !e.error && e.current.project.samples[0].loop_end == 0)

	e.hold = true
	play_typing(&e, s.K_Z, 60)
	testing.expect_value(t, active_voice_count(&e.rt.keys), 1)
	loaded_banks = 0
	for &b in e.rt.keys.banks {
		if b.keys != nil {loaded_banks += 1}
	}
	testing.expect_value(t, loaded_banks, 2)

	// Releasing a non-looped gated voice early cuts it well before its 2400-frame natural end.
	buf = {}
	testing.expect(t, mix_keys(&e.rt.keys, buf[:]))
	end_typing_note(&e, s.K_Z)
	buf = {}
	testing.expect(t, mix_keys(&e.rt.keys, buf[:]))
	testing.expect_value(t, active_voice_count(&e.rt.keys), 0)
}

@(test)
held_stale_slot_ownership_and_duplicated_pitches :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-held-owner-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)

	e: Editor
	if !init_held_editor(t, &e, dir, 128, 1024) {return}
	defer close_editor(&e)

	id := e.current.project.samples[0].id
	buf: [512][2]f32

	// Trigger non-looped voice A into slot 0 and let it retire naturally.
	handle_a, err_a := trigger_key(&e.rt.keys, e.root, id, 60, 0, 0, true)
	testing.expect(t, err_a == "" && handle_a.slot == 0 && handle_a.token > 0)
	for _ in 0 ..< 6 {
		buf = {}
		mix_keys(&e.rt.keys, buf[:])
	}
	testing.expect_value(t, active_voice_count(&e.rt.keys), 0)

	// Trigger looped voice B: recycles slot 0 with a new ownership token.
	handle_b, err_b := trigger_key(&e.rt.keys, e.root, id, 64, 128, 1024, true)
	testing.expect(
		t,
		err_b == "" && handle_b.slot == handle_a.slot && handle_b.token != handle_a.token,
	)

	// Delayed release of stale handle_a must never kill recycled voice B.
	testing.expect(t, !release_voice_handle(&e.rt.keys, handle_a))
	for _ in 0 ..< 10 {
		buf = {}
		testing.expect(t, mix_keys(&e.rt.keys, buf[:]))
	}
	testing.expect(t, block_peak(buf[:]) > 0.01)
	testing.expect_value(t, active_voice_count(&e.rt.keys), 1)

	// Releasing handle_b kills voice B cleanly; duplicate release is a safe no-op.
	testing.expect(t, release_voice_handle(&e.rt.keys, handle_b))
	buf = {}
	mix_keys(&e.rt.keys, buf[:])
	testing.expect_value(t, active_voice_count(&e.rt.keys), 0)
	testing.expect(t, !release_voice_handle(&e.rt.keys, handle_b))

	// Duplicated keyboard pitches: ',' and 'Q' both map to MIDI 72 at octave 4.
	e.typing = true
	e.hold = true
	p_comma, ok_comma := key_pitch(s.K_COMMA, e.octave)
	p_q, ok_q := key_pitch(s.K_Q, e.octave)
	testing.expect(t, ok_comma && ok_q && p_comma == 72 && p_q == 72)

	play_typing(&e, s.K_COMMA, p_comma)
	play_typing(&e, s.K_Q, p_q)
	testing.expect_value(t, active_voice_count(&e.rt.keys), 2)

	// Releasing ',' leaves 'Q' sustaining.
	end_typing_note(&e, s.K_COMMA)
	for _ in 0 ..< 6 {
		buf = {}
		testing.expect(t, mix_keys(&e.rt.keys, buf[:]))
	}
	testing.expect_value(t, active_voice_count(&e.rt.keys), 1)
	testing.expect(t, block_peak(buf[:]) > 0.01)

	// Shifting octave or toggling e.hold off while 'Q' is held still releases 'Q' cleanly.
	e.octave = 5
	e.hold = false
	end_typing_note(&e, s.K_Q)
	buf = {}
	mix_keys(&e.rt.keys, buf[:])
	testing.expect_value(t, active_voice_count(&e.rt.keys), 0)
}

@(test)
held_capture_playing_stopped_and_render :: proc(t: ^testing.T) {
	// Stopped take: exact duration math for staggered duplicated pitches, one-shots,
	// ultra-fast tap clamping to >= 1 tick, and pattern extent expansion/clamping.
	stopped: Take
	tempo :: 120_000
	remember_held(&stopped, s.K_COMMA, "tone", 72, 0, tempo, false, 1_000_000_000)
	remember_held(&stopped, s.K_Q, "tone", 72, 0, tempo, false, 1_250_000_000) // +480 ticks
	testing.expect(t, release_held_hit(&stopped, s.K_COMMA, 0, tempo, false, 1_500_000_000)) // dur 960
	testing.expect(t, release_held_hit(&stopped, s.K_Q, 0, tempo, false, 2_000_000_000)) // dur 1440
	remember(&stopped, "tone", 60, 0, tempo, false, 2_000_000_000) // one-shot at 1920
	// Ultra-fast 0 ns gated tap clamps to 1 tick so it stays gated rather than one-shot.
	remember_held(&stopped, s.K_Z, "tone", 64, 0, tempo, false, 2_000_000_000)
	testing.expect(t, release_held_hit(&stopped, s.K_Z, 0, tempo, false, 2_000_000_000))

	proj := model.Project {
		tempo_milli = tempo,
		samples     = []model.Sample{{id = "tone", name = "tone.wav"}},
	}
	batch, count, berr := take_batch(&stopped, &proj, 1, 2)
	testing.expect(t, berr == "" && count == 4, berr)
	testing.expect(t, strings.contains(batch, `"tick":0,"key":72,"velocity":100,"duration":960`))
	testing.expect(
		t,
		strings.contains(batch, `"tick":480,"key":72,"velocity":100,"duration":1440`),
	)
	testing.expect(t, strings.contains(batch, `"tick":1920,"key":60,"velocity":100}`))
	testing.expect(t, strings.contains(batch, `"tick":1920,"key":64,"velocity":100,"duration":1`))

	// Long held note expands pattern extent up to bars, and clamps when exceeding bars.
	long_take: Take
	// 1.5 bars = 5760 ticks = 3.0 seconds at 120 BPM.
	remember_held(&long_take, s.K_Z, "tone", 60, 0, tempo, false, 1_000_000_000)
	testing.expect(t, release_held_hit(&long_take, s.K_Z, 0, tempo, false, 4_000_000_000))
	batch_2bar, count_2bar, err_2bar := take_batch(&long_take, &proj, 1, 2)
	testing.expect(t, err_2bar == "" && count_2bar == 1, err_2bar)
	testing.expect(t, strings.contains(batch_2bar, `"bars":2`))
	testing.expect(t, strings.contains(batch_2bar, `"duration":5760`))

	batch_1bar, count_1bar, err_1bar := take_batch(&long_take, &proj, 1, 1)
	testing.expect(t, err_1bar == "" && count_1bar == 1, err_1bar)
	testing.expect(t, strings.contains(batch_1bar, `"bars":1`))
	testing.expect(t, strings.contains(batch_1bar, `"duration":3840`))

	// End-to-end playing take: capture duration, commit atomically, render gated audio, undo/redo.
	dir, derr := os.mkdir_temp("", "sig-held-render-*", context.allocator)
	if !testing.expect(t, derr == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)

	e: Editor
	if !init_held_editor(t, &e, dir, 128, 1024) {return}
	defer close_editor(&e)

	e.typing = true
	e.hold = true
	dispatch(&e, {op = .Play})
	testing.expect(t, transport_running(&e.rt))

	// Press at frame 0 (tick 0), advance transport by 24000 frames (0.5 s = 960 ticks at 120 BPM).
	play_typing(&e, s.K_Z, 60)
	buf: [512][2]f32
	for frames := 0; frames < 24000; {
		n := min(len(buf), 24000 - frames)
		process(&e.rt, buf[:n])
		frames += n
	}
	testing.expect_value(t, sync.atomic_load(&e.rt.frame), 24000)
	end_typing_note(&e, s.K_Z)
	// Drain release taper.
	process(&e.rt, buf[:])
	testing.expect_value(t, active_voice_count(&e.rt.keys), 0)

	rev_before := e.current.revision
	tracks_before := len(e.current.project.tracks)
	keep_take(&e)
	if !testing.expect(
		t,
		!e.error && e.current.revision == rev_before + 1 && e.take.count == 0,
		string(e.hint[:e.hint_size]),
	) {return}
	if !testing.expect(t, len(e.grid.pattern.notes) == 1) {return}
	note := e.grid.pattern.notes[0]
	testing.expect_value(t, note.tick, 0)
	testing.expect_value(t, note.key, 60)
	testing.expect_value(t, note.duration, 960)

	// Render the committed plan offline: looped note must sustain past 2400 frames and stop at 24000.
	plan := e.current.plan
	if !testing.expect(t, plan != nil) {return}
	cursor: audio.Cursor
	render_buf: [512][2]f32
	audio.seek(plan, &cursor, 12000) // midpoint of 24000-frame gate, well past 2400-frame WAV
	audio.process(plan, &cursor, render_buf[:], false)
	testing.expect(t, block_peak(render_buf[:]) > 0.01)

	audio.seek(plan, &cursor, 24000) // exact gate end
	audio.process(plan, &cursor, render_buf[:], false)
	testing.expect(t, block_peak(render_buf[:]) == 0)

	// Commit is atomic and reversible via Undo/Redo.
	dispatch(&e, {op = .Undo})
	testing.expect_value(t, len(e.current.project.tracks), tracks_before)
	dispatch(&e, {op = .Redo})
	testing.expect_value(t, len(e.current.project.tracks), tracks_before + 1)
	select_clip(&e, len(e.current.project.clips) - 1)
	testing.expect_value(t, e.grid.pattern.notes[0].duration, 960)
}

@(test)
held_dropped_gate_events_resets_and_changes :: proc(t: ^testing.T) {
	dir, derr := os.mkdir_temp("", "sig-held-drop-*", context.allocator)
	if !testing.expect(t, derr == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)

	e: Editor
	if !init_held_editor(t, &e, dir, 128, 1024) {return}
	defer close_editor(&e)

	buf: [512][2]f32
	e.typing = true
	e.hold = true

	// 1. Focus loss / typing off / stop via end_typing releases all held voices and closes hits.
	play_typing(&e, s.K_Z, 60)
	play_typing(&e, s.K_C, 64)
	play_typing(&e, s.K_B, 67)
	testing.expect_value(t, active_voice_count(&e.rt.keys), 3)
	end_typing(&e)
	buf = {}
	mix_keys(&e.rt.keys, buf[:])
	testing.expect_value(t, active_voice_count(&e.rt.keys), 0)
	for i in 0 ..< e.take.count {
		testing.expect(t, e.take.notes[i].duration >= 1 && !e.take.notes[i].gated)
	}

	// Spurious / duplicate / unmapped key-ups are clean no-ops.
	end_typing_note(&e, s.K_Z)
	end_typing_note(&e, s.K_SPACE)
	testing.expect_value(t, active_voice_count(&e.rt.keys), 0)

	// 2. Dropped key-up followed by re-pressing the same key releases prior voice and closes prior hit.
	e.take = {}
	play_typing(&e, s.K_Z, 60)
	testing.expect_value(t, active_voice_count(&e.rt.keys), 1)
	play_typing(&e, s.K_Z, 60)
	testing.expect_value(t, e.take.count, 2)
	testing.expect(t, e.take.notes[0].duration >= 1 && !e.take.notes[0].gated)
	// First voice retires in the next block while second voice keeps sustaining.
	buf = {}
	mix_keys(&e.rt.keys, buf[:])
	testing.expect_value(t, active_voice_count(&e.rt.keys), 1)
	end_typing_note(&e, s.K_Z)
	buf = {}
	mix_keys(&e.rt.keys, buf[:])
	testing.expect_value(t, active_voice_count(&e.rt.keys), 0)

	// 3. Dropped key-up when keep_take is called while a key is still held:
	// commits valid positive duration, clears e.take, and keeps live audio voice tracked until key-up.
	e.take = {}
	play_typing(&e, s.K_Z, 60)
	testing.expect_value(t, active_voice_count(&e.rt.keys), 1)
	rev := e.current.revision
	keep_take(&e)
	testing.expect(t, !e.error && e.current.revision == rev + 1 && e.take.count == 0)
	testing.expect(t, len(e.grid.pattern.notes) == 1 && e.grid.pattern.notes[0].duration >= 1)
	// Voice is still sustaining until physical key-up arrives.
	for _ in 0 ..< 8 {
		buf = {}
		testing.expect(t, mix_keys(&e.rt.keys, buf[:]))
	}
	testing.expect_value(t, active_voice_count(&e.rt.keys), 1)
	end_typing_note(&e, s.K_Z)
	buf = {}
	mix_keys(&e.rt.keys, buf[:])
	testing.expect_value(t, active_voice_count(&e.rt.keys), 0)

	// 4. forget_keys during active looped hold releases gated voices so banks are not pinned.
	play_typing(&e, s.K_Z, 60)
	testing.expect_value(t, active_voice_count(&e.rt.keys), 1)
	forget_keys(&e.rt.keys)
	buf = {}
	mix_keys(&e.rt.keys, buf[:])
	testing.expect_value(t, active_voice_count(&e.rt.keys), 0)

	// 5. Direct take_batch on an unclosed gated hit (dropped gate event) stays valid (omits duration).
	proj := model.Project {
		tempo_milli = 120_000,
		samples     = []model.Sample{{id = "tone", name = "tone.wav"}},
	}
	unclosed: Take
	remember_held(&unclosed, s.K_Z, "tone", 60, 0, 120_000, true, 1_000_000_000)
	ubatch, ucount, uerr := take_batch(&unclosed, &proj, 1, 1)
	testing.expect(t, uerr == "" && ucount == 1 && !strings.contains(ubatch, `"duration"`))

	// 6. Transport stop rewind (tick < h.tick), loop wrap, and tempo change while holding.
	wrap_take: Take
	remember_held(&wrap_take, s.K_Z, "tone", 60, 2000, 120_000, true, 1_000_000_000)
	// Stop rewound frame/tick to 0 after 0.5 s -> wall-clock fallback captures 960 ticks.
	testing.expect(t, release_held_hit(&wrap_take, s.K_Z, 0, 120_000, false, 1_500_000_000))
	testing.expect_value(t, wrap_take.notes[0].duration, 960)

	// Loop wrapped from tick 3500 to tick 200 after 0.25 s -> wall-clock fallback captures 480 ticks.
	remember_held(&wrap_take, s.K_C, "tone", 64, 3500, 120_000, true, 2_000_000_000)
	testing.expect(t, release_held_hit(&wrap_take, s.K_C, 200, 120_000, true, 2_250_000_000))
	testing.expect_value(t, wrap_take.notes[1].duration, 480)

	// Tempo changed mid-hold -> wall-clock fallback uses take's original tempo; take_batch rejects mismatch.
	remember_held(&wrap_take, s.K_B, "tone", 67, 3600, 120_000, true, 3_000_000_000)
	testing.expect(t, release_held_hit(&wrap_take, s.K_B, 4000, 140_000, true, 3_500_000_000))
	testing.expect_value(t, wrap_take.notes[2].duration, 960)
	_, _, terr := take_batch(
		&wrap_take,
		&model.Project{tempo_milli = 140_000, samples = proj.samples},
		1,
		2,
	)
	testing.expect(t, terr != "")

	// 7. Ring-buffer eviction (>256 notes while first key still held) never corrupts newer note.
	ring: Take
	remember_held(&ring, s.K_Z, "tone", 60, 0, 120_000, true, 1_000_000_000)
	for i in 1 ..= 260 {
		remember(&ring, "tone", 62, i * 10, 120_000, true, 1_000_000_000)
	}
	// Slot 0 now holds hit #256 (one-shot at tick 2560, duration 0).
	testing.expect_value(t, ring.notes[0].tick, 2560)
	testing.expect(t, !release_held_hit(&ring, s.K_Z, 3000, 120_000, true, 2_000_000_000))
	testing.expect_value(t, ring.notes[0].duration, 0)
}
