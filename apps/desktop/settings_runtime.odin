package main

import pref "../../src/preferences"
import ws "../../src/workspace"
import "core:math"
import "core:sync"

// A tab may contain several changes. Keep the opening values as the base for
// a three-way merge with sig settings. No live I/O while the user is browsing.
Settings_State :: struct {
	capture:                                                  Capture_Picker,
	devices:                                                  List_Scroll,
	active, loaded, search_focus, reconnect, reconnect_input: bool,
	theme:                                                    pref.Theme,
	workspace:                                                ws.Preset,
	layout_changed:                                           bool,
	focus:                                                    Settings_Field,
	locations:                                                [2]Settings_Location,
	page:                                                     Settings_Page,
	current, draft:                                           pref.Settings,
	dir, path:                                                string,
	version:                                                  File_Stamp,
	matches:                                                  [Settings_Page]Settings_Result,
	query:                                                    [64]byte,
	query_n, first_output, first_midi:                        int,
	report:                                                   [256]byte,
	report_n:                                                 int,
	failed:                                                   bool,
	last_tick:                                                int,
	scanned_midi:                                             bool,
	initialized:                                              bool,
}

install_preferences :: proc(e: ^Editor, cfg: ^pref.Settings) {
	st := &e.settings
	if !st.loaded || st.current.show_guides != cfg.show_guides {e.hide_guides = !cfg.show_guides}
	if st.loaded && st.current.sample_library != cfg.sample_library {browser_library_changed(e)}
	if !st.loaded || st.current.follow_playhead != cfg.follow_playhead {st.initialized = false}
	st.current = cfg^
	st.loaded = true
	set_audition_gain(&e.rt, cfg.preview_gain_db)
}

// Preview gain is independent of the arrangement and the exported mix. Only
// publish a scalar. The consumer smooths changes over one fade interval.
set_audition_gain :: proc(rt: ^Playback, db: int) {
	gain := f32(math.pow(10.0, f64(clamp(db, -60, 0)) / 20.0))
	sync.atomic_store(&rt.preview_trim, transmute(u32)(1.0 - gain))
}

default_velocity :: proc(e: ^Editor) -> int {
	v := e.settings.current.new_velocity
	return v if v > 0 else 108
}

clip_grid :: proc(e: ^Editor) -> int {
	switch pref.get(&e.settings.current, "clip_snap") {
	case "bar":
		return arrangement_step(e, true)
	case "step":
		return STEP
	case "off":
		return 1
	}
	return arrangement_step(e, false)
}

// Follow downbeats, or page inside a bar too long to fit the zoomed view.
// Transport follow never moves editor selection or steals focus.
follow_position :: proc(e: ^Editor) {
	st := &e.settings
	if e.file_target.valid {return}
	if !st.current.follow_playhead || !transport_running(&e.rt) {st.initialized = false; return}
	b := arrangement_bar(e, e.tick)
	v := e.nav.timeline
	last := st.last_tick
	page := timeline_page(e, b, e.tick)
	end := b.end if v.span <= 0 else min(b.end, page + int(v.span))
	// A fractional pan may put the visible edge between page boundaries.
	exited :=
		v.span < f64(b.end - b.start) &&
		f64(last) >= v.first &&
		f64(last) < v.first + v.span &&
		(f64(e.tick) < v.first || f64(e.tick) >= v.first + v.span)
	if !st.initialized || last < page || last >= end || exited {
		if e.drag.action.op == .None && !st.active && e.bars > 0 {follow_timeline(e, b.number - 1)}
	}
	st.last_tick, st.initialized = e.tick, true
}

settings_report :: proc(st: ^Settings_State, msg: string, failed := false) {
	st.report_n = copy(st.report[:], msg)
	st.failed = failed
}

settings_input :: proc(e: ^Editor, name: string) -> bool {
	d := &e.midi
	if name == "" {midi_disconnect(e); return true}
	if !e.device {notice(e, "Connect audio before enabling MIDI", true); return false}
	if !d.input.active {midi_scan(e)}
	index := -1
	for dev, i in d.devices {
		if dev.name != name {continue}
		if index >= 0 {notice(e, "Several MIDI ports share that name", true); return false}
		index = i
	}
	if index < 0 {notice(e, "Saved MIDI input unavailable", true); return false}
	d.menu = true
	midi_select(e, index)
	return d.input.active && d.selected == index
}

settings_reconnect :: proc(e: ^Editor) {
	if e.device && e.rt.controller != nil {
		if name := pref.get(&e.settings.current, "midi_input");
		   name != "" {_ = settings_input(e, name)}
	}
}

settings_output :: proc(e: ^Editor, name: string, frames: int) -> bool {
	index := 0
	if name == AUDIO_OFFLINE {index = -1} else if name != "" {
		if !audio_scan(e) {return false}
		index = output_match(&e.outputs, name)
		if index <
		   0 {notice(e, "Output unavailable or ambiguous. Select another output.", true); return false}
	} else if e.outputs.count == 0 && !audio_scan(e) {return false}
	return audio_choose(e, index, frames)
}

settings_live_changed :: proc(a, b: ^pref.Settings) -> bool {
	return a.audio_output != b.audio_output || a.buffer_frames != b.buffer_frames
}

settings_waiting :: proc(e: ^Editor) -> bool {
	return(
		transport_running(&e.rt) ||
		e.swap.active ||
		picker_open(e) ||
		e.browser.audition ||
		(e.browser.worker != nil && e.browser.job.path != "") ||
		(e.plugin.worker != nil && e.plugin.job != nil && e.plugin.job.task == .Preview) \
	)
}

// Keep external edits cheap to poll and avoid opening devices during playback.
// Never silently convert an unavailable saved device into a new preference.
settings_reload :: proc(e: ^Editor) -> bool {
	st := &e.settings
	if !st.loaded || st.active || st.path == "" {return false}
	v := stamp(st.path)
	if v == st.version {return false}
	if settings_waiting(e) {return false}
	st.version = v
	cfg, why := pref.load_settings_at(st.dir, profile_settings(e))
	if why != "" {notice(e, why, true); return true}
	settings_publish(e, &cfg)
	return true
}

settings_publish :: proc(e: ^Editor, cfg: ^pref.Settings) {
	st := &e.settings
	audio_change := settings_live_changed(&st.current, cfg)
	midi_change := st.current.midi_input != cfg.midi_input
	install_preferences(e, cfg)
	if audio_change {
		if !settings_output(e, pref.get(cfg, "audio_output"), cfg.buffer_frames) {return}
		if !e.device {midi_disconnect(e)}
	}
	if midi_change ||
	   audio_change &&
		   e.device &&
		   !e.midi.input.active {_ = settings_input(e, pref.get(cfg, "midi_input"))}
}

settings_diff :: proc(
	st: ^Settings_State,
	buf: ^[len(pref.SETTING_KEYS)]pref.Setting_Change,
) -> []pref.Setting_Change {
	n := 0
	for key in pref.SETTING_KEYS {
		value := pref.get(&st.draft, key)
		if pref.get(&st.current, key) == value {continue}
		buf[n] = {key, value}
		n += 1
	}
	return buf[:n]
}

settings_save :: proc(e: ^Editor) -> bool {
	st := &e.settings
	buf: [len(pref.SETTING_KEYS)]pref.Setting_Change
	patch := settings_diff(st, &buf)
	if len(patch) == 0 && !st.reconnect && !st.reconnect_input {return true}
	audio_change := settings_live_changed(&st.current, &st.draft) || st.reconnect
	midi_change := st.current.midi_input != st.draft.midi_input || st.reconnect_input
	audio_name_before := e.outputs.target
	old_output := audio_preference(e)
	if e.outputs.explicit {old_output = string(audio_name_before.name[:audio_name_before.size])}
	old_frames := e.outputs.frames
	old_port := ""
	if e.midi.input.active {old_port = e.midi.devices[e.midi.selected].name}
	// Keep a local copy. Re-enumerating inactive ports invalidates the list.
	port_buf: pref.Setting_Text
	port_len := copy(port_buf[:], old_port)
	old_port = string(port_buf[:port_len])
	new_port := pref.get(&st.draft, "midi_input")
	if midi_change && new_port != "" && pref.get(&st.draft, "audio_output") == AUDIO_OFFLINE {
		settings_report(st, "Choose an audio output before connecting MIDI.", true)
		return false
	}
	if audio_change &&
	   !settings_output(e, pref.get(&st.draft, "audio_output"), st.draft.buffer_frames) {
		settings_report(st, string(e.hint[:e.hint_size]), true)
		return false
	}
	done := false
	defer {
		if !done {
			audio_ok := !audio_change || settings_output(e, old_output, old_frames)
			restore_port := midi_change || old_port != "" && !e.midi.input.active
			midi_ok := !restore_port || settings_input(e, old_port)
			if !audio_ok ||
			   !midi_ok {settings_report(st, "Could not reconnect the previous device. Check connections.", true)}
		}
	}
	if midi_change && !settings_input(e, new_port) {
		settings_report(st, string(e.hint[:e.hint_size]), true)
		return false
	}
	if len(patch) > 0 {
		cfg, why := pref.patch_settings_at(st.dir, patch, &st.current, profile_settings(e))
		if why != "" {settings_report(st, why, true); return false}
		// Keep the live settings we actually applied, then reload any unrelated
		// change saved by a second client while this dialog was open.
		install_preferences(e, &st.draft)
		if cfg != st.current {st.version = {}}
	}
	done = true
	if audio_change && !midi_change {
		if !e.device {midi_disconnect(e)} else if !e.midi.input.active {settings_reconnect(e)}
	}
	st.reconnect, st.reconnect_input = false, false
	notice(e, "Settings applied")
	return true
}
