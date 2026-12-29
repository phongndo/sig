package main

import "../../src/audio"
import "../../src/model"
import pref "../../src/preferences"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import s "vendor:sdl3"

@(private)
check_record_offset :: proc(
	t: ^testing.T,
	tick, extra, offset: int,
	count_in := 0,
	mapped := false,
) {
	dir, err := os.mkdir_temp("", "sig-record-offset-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	root := fmt.tprintf("%s/Take.sigproj", dir)
	e := Editor {
		root     = root,
		manifest = fmt.tprintf("%s/project.json", root),
		bars     = 8,
	}
	defer close_editor(&e)
	if !testing.expect(t, request(&e, "new", `{"name":"Session"}`) && refresh(&e, true)) {return}
	edit(&e, `{"op":"project.tempo","tempo_milli":137123}`)
	if !testing.expect(t, !e.error, string(e.hint[:e.hint_size])) {return}
	if mapped {
		edit(&e, `{"op":"tempo.set","tick":480,"tempo_milli":62500}`)
		if !testing.expect(t, !e.error && len(e.current.project.tempo_points) == 1) {return}
	}
	tempo := model.clock(e.current.project)
	start := model.frame(tick, tempo, RATE) + extra + offset
	constant_frames :: 8101
	end := start + constant_frames
	before := e.current.revision
	e.settings.current.recording_offset_frames = offset
	e.settings.current.recording_count_in_bars = count_in
	e.device = count_in > 0
	if !testing.expect(t, record_synthetic(&e, tick, extra)) {return}
	original := strings.clone(e.recorder.input.job.path)
	defer delete(original)
	// A concurrent settings reload applies to the next take.
	e.settings.current.recording_offset_frames = 999
	record_stop(&e)
	if !testing.expect(t, wait_placement(&e)) {return}
	wav, why := os.read_entire_file(original, context.allocator)
	defer delete(wav)
	if !testing.expect(t, why == nil && len(wav) == 44 + constant_frames * 4) {return}
	testing.expect(t, wav[45] == 64 && wav[47] == 224 && wav[len(wav) - 1] == 8)
	p := e.current.project
	tempo = model.clock(p)
	hint := string(e.hint[:e.hint_size])
	if end <= 0 || end > model.frame(model.MAX_TICK, tempo, RATE) {
		testing.expect(t, e.error && strings.contains(hint, "recordings/Take-"), hint)
		testing.expect(t, e.current.revision == before && len(p.samples) == 0 && len(p.clips) == 0)
		return
	}
	if !testing.expect(
		t,
		!e.error && len(p.audio_clips) == 1 && e.current.plan != nil,
		hint,
	) {return}
	a := p.audio_clips[0]
	testing.expect_value(t, a.start_frame, max(0, -start))
	testing.expect_value(t, a.end_frame, constant_frames)
	testing.expect_value(t, p.clips[0].tick, model.tick_at_frame(max(0, start), tempo, RATE))
	asset, read_err := os.read_entire_file(
		fmt.tprintf("%s/assets/%s.wav", root, a.sample),
		context.allocator,
	)
	defer delete(asset)
	testing.expect(t, read_err == nil && string(asset) == string(wav))
	if start < 0 {testing.expect(t, strings.contains(hint, "before zero"), hint)}
	first := max(0, start - 1)
	buf := make([][2]f32, end + 1 - first)
	defer delete(buf)
	cursor := e.current.seed
	audio.seek(e.current.plan, &cursor, first)
	audio.process(e.current.plan, &cursor, buf, false)
	if start > 0 {testing.expect_value(t, buf[0], [2]f32{})}
	if start >= 0 {testing.expect_value(t, buf[start - first], [2]f32{0.5, -0.25})}
	testing.expect_value(t, buf[len(buf) - 2], [2]f32{0.0625, 0.0625})
	testing.expect_value(t, buf[len(buf) - 1], [2]f32{})
}

@(test)
record_device_offset :: proc(t: ^testing.T) {
	// Count across zero and a tempo change, then apply hardware offset
	// within the slower segment. Verify source samples at both endpoints.
	check_record_offset(t, 810, 17, -240, 1, true)
	// Uneven tick boundaries and an input packet that begins between ticks.
	for offset in ([5]int{0, 1, -1, -240, 48000}) {check_record_offset(t, 97, 17, offset)}
	// Two bars of input discarded, a non-tick placement, and hardware offset together.
	check_record_offset(t, 107, 11, -213, 2)
	// Exactly on zero, trimmed, one frame remaining, entirely before zero.
	for offset in ([5]int{-17, -18, -8117, -8118, -48000}) {check_record_offset(t, 0, 17, offset)}
	// Last playable frame and a one-frame overrun.
	check_record_offset(t, model.MAX_TICK, 0, -8101)
	check_record_offset(t, model.MAX_TICK, 0, -8100)
}

@(test)
record_offset_settings :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-offset-settings-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e, p := test_editor_commands()
	current := Snapshot {
		project = &p,
	}
	e.current = &current
	st := &e.settings
	st.dir, st.path = dir, pref.settings_file(dir)
	defer delete(st.path)
	settings_open(&e)
	settings_key(&e, {key = s.K_F, mod = s.KMOD_CTRL})
	settings_text(&e, "recording offset")
	settings_key(&e, {key = s.K_RETURN})
	if !testing.expect(t, st.page == .Recording && st.focus.cmd == .CaptureOffset) {return}
	settings_key(&e, {key = s.K_LEFT})
	settings_key(&e, {key = s.K_LEFT, mod = s.KMOD_SHIFT})
	testing.expect_value(t, st.draft.recording_offset_frames, -49)
	settings_key(&e, {key = s.K_HOME})
	settings_key(&e, {key = s.K_LEFT})
	testing.expect_value(t, st.draft.recording_offset_frames, -48000)
	settings_key(&e, {key = s.K_END})
	settings_key(&e, {key = s.K_RIGHT})
	testing.expect_value(t, st.draft.recording_offset_frames, 48000)
	settings_key(&e, {key = s.K_DELETE})
	testing.expect(t, !settings_dirty(&e))
	settings_action(&e, settings_option(.CaptureOffset, -241))
	settings_action(&e, settings_option(.Cancel))
	testing.expect(t, !st.active && !os.exists(st.path))
	settings_open(&e)
	settings_action(&e, settings_option(.CaptureOffset, -241))
	settings_action(&e, settings_option(.Apply))
	saved, why := pref.load_settings_at(dir)
	if !testing.expect(
		t,
		!st.active && why == "" && saved == st.current && saved.recording_offset_frames == -241,
	) {return}
	settings_open(&e)
	settings_page(&e, .Recording)
	settings_action(&e, settings_option(.Reset))
	testing.expect_value(t, st.draft.recording_offset_frames, 0)
	_, why = pref.patch_settings_at(dir, []pref.Setting_Change{{"recording_offset_frames", "19"}})
	testing.expect(t, why == "")
	settings_action(&e, settings_option(.Apply))
	testing.expect(t, st.active && st.failed && st.current.recording_offset_frames == -241)
	settings_action(&e, settings_option(.Cancel))
	testing.expect(t, settings_reload(&e) && st.current.recording_offset_frames == 19)
}
