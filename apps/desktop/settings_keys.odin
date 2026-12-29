package main

import pref "../../src/preferences"
import ws "../../src/workspace"
import s "vendor:sdl3"

// A single tab stop per group of choices. Lists and sliders are adjusted
// with the same keys as a segmented control. All edits reuse the click path.
Settings_Field :: struct {
	cmd:  Settings_Cmd,
	slot: int,
}

@(private, rodata)
SETTINGS_FIELDS := [Settings_Page][6]Settings_Field {
	.Audio      = {{.Output, 0}, {.Rescan, 0}, {.Frames, 0}, {.Preview, 0}, {.Reset, 0}, {}},
	.MIDI       = {{.Input, 0}, {.Rescan, 0}, {.Panic, 0}, {.Reset, 0}, {}, {}},
	.Recording  = {
		{.CaptureDevice, 0},
		{.Rescan, 0},
		{.CaptureChannel, 0},
		{.CaptureCountIn, 0},
		{.CaptureOffset, 0},
		{.Reset, 0},
	},
	.Editing    = {
		{.Snap, 0},
		{.Velocity, 0},
		{.Guides, 0},
		{.Follow, 0},
		{.WheelGlide, 0},
		{.Reset, 0},
	},
	.Shortcuts  = {},
	.Appearance = {{.Theme, 0}, {.Custom, 0}, {.Reset, 0}, {}, {}, {}},
	.Workspace  = {{.Layout, 0}, {.Manage, 0}, {.Reset, 0}, {}, {}, {}},
	.Locations  = {{.Folder, 0}, {.Folder, 1}, {.Launch, 0}, {.Reset, 0}, {}, {}},
}

settings_terms :: proc(field: Settings_Field) -> string {
	#partial switch field.cmd {
	case .Output:
		return "output device driver headphones speakers sound sample rate hardware offline"
	case .Frames:
		return "engine block buffer size frames latency delay period"
	case .Preview:
		return "preview volume level audition gain"
	case .CaptureDevice:
		return "microphone input device recording source"
	case .CaptureChannel:
		return "mono stereo left right channel 1 2"
	case .CaptureCountIn:
		return(
			"count-in count in countin bars click metronome pre-roll preroll recording_count_in_bars" \
		)
	case .CaptureOffset:
		return(
			"recording offset latency correction compensation delay frames alignment earlier later" \
		)
	case .Input:
		return "input keyboard port sustain device notes"
	case .Rescan:
		return "refresh rescan devices"
	case .Panic:
		return "release panic all notes off stuck"
	case .Launch:
		return "on launch startup last resume recent project sketchpad example demo"
	case .Snap:
		return "timeline arrangement clip snapping grid quantization"
	case .Velocity:
		return "default new note velocity step sequencer roll"
	case .Guides:
		return "piano roll guides ghost notes"
	case .Follow:
		return "arrangement playhead follow playback"
	case .WheelGlide:
		return "mouse wheel glide wheel_glide scrolling momentum speed motion palette trackpad"
	case .Theme:
		return "presets dark light studio graphite fjord violet paper"
	case .Custom:
		return "custom edit accent contrast meters tracks playhead"
	case .Layout:
		return "presets studio arrange mix mixer compose"
	case .Manage:
		return "manage saved name"
	case .Folder:
		return(
			"library shared samples storage wav" if field.slot == 0 else "plug-ins plugins vst vst3 clap" \
		)
	case .Reset:
		return "reset section"
	}
	return ""
}

settings_field_enabled :: proc(e: ^Editor, field: Settings_Field) -> bool {
	#partial switch field.cmd {
	case .Page:
		return false
	case .Rescan:
		if e.settings.page == .Recording {return e.settings.capture.scan == nil}
		return e.settings.page == .Audio || !e.midi.input.active
	case .Panic:
		return e.rt.controller != nil && e.midi.input.active
	case .Folder:
		return !e.settings.locations[field.slot].override
	}
	return true
}

settings_focus_step :: proc(e: ^Editor, dir: int) {
	st := &e.settings
	fields := SETTINGS_FIELDS[st.page]
	i := -1 if dir > 0 else 0
	if st.focus.cmd != .Page {
		for f, j in fields {
			if f == st.focus {i = j; break}
		}
	}
	for _ in 0 ..< len(fields) {
		i = (i + dir + len(fields)) % len(fields)
		if settings_field_enabled(e, fields[i]) {
			st.focus = fields[i]
			return
		}
	}
	st.focus = {}
}

// Return the selected group's zero-based position and its size.
// The first item of a device list is its disconnected state.
settings_choice :: proc(e: ^Editor, cmd: Settings_Cmd) -> (int, int) {
	st := &e.settings
	d := &st.draft
	#partial switch cmd {
	case .Output:
		name := pref.get(d, "audio_output")
		count := max(1, e.outputs.count) + 1
		if name == AUDIO_OFFLINE {return 0, count}
		if name == "" {return 1, count}
		return output_match(&e.outputs, name) + 1, count
	case .CaptureDevice:
		return capture_index(&st.capture.draft.source, st.capture.list), len(st.capture.list) + 1
	case .CaptureChannel:
		return int(st.capture.draft.channel), len(Capture_Channel)
	case .CaptureCountIn:
		return d.recording_count_in_bars, 3
	case .CaptureOffset:
		return d.recording_offset_frames + pref.MAX_RECORDING_OFFSET,
			2 * pref.MAX_RECORDING_OFFSET + 1
	case .Input:
		name := pref.get(d, "midi_input")
		for device, i in e.midi.devices {
			if device.name == name {return i + 1, len(e.midi.devices) + 1}
		}
		return 0, len(e.midi.devices) + 1
	case .Frames:
		for value, i in AUDIO_PERIODS {
			if value == d.buffer_frames {return i, len(AUDIO_PERIODS)}
		}
	case .Launch:
		for value, i in LAUNCH_NAMES {
			if value == pref.get(d, "on_launch") {return i, len(LAUNCH_NAMES)}
		}
	case .Snap:
		for value, i in SNAP_NAMES {
			if value == pref.get(d, "clip_snap") {return i, len(SNAP_NAMES)}
		}
	case .Theme:
		for i in 0 ..< pref.THEME_COUNT {
			if pref.theme_preset(i) == st.theme {return i, pref.THEME_COUNT}
		}
		return -1, pref.THEME_COUNT
	case .Layout:
		if st.layout_changed {return int(st.workspace), len(ws.Preset)}
		for id in ws.Preset {
			if layout_title(&e.space) == ws.preset_name(id) {return int(id), len(ws.Preset)}
		}
		return -1, len(ws.Preset)
	case .Velocity:
		return d.new_velocity - 1, 127
	case .Preview:
		return d.preview_gain_db + 60, 61
	case .Guides:
		return int(d.show_guides), 2
	case .Follow:
		return int(d.follow_playhead), 2
	case .WheelGlide:
		return int(d.wheel_glide), len(pref.Wheel_Glide)
	}
	return 0, 0
}

settings_step_value :: proc(e: ^Editor, event: s.KeyboardEvent) {
	st := &e.settings
	cmd := st.focus.cmd
	current, n := settings_choice(e, cmd)
	if n == 0 {return}
	step := 1
	if (cmd == .Velocity || cmd == .Preview) && event.mod & s.KMOD_SHIFT != {} {step = 10}
	if cmd == .CaptureOffset && event.mod & s.KMOD_SHIFT != {} {step = RATE / 1000}
	next := current
	switch event.key {
	case s.K_LEFT:
		next -= step
	case s.K_RIGHT:
		next += step
	case s.K_HOME:
		next = 0
	case s.K_END:
		next = n - 1
	}
	next = clamp(next, 0, n - 1)
	value := next
	#partial switch cmd {
	case .Frames:
		periods := AUDIO_PERIODS
		value = periods[next]
	case .Preview:
		value -= 60
	case .CaptureOffset:
		value -= pref.MAX_RECORDING_OFFSET
	case .Velocity:
		value += 1
	case .Output:
		rows_reveal(settings_list(e, {}, .Audio), next)
		value -= 1
	case .CaptureDevice:
		rows_reveal(settings_list(e, {}, .Recording), next)
	case .Input:
		rows_reveal(settings_list(e, {}, .MIDI), next)
		value -= 1
	}
	if current != next {settings_action(e, settings_option(cmd, value))}
}

settings_field_key :: proc(e: ^Editor, event: s.KeyboardEvent) -> bool {
	st := &e.settings
	field := st.focus
	switch event.key {
	case s.K_UP, s.K_DOWN:
		settings_focus_step(e, 1 if event.key == s.K_DOWN else -1)
		return true
	case s.K_LEFT, s.K_RIGHT, s.K_HOME, s.K_END:
		if field.cmd == .Page {settings_focus_step(e, 1)}
		if settings_field_enabled(e, st.focus) {settings_step_value(e, event)}
		return true
	case s.K_BACKSPACE, s.K_DELETE:
		if field.cmd == .CaptureOffset || field.cmd == .CaptureCountIn {
			settings_action(e, settings_option(field.cmd, 0))
		}
		if field.cmd == .Folder && settings_field_enabled(e, field) {
			settings_action(e, settings_option(.DefaultPath, field.slot))
		}
		return true
	case s.K_SPACE, s.K_RETURN, s.K_KP_ENTER:
		if event.key == s.K_SPACE && transport_running(&e.rt) && st.page == .Audio {return false}
		if !settings_field_enabled(e, field) {return false}
		#partial switch field.cmd {
		case .Guides, .Follow, .Folder, .Reset, .Custom, .Manage, .Rescan, .Panic:
			if !event.repeat {settings_action(e, settings_option(field.cmd, field.slot))}
			return true
		}
	}
	return false
}
