package audio_tests

import "../../src/audio"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(private = "file")
midi_msg :: proc(status, data1, data2: int) -> u32 {
	return u32(status & 0xFF) | (u32(data1 & 0xFF) << 8) | (u32(data2 & 0xFF) << 16)
}

@(private = "file")
midi_note_on :: proc(ch, key, vel: int) -> u32 {
	return midi_msg(0x90 | (ch & 0x0F), key, vel)
}

@(private = "file")
midi_note_off :: proc(ch, key: int, vel := 0) -> u32 {
	return midi_msg(0x80 | (ch & 0x0F), key, vel)
}

@(private = "file")
midi_cc :: proc(ch, cc, val: int) -> u32 {
	return midi_msg(0xB0 | (ch & 0x0F), cc, val)
}

@(private = "file")
ctrl_peak :: proc(buf: [][2]f32) -> f32 {
	p: f32
	for s in buf {
		p = max(p, abs(s.x), abs(s.y))
	}
	return p
}

@(private = "file")
make_controller_bundle :: proc(t: ^testing.T) -> (root: string, ok: bool) {
	dir, err := os.mkdir_temp("", "sig-ctrl-*", context.allocator)
	if !testing.expect(t, err == nil) {return "", false}
	assets := fmt.aprintf("%s/assets", dir)
	defer delete(assets)
	if !testing.expect(t, os.make_directory(assets) == nil) {
		os.remove_all(dir)
		delete(dir)
		return "", false
	}

	tone := audio.fixture()
	defer delete(tone)
	tone_path := fmt.aprintf("%s/tone.wav", assets)
	defer delete(tone_path)
	if !testing.expect(t, os.write_entire_file(tone_path, tone) == nil) {
		os.remove_all(dir)
		delete(dir)
		return "", false
	}

	kick, kerr := audio.percussion("kick")
	if !testing.expect(t, kerr == "") {
		os.remove_all(dir)
		delete(dir)
		return "", false
	}
	defer delete(kick)
	kick_path := fmt.aprintf("%s/kick.wav", assets)
	defer delete(kick_path)
	if !testing.expect(t, os.write_entire_file(kick_path, kick) == nil) {
		os.remove_all(dir)
		delete(dir)
		return "", false
	}

	return dir, true
}

@(private = "file")
drain_perf :: proc(c: ^audio.Controller, out: []audio.Performance) -> int {
	n := 0
	for n < len(out) {
		ev, ok := audio.next_performance(c)
		if !ok {break}
		out[n] = ev
		n += 1
	}
	return n
}

@(test)
controller_gain_arbitrary_blocks_and_capture :: proc(t: ^testing.T) {
	root, ok := make_controller_bundle(t)
	if !ok {return}
	defer {
		os.remove_all(root)
		delete(root)
	}

	RATE :: 48000
	c_mono, c_chunk: audio.Controller
	defer audio.destroy_controller(&c_mono)
	defer audio.destroy_controller(&c_chunk)

	// Zero-value controller before bind is silent and emits no capture.
	buf: [64][2]f32
	audio.controller_push(&c_mono, midi_note_on(0, 60, 100))
	testing.expect(t, !audio.controller_mix(&c_mono, buf[:], 0, false))
	testing.expect(t, ctrl_peak(buf[:]) == 0)
	_, has_ev := audio.next_performance(&c_mono)
	testing.expect(t, !has_ev)
	// Clearing an already-empty zero-value controller is a clean no-op.
	testing.expect_value(t, audio.bind_controller(&c_mono, root, "", RATE, 0, 0), "")

	// Bind looped tone on both controllers and verify exact gain = 0.3162 * vel / 127.
	testing.expect_value(t, audio.bind_controller(&c_mono, root, "tone", RATE, 128, 1024), "")
	testing.expect_value(t, audio.bind_controller(&c_chunk, root, "tone", RATE, 128, 1024), "")

	// Build direct Live_Voice reference for a 3-note chord at varied velocities.
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	ref_keys: ^audio.Keyboard
	{
		context.allocator = vm.arena_allocator(&arena)
		err: string
		ref_keys, err = audio.prepare_keyboard(root, "tone", RATE, 128, 1024)
		if !testing.expect(t, err == "" && ref_keys != nil, err) {return}
	}
	chord := [3][2]int{{60, 127}, {64, 96}, {67, 64}}
	ref_voices: [3]audio.Live_Voice
	for note, i in chord {
		ref_voices[i] = audio.trigger(
			ref_keys,
			note[0],
			audio.CONTROLLER_GAIN * f32(note[1]) / 127.0,
			true,
		)
		audio.controller_push(&c_mono, midi_note_on(0, note[0], note[1]))
		audio.controller_push(&c_chunk, midi_note_on(0, note[0], note[1]))
	}

	// Sampler banks never reserve queue space for the native pitch wheel.
	before_wheel := c_mono.event_write
	for _ in 0 ..< audio.CONTROLLER_EVENT_CAP {audio.controller_push(&c_mono, 0x7f7fe0)}
	testing.expect(t, c_mono.event_write == before_wheel)
	TOTAL :: 600
	mono_out, chunk_out, ref_out: [TOTAL][2]f32
	testing.expect(t, audio.controller_mix(&c_mono, mono_out[:], 1000, true))
	for &v in ref_voices {
		audio.play_voice(&v, ref_out[:])
	}
	for i in 0 ..< TOTAL {
		testing.expect(t, mono_out[i] == ref_out[i])
	}

	// Chunked arbitrary block sizes (including 0, 1, 7, 17, 63, 64, 65, 128, 255) match bit-for-bit.
	splits := [?]int{0, 1, 7, 17, 63, 64, 65, 128, 255}
	at := 0
	for n in splits {
		heard := audio.controller_mix(&c_chunk, chunk_out[at:at + n], 1000 + at, true)
		if n > 0 {testing.expect(t, heard)}
		at += n
	}
	testing.expect_value(t, at, TOTAL)
	for i in 0 ..< TOTAL {
		testing.expect(t, chunk_out[i] == mono_out[i])
	}

	// Verify capture records on c_mono (clock started at 64 from initial idle mix).
	events: [16]audio.Performance
	n_ev := drain_perf(&c_mono, events[:])
	testing.expect_value(t, n_ev, 3)
	for note, i in chord {
		ev := events[i]
		testing.expect_value(t, string(ev.sample[:ev.size]), "tone")
		testing.expect_value(t, ev.key, note[0])
		testing.expect_value(t, ev.channel, 0)
		testing.expect_value(t, ev.velocity, note[1])
		testing.expect_value(t, ev.frame, 1000)
		testing.expect_value(t, ev.clock, 64)
		testing.expect(t, ev.playing)
	}

	// Note-on with velocity == 0 acts as note-off; stopped playback advances clock while frame stays fixed.
	audio.controller_push(&c_mono, midi_note_on(0, 60, 0))
	audio.controller_push(&c_mono, midi_note_off(0, 64))
	audio.controller_push(&c_mono, midi_note_off(0, 67))
	tail: [512][2]f32
	testing.expect(t, audio.controller_mix(&c_mono, tail[:], 1600, false))
	// 5 ms taper = 240 frames at 48 kHz -> voices finish within 512 frames.
	tail = {}
	testing.expect(t, !audio.controller_mix(&c_mono, tail[:], 1600, false))
	testing.expect(t, ctrl_peak(tail[:]) == 0)

	n_ev = drain_perf(&c_mono, events[:])
	testing.expect_value(t, n_ev, 3)
	for note, i in chord {
		ev := events[i]
		testing.expect_value(t, ev.key, note[0])
		testing.expect_value(t, ev.velocity, 0)
		testing.expect_value(t, ev.frame, 1600)
		testing.expect_value(t, ev.clock, 64 + TOTAL)
		testing.expect(t, !ev.playing)
	}
}

@(test)
controller_polyphony_repeated_keys_and_cross_channel :: proc(t: ^testing.T) {
	root, ok := make_controller_bundle(t)
	if !ok {return}
	defer {
		os.remove_all(root)
		delete(root)
	}

	RATE :: 48000
	c: audio.Controller
	defer audio.destroy_controller(&c)
	testing.expect_value(t, audio.bind_controller(&c, root, "tone", RATE, 128, 1024), "")

	// 1. At least 16 simultaneous voices (test 20 simultaneous held keys).
	for i in 0 ..< 20 {
		audio.controller_push(&c, midi_note_on(0, 48 + i, 100))
	}
	buf: [512][2]f32
	for _ in 0 ..< 8 {
		buf = {}
		testing.expect(t, audio.controller_mix(&c, buf[:], 0, false))
	}
	testing.expect(t, ctrl_peak(buf[:]) > 0.1)

	events: [64]audio.Performance
	testing.expect_value(t, drain_perf(&c, events[:]), 20)

	// Release all 20 notes cleanly.
	for i in 0 ..< 20 {
		audio.controller_push(&c, midi_note_off(0, 48 + i))
	}
	buf = {}
	testing.expect(t, audio.controller_mix(&c, buf[:], 0, false)) // 240-frame taper finishes inside 512
	buf = {}
	testing.expect(t, !audio.controller_mix(&c, buf[:], 0, false))
	testing.expect_value(t, drain_perf(&c, events[:]), 20)

	// 2. Repeated key on same channel without NoteOff: old voice tapers & emits release; single NoteOff stops cleanly.
	audio.controller_push(&c, midi_note_on(2, 60, 80))
	buf = {}
	testing.expect(t, audio.controller_mix(&c, buf[:], 100, true))
	audio.controller_push(&c, midi_note_on(2, 60, 120))
	buf = {}
	testing.expect(t, audio.controller_mix(&c, buf[:], 612, true))
	audio.controller_push(&c, midi_note_off(2, 60))
	buf = {}
	testing.expect(t, audio.controller_mix(&c, buf[:], 1124, true))
	buf = {}
	testing.expect(t, !audio.controller_mix(&c, buf[:], 1636, true))
	testing.expect(t, ctrl_peak(buf[:]) == 0)

	n_ev := drain_perf(&c, events[:])
	testing.expect_value(t, n_ev, 4)
	testing.expect(t, events[0].key == 60 && events[0].velocity == 80)
	testing.expect(t, events[1].key == 60 && events[1].velocity == 0)
	testing.expect(t, events[2].key == 60 && events[2].velocity == 120)
	testing.expect(t, events[3].key == 60 && events[3].velocity == 0)

	// Repeated key while sustain pedal is held: old sustained voice releases & emits capture off,
	// new voice sustains cleanly until CC64 < 64 with well-nested On/Off pairs.
	audio.controller_push(&c, midi_cc(0, 64, 127))
	audio.controller_push(&c, midi_note_on(0, 60, 90))
	buf = {}
	audio.controller_mix(&c, buf[:], 0, false)
	audio.controller_push(&c, midi_note_off(0, 60)) // now sustained
	buf = {}
	audio.controller_mix(&c, buf[:], 0, false)
	audio.controller_push(&c, midi_note_on(0, 60, 115)) // re-strike same key under sustain
	buf = {}
	audio.controller_mix(&c, buf[:], 0, false)
	audio.controller_push(&c, midi_note_off(0, 60)) // sustained again
	buf = {}
	audio.controller_mix(&c, buf[:], 0, false)
	audio.controller_push(&c, midi_cc(0, 64, 0)) // lift pedal -> releases final voice
	buf = {}
	audio.controller_mix(&c, buf[:], 0, false)
	buf = {}
	testing.expect(t, !audio.controller_mix(&c, buf[:], 0, false))
	n_ev = drain_perf(&c, events[:])
	testing.expect_value(t, n_ev, 4)
	testing.expect(t, events[0].key == 60 && events[0].velocity == 90)
	testing.expect(t, events[1].key == 60 && events[1].velocity == 0)
	testing.expect(t, events[2].key == 60 && events[2].velocity == 115)
	testing.expect(t, events[3].key == 60 && events[3].velocity == 0)

	// 3. Cross-channel isolation for same pitch (ch 0 key 60 vs ch 1 key 60).
	audio.controller_push(&c, midi_note_on(0, 60, 100))
	audio.controller_push(&c, midi_note_on(1, 60, 100))
	buf = {}
	testing.expect(t, audio.controller_mix(&c, buf[:], 0, false))
	_ = drain_perf(&c, events[:])

	// Release only channel 0 -> channel 1 keeps sustaining indefinitely.
	audio.controller_push(&c, midi_note_off(0, 60))
	for _ in 0 ..< 10 {
		buf = {}
		testing.expect(t, audio.controller_mix(&c, buf[:], 0, false))
	}
	testing.expect(t, ctrl_peak(buf[:]) > 0.01)
	n_ev = drain_perf(&c, events[:])
	testing.expect_value(t, n_ev, 1)
	testing.expect(t, events[0].channel == 0 && events[0].key == 60 && events[0].velocity == 0)

	// CC123 on channel 0 does not kill channel 1; CC123 on channel 1 kills channel 1.
	audio.controller_push(&c, midi_cc(0, 123, 0))
	buf = {}
	testing.expect(t, audio.controller_mix(&c, buf[:], 0, false))
	testing.expect(t, ctrl_peak(buf[:]) > 0.01)

	audio.controller_push(&c, midi_cc(1, 123, 0))
	buf = {}
	testing.expect(t, audio.controller_mix(&c, buf[:], 0, false))
	buf = {}
	testing.expect(t, !audio.controller_mix(&c, buf[:], 0, false))
	n_ev = drain_perf(&c, events[:])
	testing.expect_value(t, n_ev, 1)
	testing.expect(t, events[0].channel == 1 && events[0].key == 60 && events[0].velocity == 0)
}

@(test)
controller_sustain_cc_and_panic :: proc(t: ^testing.T) {
	root, ok := make_controller_bundle(t)
	if !ok {return}
	defer {
		os.remove_all(root)
		delete(root)
	}

	RATE :: 48000
	c: audio.Controller
	defer audio.destroy_controller(&c)
	testing.expect_value(t, audio.bind_controller(&c, root, "tone", RATE, 128, 1024), "")

	buf: [512][2]f32
	events: [32]audio.Performance

	// 1. CC64 sustain holds released note on ch 0 until CC64 < 64; capture release deferred until pedal up.
	audio.controller_push(&c, midi_cc(0, 64, 127))
	audio.controller_push(&c, midi_note_on(0, 60, 110))
	audio.controller_push(&c, midi_note_on(1, 64, 110))
	buf = {}
	testing.expect(t, audio.controller_mix(&c, buf[:], 0, false))
	testing.expect_value(t, drain_perf(&c, events[:]), 2)

	// Release both keys: ch 0 stays sustained, ch 1 (no sustain) releases immediately.
	audio.controller_push(&c, midi_note_off(0, 60))
	audio.controller_push(&c, midi_note_off(1, 64))
	for _ in 0 ..< 8 {
		buf = {}
		testing.expect(t, audio.controller_mix(&c, buf[:], 0, false))
	}
	testing.expect(t, ctrl_peak(buf[:]) > 0.01)
	n_ev := drain_perf(&c, events[:])
	testing.expect_value(t, n_ev, 1)
	testing.expect(t, events[0].channel == 1 && events[0].key == 64 && events[0].velocity == 0)

	// Lift ch 0 sustain pedal -> ch 0 releases smoothly and emits deferred capture release.
	audio.controller_push(&c, midi_cc(0, 64, 0))
	buf = {}
	testing.expect(t, audio.controller_mix(&c, buf[:], 0, false))
	buf = {}
	testing.expect(t, !audio.controller_mix(&c, buf[:], 0, false))
	n_ev = drain_perf(&c, events[:])
	testing.expect_value(t, n_ev, 1)
	testing.expect(t, events[0].channel == 0 && events[0].key == 60 && events[0].velocity == 0)

	// 2. CC121 (Reset All Controllers) clears sustain and releases sustained notes while keeping held notes.
	audio.controller_push(&c, midi_cc(0, 64, 127))
	audio.controller_push(&c, midi_note_on(0, 60, 100))
	audio.controller_push(&c, midi_note_on(0, 67, 100))
	buf = {}
	audio.controller_mix(&c, buf[:], 0, false)
	audio.controller_push(&c, midi_note_off(0, 60)) // sustained
	buf = {}
	audio.controller_mix(&c, buf[:], 0, false)
	_ = drain_perf(&c, events[:])

	audio.controller_push(&c, midi_cc(0, 121, 0))
	buf = {}
	testing.expect(t, audio.controller_mix(&c, buf[:], 0, false))
	// Key 60 (sustained) emitted release; key 67 (held) keeps sounding.
	n_ev = drain_perf(&c, events[:])
	testing.expect_value(t, n_ev, 1)
	testing.expect(t, events[0].key == 60 && events[0].velocity == 0)
	for _ in 0 ..< 6 {
		buf = {}
		testing.expect(t, audio.controller_mix(&c, buf[:], 0, false))
	}
	testing.expect(t, ctrl_peak(buf[:]) > 0.01)

	// CC120 (All Sound Off) silences held key 67.
	audio.controller_push(&c, midi_cc(0, 120, 0))
	buf = {}
	audio.controller_mix(&c, buf[:], 0, false)
	buf = {}
	testing.expect(t, !audio.controller_mix(&c, buf[:], 0, false))
	n_ev = drain_perf(&c, events[:])
	testing.expect_value(t, n_ev, 1)
	testing.expect(t, events[0].key == 67 && events[0].velocity == 0)

	// 3. PortMidi msg == 0 panic across all channels clears sustain and emits key == -1 panic.
	audio.controller_push(&c, midi_cc(0, 64, 127))
	audio.controller_push(&c, midi_note_on(0, 60, 100))
	audio.controller_push(&c, midi_note_on(5, 64, 100))
	buf = {}
	audio.controller_mix(&c, buf[:], 0, false)
	_ = drain_perf(&c, events[:])

	audio.controller_push(&c, 0)
	buf = {}
	testing.expect(t, audio.controller_mix(&c, buf[:], 2000, true))
	buf = {}
	testing.expect(t, !audio.controller_mix(&c, buf[:], 2512, true))
	n_ev = drain_perf(&c, events[:])
	testing.expect_value(t, n_ev, 1)
	testing.expect(t, events[0].key == -1 && events[0].velocity == 0 && events[0].frame == 2000)

	// 4. Control-thread controller_panic silences voices and discards queued notes.
	audio.controller_push(&c, midi_note_on(0, 60, 100))
	buf = {}
	audio.controller_mix(&c, buf[:], 0, false)
	_ = drain_perf(&c, events[:])
	audio.controller_push(&c, midi_note_on(0, 64, 100)) // queued before panic
	audio.controller_panic(&c)
	buf = {}
	audio.controller_mix(&c, buf[:], 3000, true)
	buf = {}
	testing.expect(t, !audio.controller_mix(&c, buf[:], 3512, true))
	n_ev = drain_perf(&c, events[:])
	testing.expect_value(t, n_ev, 1)
	testing.expect(t, events[0].key == -1 && events[0].velocity == 0)

	// 5. Event ring overflow triggers bounded overflow panic (no hung notes).
	audio.controller_push(&c, midi_note_on(0, 60, 100))
	buf = {}
	audio.controller_mix(&c, buf[:], 0, false)
	_ = drain_perf(&c, events[:])
	for i in 0 ..< audio.CONTROLLER_EVENT_CAP + 32 {
		audio.controller_push(&c, midi_note_on(0, 40 + (i % 48), 90))
	}
	buf = {}
	audio.controller_mix(&c, buf[:], 4000, false)
	buf = {}
	testing.expect(t, !audio.controller_mix(&c, buf[:], 4000, false))
	n_ev = drain_perf(&c, events[:])
	testing.expect_value(t, n_ev, 1)
	testing.expect(t, events[0].key == -1 && events[0].velocity == 0)
	testing.expect(t, events[0].dropped)
}

@(test)
controller_route_handoff :: proc(t: ^testing.T) {
	root, ok := make_controller_bundle(t)
	if !ok {return}
	defer {
		os.remove_all(root)
		delete(root)
	}
	c: audio.Controller
	defer audio.destroy_controller(&c)
	testing.expect_value(t, audio.bind_controller(&c, root, "tone", 48000, 128, 1024), "")
	buf: [512][2]f32
	events: [8]audio.Performance
	// The last epoch is valid, including for queue overflow recovery.
	c.route_epoch, c.active_epoch = 0xffffffff, 0xffffffff
	audio.controller_push(&c, midi_cc(0, 64, 127))
	audio.controller_push(&c, midi_note_on(0, 60, 100))
	audio.controller_push(&c, midi_note_off(0, 60))
	testing.expect(t, audio.controller_mix(&c, buf[:], 0, false))
	testing.expect(t, c.sustain[0] && c.active_voices == 1)
	testing.expect_value(t, drain_perf(&c, events[:]), 1)

	// The producer chose the sampler, then stalled. The UI connects the
	// instrument and audio releases the sustained note before it resumes.
	old := audio.controller_route(&c)
	audio.controller_handoff(&c)
	audio.controller_mix(&c, buf[:], 512, true)
	testing.expect(t, !c.sustain[0] && c.active_voices == 0)
	testing.expect_value(t, drain_perf(&c, events[:]), 1)
	testing.expect(t, events[0].key == -1 && events[0].frame == 512)
	audio.controller_push_at(&c, midi_note_on(1, 61, 100), old)
	buf = {}
	testing.expect(t, !audio.controller_mix(&c, buf[:], 1024, true))
	testing.expect_value(t, drain_perf(&c, events[:]), 0)

	// Switch away and back between callbacks. Old queued notes and an
	// in-flight all-notes-off must leave the fresh note untouched.
	route := audio.controller_route(&c)
	audio.controller_push(&c, midi_note_on(1, 62, 100))
	audio.controller_handoff(&c)
	audio.controller_push_at(&c, 0, route)
	audio.controller_push(&c, midi_note_on(2, 65, 100))
	testing.expect(t, audio.controller_mix(&c, buf[:], 1536, true))
	testing.expect_value(t, drain_perf(&c, events[:]), 2)
	testing.expect(t, events[0].key == -1 && events[1].key == 65 && c.active_voices == 1)

	// An overflow already in flight from the old epoch cannot suppress a
	// fresh note. Genuine overflow still releases everything, then recovers.
	for _ in 0 ..< audio.CONTROLLER_EVENT_CAP {audio.controller_push(&c, midi_cc(2, 1, 0))}
	audio.controller_push_at(&c, 0, old)
	testing.expect(t, audio.controller_mix(&c, buf[:], 2048, true))
	testing.expect_value(t, drain_perf(&c, events[:]), 0)
	for _ in 0 ..< audio.CONTROLLER_EVENT_CAP + 1 {audio.controller_push(&c, midi_cc(2, 1, 0))}
	audio.controller_mix(&c, buf[:], 2560, true)
	testing.expect_value(t, drain_perf(&c, events[:]), 1)
	testing.expect(t, events[0].dropped && c.active_voices == 0)
	audio.controller_push(&c, midi_note_on(2, 67, 100))
	testing.expect(t, audio.controller_mix(&c, buf[:], 3072, true))
}

@(test)
controller_backpressure_and_tempo :: proc(t: ^testing.T) {
	c: audio.Controller
	defer audio.destroy_controller(&c)
	// Stall the UI for more than one full ring while audio continues.
	buf: [7][2]f32
	for i in 0 ..< audio.CONTROLLER_CAPTURE_CAP + 16 {
		audio.controller_panic(&c)
		audio.controller_mix(&c, buf[:], 7 * i, true, 95_000)
	}
	for i in 0 ..< audio.CONTROLLER_CAPTURE_CAP {
		ev, ok := audio.next_performance(&c)
		if !testing.expect(t, ok) {return}
		testing.expect_value(t, ev.tempo_milli, 95_000)
		testing.expect_value(t, ev.clock, 7 * i)
		testing.expect_value(t, ev.dropped, i == audio.CONTROLLER_CAPTURE_CAP - 1)
	}
	_, pending := audio.next_performance(&c)
	testing.expect(t, !pending)
	// A new tempo and timeline seek are independent of the audio clock.
	audio.controller_panic(&c)
	audio.controller_mix(&c, buf[:], 0, true, 132_000)
	ev, ok := audio.next_performance(&c)
	testing.expect(t, ok && ev.key < 0 && !ev.dropped && ev.frame == 0)
	testing.expect_value(t, ev.tempo_milli, 132_000)
	testing.expect_value(t, ev.clock, 7 * (audio.CONTROLLER_CAPTURE_CAP + 16))
}

@(test)
controller_rebind_no_reload_clear_and_zero_alloc :: proc(t: ^testing.T) {
	root, ok := make_controller_bundle(t)
	if !ok {return}
	defer {
		os.remove_all(root)
		delete(root)
	}

	RATE :: 48000
	c: audio.Controller
	defer audio.destroy_controller(&c)

	testing.expect_value(t, audio.bind_controller(&c, root, "tone", RATE, 128, 1024), "")

	// Prove unchanged bind_controller does NOT reload from disk (remove file and rebind same params).
	tone_path := fmt.aprintf("%s/assets/tone.wav", root)
	defer delete(tone_path)
	tone_bytes, rerr := os.read_entire_file(tone_path, context.allocator)
	if !testing.expect(t, rerr == nil) {return}
	defer delete(tone_bytes)
	testing.expect(t, os.remove(tone_path) == nil)
	testing.expect_value(t, audio.bind_controller(&c, root, "tone", RATE, 128, 1024), "")
	// Restore tone.wav for subsequent rebind tests.
	testing.expect(t, os.write_entire_file(tone_path, tone_bytes) == nil)

	// Invalid sample returns error and preserves currently bound sample.
	testing.expect(t, audio.bind_controller(&c, root, "missing", RATE, 0, 0) != "")

	// Hold a looped note on "tone", then switch to "kick": old note tapers smoothly & emits release.
	audio.controller_push(&c, midi_note_on(0, 60, 120))
	buf: [128][2]f32
	testing.expect(t, audio.controller_mix(&c, buf[:], 0, false))
	events: [16]audio.Performance
	testing.expect_value(t, drain_perf(&c, events[:]), 1)
	testing.expect_value(t, string(events[0].sample[:events[0].size]), "tone")

	testing.expect_value(t, audio.bind_controller(&c, root, "kick", RATE, 0, 0), "")
	// First 128-frame block after rebind still renders the 240-frame release taper of "tone".
	buf = {}
	testing.expect(t, audio.controller_mix(&c, buf[:], 128, false))
	testing.expect(t, ctrl_peak(buf[:]) > 0.001)
	testing.expect_value(t, drain_perf(&c, events[:]), 1)
	testing.expect(
		t,
		string(events[0].sample[:events[0].size]) == "tone" &&
		events[0].key == 60 &&
		events[0].velocity == 0,
	)

	// Second 128-frame block completes the 240-frame taper and releases the old bank borrow.
	buf = {}
	testing.expect(t, audio.controller_mix(&c, buf[:], 256, false))
	buf = {}
	testing.expect(t, !audio.controller_mix(&c, buf[:], 384, false))

	// New note plays "kick", and unlooped natural decay emits exactly one release on finish.
	audio.controller_push(&c, midi_note_on(0, 60, 100))
	big: [512][2]f32
	heard_kick := false
	for _ in 0 ..< 100 {
		big = {}
		if audio.controller_mix(&c, big[:], 0, false) {
			heard_kick = true
		} else {
			break
		}
	}
	testing.expect(t, heard_kick)
	n_ev := drain_perf(&c, events[:])
	testing.expect_value(t, n_ev, 2)
	testing.expect(
		t,
		string(events[0].sample[:events[0].size]) == "kick" && events[0].velocity == 100,
	)
	testing.expect(
		t,
		string(events[1].sample[:events[1].size]) == "kick" && events[1].velocity == 0,
	)

	// Clear binding with id == "" releases active notes and ignores subsequent notes.
	testing.expect_value(t, audio.bind_controller(&c, root, "tone", RATE, 128, 1024), "")
	audio.controller_push(&c, midi_note_on(0, 60, 100))
	big = {}
	testing.expect(t, audio.controller_mix(&c, big[:], 0, false))
	_ = drain_perf(&c, events[:])
	testing.expect_value(t, audio.bind_controller(&c, root, "", RATE, 0, 0), "")
	big = {}
	testing.expect(t, audio.controller_mix(&c, big[:], 0, false)) // taper completes within 512 frames
	audio.controller_push(&c, midi_note_on(0, 64, 100))
	big = {}
	testing.expect(t, !audio.controller_mix(&c, big[:], 0, false))
	n_ev = drain_perf(&c, events[:])
	testing.expect_value(t, n_ev, 1)
	testing.expect(t, events[0].key == 60 && events[0].velocity == 0)

	// Changing loop bounds on the same sample ID reloads and switches cleanly.
	testing.expect_value(t, audio.bind_controller(&c, root, "tone", RATE, 0, 0), "")
	testing.expect_value(t, audio.bind_controller(&c, root, "tone", RATE, 128, 1024), "")

	// Rapid rebinds across > CONTROLLER_BANKS iterations reclaim retired banks safely.
	for i in 0 ..< audio.CONTROLLER_BANKS * 2 {
		id := "kick" if i % 2 == 0 else "tone"
		ls := 0 if i % 2 == 0 else 128
		le := 0 if i % 2 == 0 else 1024
		testing.expect_value(t, audio.bind_controller(&c, root, id, RATE, ls, le), "")
		audio.controller_push(&c, midi_note_on(0, 60 + (i % 12), 100))
		big = {}
		audio.controller_mix(&c, big[:], 0, false) // finishes any prior 240-frame taper
	}
	audio.controller_panic(&c)
	big = {}
	audio.controller_mix(&c, big[:], 0, false)
	for {
		_, more := audio.next_performance(&c)
		if !more {break}
	}

	// Zero-allocation proof on audio/MIDI hot path (including >32 voice stealing & ignored MIDI msgs).
	testing.expect_value(t, audio.bind_controller(&c, root, "tone", RATE, 128, 1024), "")
	big = {}
	audio.controller_mix(&c, big[:], 0, false)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = prev_alloc

	// Exceed CONTROLLER_VOICES (32) with 40 distinct held notes to exercise voice stealing.
	for i in 0 ..< 40 {
		audio.controller_push(&c, midi_note_on(i / 20, 40 + (i % 20), 90))
	}
	// Push non-note / malformed messages (realtime clock, pitch bend, out-of-range data1).
	audio.controller_push(&c, 0x0000_00F8)
	audio.controller_push(&c, midi_msg(0xE0, 0, 64))
	audio.controller_push(&c, midi_msg(0x90, 200, 100))
	big = {}
	testing.expect(t, audio.controller_mix(&c, big[:], 512, true))
	audio.controller_panic(&c)
	big = {}
	audio.controller_mix(&c, big[:], 1024, true)
	big = {}
	testing.expect(t, !audio.controller_mix(&c, big[:], 1536, true))
	for {
		_, more := audio.next_performance(&c)
		if !more {break}
	}
	testing.expect_value(t, track.total_allocation_count, 0)
	testing.expect_value(t, track.total_free_count, 0)
}

@(test)
controller_burst_timing :: proc(t: ^testing.T) {
	root, ok := make_controller_bundle(t)
	if !ok {return}
	defer {os.remove_all(root); delete(root)}

	// A repeated key, a sustained release, timestamp and ring counter wrap.
	msgs := [?]u32 {
		midi_note_on(0, 60, 70),
		midi_cc(0, 64, 127),
		midi_note_on(0, 65, 100),
		midi_note_off(0, 60),
		midi_cc(0, 121, 0),
		midi_note_on(0, 65, 110),
		midi_note_off(0, 65),
	}
	ms := [?]int{0, 2, 3, 5, 6, 7, 10}
	expected := [?]int{0, 144, 288, 336, 336, 480}
	reference: [512][2]f32
	log: [8]audio.Performance
	sizes := [?]int{0, 512, 128, 48, 1}
	for size in sizes {
		c := new(audio.Controller)
		defer free(c)
		defer audio.destroy_controller(c)
		if !testing.expect_value(
			t,
			audio.bind_controller(c, root, "tone", 48000, 128, 1024),
			"",
		) {return}
		c.event_read, c.event_write = max(u32) - 3, max(u32) - 3
		out: [512][2]f32
		if size == 0 {
			// Untimed oracle. Feed each message at a fresh block boundary.
			for msg, i in msgs {
				at := 48 * ms[i]
				end := 48 * ms[i + 1] if i + 1 < len(msgs) else len(out)
				audio.controller_push(c, msg)
				audio.controller_mix(c, out[at:end], 1000 + at, true, 120000)
			}
			reference = out
		} else {
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			for msg, i in msgs {audio.controller_push_at(c, msg, 0, max(u32) - 2 + u32(ms[i]))}
			for at := 0; at < len(out); at += size {
				audio.controller_mix(c, out[at:min(len(out), at + size)], 1000 + at, true, 120000)
			}
		}
		events: [8]audio.Performance
		testing.expect_value(t, drain_perf(c, events[:]), len(expected))
		if size == 0 {log = events}
		testing.expect(t, reference == out && events == log)
		for n, i in expected {
			testing.expect_value(t, events[i].frame, 1000 + n)
			testing.expect_value(t, events[i].clock, n)
		}
	}
}

@(test)
controller_burst_order_and_transport :: proc(t: ^testing.T) {
	root, ok := make_controller_bundle(t)
	if !ok {return}
	defer {os.remove_all(root); delete(root)}
	c: audio.Controller
	defer audio.destroy_controller(&c)
	if !testing.expect_value(
		t,
		audio.bind_controller(&c, root, "tone", 48000, 128, 1024),
		"",
	) {return}
	out: [512][2]f32
	events: [8]audio.Performance
	epoch := audio.controller_route(&c)
	// The first block ends exactly at a due note. New keys and bad
	// timestamps must not displace the held message or restart its delay.
	audio.controller_push_at(&c, midi_note_on(1, 60, 100), epoch, 100)
	audio.controller_push_at(&c, midi_note_on(1, 61, 100), epoch, 103)
	audio.controller_push_at(&c, midi_note_on(1, 62, 100), epoch, 107)
	audio.controller_mix(&c, out[:144], 950, true, 120000, {500, 1000})
	testing.expect_value(t, drain_perf(&c, events[:]), 1)
	testing.expect(t, events[0].key == 60 && events[0].frame == 950)
	stamps := [?]u32{102, 99, 111, 0xfffffff0, 110}
	for stamp, i in stamps {audio.controller_push_at(&c, midi_note_on(1, 63 + i, 100), epoch, stamp)}
	audio.controller_mix(&c, out[:], 594, true, 125000, {500, 1000})
	testing.expect_value(t, drain_perf(&c, events[:]), 7)
	expected := [?]int{144, 336, 336, 336, 336, 336, 480}
	for n, i in expected {
		ev := events[i]
		testing.expect(t, ev.key == 61 + i && ev.playing && ev.tempo_milli == 125000)
		testing.expect(t, ev.clock == n && ev.frame == 450 + n)
	}
	// New singleton starts immediately even when its stamp is nearby.
	audio.controller_push_at(&c, midi_note_on(1, 68, 100), epoch, 112)
	audio.controller_mix(&c, out[:64], 911, false)
	testing.expect_value(t, drain_perf(&c, events[:]), 1)
	testing.expect(t, events[0].clock == 656 && events[0].frame == 911 && !events[0].playing)
	// A one-shot stops partway through this next burst.
	audio.controller_push_at(&c, midi_note_on(1, 69, 100), epoch, 200)
	audio.controller_push_at(&c, midi_note_on(1, 70, 100), epoch, 202)
	audio.controller_mix(&c, out[:], 950, true, 120000, {}, 1000)
	testing.expect_value(t, drain_perf(&c, events[:]), 2)
	testing.expect(t, events[0].playing && !events[1].playing && events[1].clock == 816)
}

@(test)
controller_cancel_deferred :: proc(t: ^testing.T) {
	root, ok := make_controller_bundle(t)
	if !ok {return}
	defer {os.remove_all(root); delete(root)}
	Cancel :: enum {
		Panic,
		Disconnect,
		Overflow,
		Handoff,
		Rebind,
	}
	for mode in Cancel {
		c: audio.Controller
		defer audio.destroy_controller(&c)
		if !testing.expect_value(
			t,
			audio.bind_controller(&c, root, "tone", 48000, 128, 1024),
			"",
		) {return}
		out: [512][2]f32
		events: [6]audio.Performance
		audio.controller_push_at(&c, midi_note_on(1, 60, 100), 0, 100)
		audio.controller_push_at(&c, midi_note_on(1, 61, 100), 0, 110)
		audio.controller_mix(&c, out[:32], 0, false)
		testing.expect_value(t, drain_perf(&c, events[:]), 1)
		switch mode {
		case .Panic:
			audio.controller_panic(&c)
		case .Disconnect:
			audio.controller_push_at(&c, 0, 0, 109)
		case .Overflow:
			for _ in 0 ..< audio.CONTROLLER_EVENT_CAP {
				audio.controller_push(&c, midi_note_on(0, 61, 100))
			}
		case .Handoff:
			audio.controller_handoff(&c)
		case .Rebind:
			testing.expect_value(t, audio.bind_controller(&c, root, "kick", 48000, 0, 0), "")
		}
		fresh := mode == .Handoff || mode == .Rebind
		if fresh {
			audio.controller_push_at(&c, midi_note_on(0, 62, 100), audio.controller_route(&c), 109)
		}
		audio.controller_mix(&c, out[:], 0, false)
		testing.expect_value(t, drain_perf(&c, events[:]), 2 if fresh else 1)
		testing.expect(
			t,
			events[0].clock == 32 &&
			events[0].velocity == 0 &&
			events[0].dropped == (mode == .Overflow),
		)
		if fresh {testing.expect(t, events[1].key == 62 && events[1].clock == 32)}
		testing.expect(t, c.event_read == c.event_write)
	}
}
