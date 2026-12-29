package main

import "../../src/model"
import bridge "../../src/monitor"
import pref "../../src/preferences"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import s "vendor:sdl3"
import "vendor:sdl3/ttf"

screenshot :: proc(c: ^Canvas, path: string) -> bool {
	if _, err := os.lstat(path, context.temp_allocator); err == nil {
		fmt.eprintln("Screenshot path already exists")
		return false
	}
	image := s.RenderReadPixels(c.renderer, nil)
	if image == nil {return false}
	defer s.DestroySurface(image)
	return s.SavePNG(image, strings.clone_to_cstring(path, context.temp_allocator))
}

run :: proc(
	root, snapshot: string,
	view: View,
	clip: string,
	tick := -1,
	compose := false,
	alternative := "",
	preview := "",
	loudness := false,
	user_home := "",
) -> int {
	e := Editor {
		view      = view,
		bars      = 8,
		base      = 54,
		octave    = 4,
		take_size = 1,
	}
	defer close_editor(&e)
	home := pref.settings_dir()
	defer delete(home)
	hidden := snapshot != ""
	g := initial_profile(&e, hidden, preview, home)
	defer {if g != nil {release_profile(g)}}
	if g == nil {fmt.eprintln(string(e.hint[:e.hint_size])); return 1}
	started_project := launch_project(&e, root, user_home, pref.get(&g.settings, "on_launch"))
	// The explicit command-line path is borrowed. Switches own new paths.
	manifest, borrowed := e.manifest, !e.owned_root
	defer {if borrowed {delete(manifest)}}
	if !started_project {
		fmt.eprintln(string(e.hint[:e.hint_size]))
		return 1
	}

	index := 0
	if clip != "" {
		index = model.index(e.current.project.clips, clip)
		if index < 0 {fmt.eprintln("Unknown clip", clip); return 2}
	}
	if compose {e.roll.expanded = true; e.roll.zoom = 2}
	select_clip(&e, index)
	if hidden {
		s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
		s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	}
	desktop_hints()
	if !s.Init({.VIDEO}) {fmt.eprintln(s.GetError()); return 1}
	defer s.Quit()
	if !ttf.Init() {fmt.eprintln(s.GetError()); return 1}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !open_canvas(
		&c,
		hidden,
	) {fmt.eprintln("Cannot open editor or font.", s.GetError()); return 1}
	bind_profile(&c, &e, g)
	g = nil
	initial_timeline(&e)
	if hidden &&
	   (view != .Steps || compose) {reveal_panel(&e, view_panel(view)); e.roll.expanded = compose}
	s.SetWindowTitle(c.window, fmt.ctprintf("Sig  —  %s", e.current.project.name))
	if hidden {
		dims := [3]int{1440, 900, 1}
		for key, i in ([3]string{"SIG_SNAPSHOT_WIDTH", "SIG_SNAPSHOT_HEIGHT", "SIG_SNAPSHOT_SCALE"}) {
			if value := os.get_env(key, context.temp_allocator); value != "" {
				n, ok := strconv.parse_int(value)
				if !ok {fmt.eprintln("Invalid", key); return 2}
				dims[i] = n
			}
		}
		if dims != ([3]int{1440, 900, 1}) && !configure_snapshot(&c, dims[0], dims[1], dims[2]) {
			fmt.eprintln("Invalid snapshot size or unsupported software renderer")
			return 2
		}
		if alternative != "" {
			e.device = true // drive the callback below without opening a device
			begin_swap(&e)
			compare_sound(&e, model.index(e.current.project.samples, alternative))
			if !e.swap.selected_b || e.swap.silent {
				fmt.eprintln("Choose a playable pattern and a different sample ID")
				return 2
			}
		}
		if tick >= 0 {
			// Prime the exact callback path over the preceding 100 ms so the
			// snapshot can show playback position and measured channel peaks.
			frame := model.frame(tick, model.clock(e.current.project), RATE)
			if e.current.plan == nil || frame <= 0 || frame >= e.current.plan.length {
				fmt.eprintln("Choose a tick inside the playable arrangement")
				return 2
			}
			start := max(0, frame - RATE / 10)
			transport_seek(&e.rt, start)
			transport_play(&e.rt)
			buf: [256][2]f32
			for pos := start;
			    pos < frame;
			    pos += len(buf) {process(&e.rt, buf[:min(frame - pos, len(buf))])}
		}
		if loudness {
			if !can_measure(
				&e,
			) {fmt.eprintln("Choose a playable mix without a sample swap"); return 2}
			measurement_action(&e, .Mix)
			measurement_poll(&e, true)
			if e.measurement == nil || e.measurement.status.error {
				fmt.eprintln(string(e.hint[:e.hint_size]))
				return 1
			}
		}
		if lane := os.get_env("SIG_SNAPSHOT_LANE", context.temp_allocator); lane != "" {
			found := false
			for k in Data_Lane {
				if lane == lane_info(k).kind || k == .Velocity && lane == "velocity" {
					e.roll.data.lane, found = k, true
					break
				}
			}
			if !found ||
			   !active_roll(
					   &e,
				   ) {fmt.eprintln("Choose a piano roll clip and a valid lane"); return 2}
		}
		if axis := os.get_env("SIG_SNAPSHOT_AUTOMATION", context.temp_allocator); axis != "" {
			if !model.valid_automation_parameter(axis) || e.grid.track == nil {
				fmt.eprintln("Choose gain_db or pan and a clip for automation")
				return 2
			}
			automation_dispatch(
				&e,
				automation_action(
					.Pan if axis == "pan" else .Gain,
					model.index(e.current.project.tracks, e.grid.track.id),
				),
			)
		}
		if search := os.get_env("SIG_SNAPSHOT_SEARCH", context.temp_allocator); search != "" {
			palette_open(&e.palette)
			palette_input(&e.palette, search)
		}
		if section := os.get_env("SIG_SNAPSHOT_SETTINGS", context.temp_allocator); section != "" {
			found := false
			for page in Settings_Page {
				if strings.to_lower(SETTING_GROUPS[page].label, context.temp_allocator) ==
				   section {e.settings.page = page; found = true; break}
			}
			if !found {fmt.eprintln("Unknown settings section"); return 2}
			settings_open(&e)
		}
		draw(&c, &e)
		if !screenshot(&c, snapshot) {fmt.eprintln("Could not save PNG.", s.GetError()); return 1}
		return 0
	}

	c.unified = unified_chrome(&c)
	e.window = c.window
	e.writes.enabled = true
	remember_project(&e)
	when WATCH_BUILD {watch_restore(&e)}
	midi_init(&e)
	remote: Remote
	defer remote_close(&remote)
	remote_sync(&remote, &e)
	audio_open(&e, pref.get(&e.settings.current, "audio_output"), e.settings.current.buffer_frames)
	settings_reconnect(&e)
	defer audio_close(&e)
	bar: Native_Bar
	if !native_install(&bar, &e) &&
	   ODIN_OS !=
		   .Linux {fmt.eprintln("Cannot attach the native command menus. Use the command palette with F1.")}
	defer native_release(&bar)

	poll := s.GetTicks() + 250
	when WATCH_BUILD {last_input := s.GetTicks(); started := last_input}
	wait: i32
	pace: Frame_Pace
	metal := ODIN_OS == .Darwin && c.vsync && string(s.GetRendererName(c.renderer)) == "metal"
	animate := true
	prev_dark := dark_background(c.theme.bg)
	for {
		free_all(context.temp_allocator)
		button := 0
		scrolling := false
		start: i64
		if metal {start = i64(s.GetTicksNS())}
		double_click := false
		event: s.Event
		if edit_busy(&e) && e.drag.action.op == .None && !e.rename.active {wait = min(wait, 1)}
		has_event := s.WaitEventTimeout(&event, wait)
		redraw := edit_poll(&e) || animate || wait == 0
		for count := 0; has_event && count < 128; count += 1 {
			when WATCH_BUILD {
				if event.type == .KEY_DOWN ||
				   event.type == .MOUSE_BUTTON_DOWN ||
				   event.type == .MOUSE_WHEEL ||
				   event.type == .PINCH_UPDATE ||
				   event.type == .WINDOW_RESIZED ||
				   event.type == .WINDOW_MOVED {last_input = s.GetTicks()}
			}
			if event.type == bar.event && bar.event != .FIRST {
				e.nav.pending = {}
				invoke_menu(&e, int(event.user.code))
			}
			input := Frame_Input.Wheel if event.type == .MOUSE_WHEEL else Frame_Input.Other
			when ODIN_OS == .Darwin {
				if c.chrome.precise != 0 &&
				   u32(event.type) >= c.chrome.precise &&
				   u32(event.type) < c.chrome.precise + 2 {
					accepted := navigation_wheel(
						&c,
						&e,
						event.wheel,
						s.GetModState(),
						.Contact if u32(event.type) == c.chrome.precise else .Momentum,
					)
					input = .Precise if accepted else .Discarded
					when WATCH_BUILD {if accepted {last_input = s.GetTicks()}}
				}
			}
			scrolling = pace_event(&pace if metal else nil, &redraw, input, event.common.timestamp)
			#partial switch event.type {
			case .QUIT, .WINDOW_CLOSE_REQUESTED:
				return 0
			case .WINDOW_FOCUS_LOST:
				e.file_target = {}
				c.wheel = {}
				monitor_panic(&e)
				navigation_cancel(&e)
				cancel_lists(&e)
				c.pressed = false
				shortcut_panel_blur(&e)
				e.plugin.dragging = false
				browser_blur(&e)
				e.menu = false
				e.signature = {}
				e.tempo = {}
				e.channel = {}
				e.roll.form = {}
				close_commands(&e)
				end_typing(&e)
				cancel_drag(&e)
			case .MOUSE_MOTION:
				c.mx, c.my = int(event.motion.x), int(event.motion.y)
				panel_motion(&c, &e)
			case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
				c.wheel = {}
				// A secondary click cannot take the left pointer's held note.
				if event.button.button == 3 && e.drag.action.op == .Key {break}
				if event.button.button == 1 || event.button.button == 3 {
					c.mx, c.my = int(event.button.x), int(event.button.y)
					button = int(event.button.button)
					c.pressed = event.type == .MOUSE_BUTTON_DOWN
					double_click = event.button.clicks == 2
					if event.type ==
					   .MOUSE_BUTTON_UP {panel_motion(&c, &e); release(&e); button = -1}
				}
			case .MOUSE_WHEEL:
				navigation_wheel(&c, &e, event.wheel, s.GetModState())
			case .PINCH_BEGIN, .PINCH_UPDATE, .PINCH_END:
				c.wheel = {}
				navigation_pinch(&c, &e, event.pinch)
			case .KEY_UP:
				_ = monitor_key(&e, event.key.key, 0, false)
				end_typing_note(&e, event.key.key)
			case .KEY_DOWN:
				e.nav.pending = {}
				wheel_keyboard(&c, &e.palette)
				key_event(&e, event.key)
			case .TEXT_INPUT:
				wheel_keyboard(&c, &e.palette)
				if e.starter.active {starter_text(&e.starter, string(event.text.text))} else if e.settings.active {settings_text(&e, string(event.text.text))} else if e.plugin.active {plugin_text(&e, string(event.text.text))} else if e.space.colors.active {color_text(&e.space.colors, string(event.text.text))} else if e.space.naming {workspace_name(&e.space, string(event.text.text))} else if e.browser.searching {browser_text(&e, string(event.text.text))} else if e.palette.active {if !e.palette.binding {palette_input(&e.palette, string(event.text.text))}} else if e.rename.active {rename_input(&e.rename, string(event.text.text))}
			case .DROP_BEGIN, .DROP_COMPLETE, .WINDOW_MOUSE_LEAVE:
				if event.type == .DROP_BEGIN {c.wheel = {}}
				if event.type == .WINDOW_MOUSE_LEAVE && e.drag.action.op == .Key {
					// Outside the window a platform may not deliver button-up.
					cancel_drag(&e)
					c.pressed = false
				}
				e.file_target = {}
			case .DROP_POSITION, .DROP_FILE:
				if e.starter.active ||
				   e.settings.active ||
				   e.space.colors.active ||
				   picker_open(&e) {e.file_target = {}; break}
				snap, layer := drop_keys()
				x, y := int(event.drop.x), int(event.drop.y)
				if event.type == .DROP_POSITION {
					if !record_busy(&e) {e.file_target = file_target(&e, x, y, snap, layer)}
					break
				}
				plugin_close(&e)
				dismiss_layouts(&e)
				close_commands(&e)
				if e.swap.active {end_swap(&e, true)}
				end_rename(&e, false)
				cancel_drag(&e)
				path := string(event.drop.data)
				if strings.has_suffix(
					strings.trim_suffix(path, "/"),
					".sigproj",
				) {switch_project(&e, path, false)} else if drop_on_convolver(&e, path) {
					// Imported directly into the open Convolver IR!
				} else if !drop_on_timeline(&e, path, x, y, snap, layer) {
					if drop_recording(
						path,
					) {starter_open(&e, .Recording, path)} else {drop(&e, path)}
				}
				e.file_target = {}

			}
			if button != 0 || count == 127 {break}
			has_event = pace_poll(&event, pace, wait)
		}
		now := s.GetTicks()
		if e.drag.action.op == .None && !e.rename.active && button == 0 {
			if kind, path, ok := poll_dialog(); ok {
				redraw = true
				if kind ==
				   .Destination {starter_destination(&e, path)} else if kind == .PluginLoad || kind == .PluginSave {
					plugin_dialog(&e, kind, path)
				} else if path != "" {
					switch kind {
					case .Recording:
						starter_open(&e, .Recording, path)
					case .AudioTrack:
						import_audio(
							&e,
							path,
							frame_to_tick(display_frame(&e), model.clock(e.current.project)),
						)
					case .Sample:
						drop(&e, path)
					case .Midi, .MidiExpression:
						import_score(&e, path, expression = kind == .MidiExpression)
					case .Open, .New:
						switch_project(&e, path, kind == .New)
					case .LibraryDir, .PluginDir:
						settings_folder(&e, kind, path)
					case .PluginLoad, .PluginSave, .Destination:
						unreachable()
					}
				}
			}
			if now >= poll {
				when WATCH_BUILD {if now - started >= 20000 &&
					   now - last_input > 4200 &&
					   watch_handoff(&e) {return WATCH_RELOAD}}
				slot := e.current
				if e.recorder.job == nil && !edit_busy(&e) {refresh(&e, false)}
				redraw = sync_settings(&c, &e) || redraw || slot != e.current
				poll = now + 250
			}
		}
		exporting := e.job.worker != nil
		finish_export(&e, false)
		remote_sync(&remote, &e)
		redraw = browser_tick(&e) || redraw
		redraw = measurement_poll(&e) || redraw
		redraw = audio_poll(&e) || redraw
		redraw = record_poll(&e, now) || redraw
		redraw = capture_picker_poll(&e.settings.capture) || redraw
		redraw = midi_tick(&e) || redraw
		redraw = plugin_poll(&e) || redraw
		redraw = monitor_update(&e) || redraw
		redraw = starter_poll(&e) || redraw
		redraw = remote_poll(&remote, &e) || redraw
		if e.file_target.valid {
			snap, layer := drop_keys()
			redraw = update_file_guide(&e, snap, layer) || redraw
		}
		if !redraw &&
		   !(exporting && e.job.worker == nil) &&
		   sync.atomic_load(&e.rt.peak[0]) == 0 &&
		   sync.atomic_load(&e.rt.peak[1]) == 0 {
			wait = 16
			pace = {}
			continue
		}
		if e.space.colors.loaded {c.theme = e.space.colors.current}
		if dark := dark_background(c.theme.bg);
		   dark != prev_dark {sync_native_appearance(&c, dark); prev_dark = dark}
		native_sync(&bar, &e)
		visible := resize_canvas(&c)
		if !visible {e.nav.pending = {}}
		submit, presented: i64
		if visible {
			c.secondary = button == 3
			action := draw(&c, &e)
			if button > 0 {
				if e.rename.active {end_rename(&e, true)} else if double_click && action.op == .Track && !e.swap.active {
					e.rename = start_rename(e.current.project.tracks[action.row], action.row)
					if !s.StartTextInput(
						c.window,
					) {e.rename = {}; notice(&e, "Text input unavailable", true)}
				} else {panel_press(
						&c,
						&e,
						action,
						button == 3,
						double_click,
						s.GetModState(),
						event.button.timestamp,
					)}
				action = draw(&c, &e)
			}
			set_pointer(&c, &e, action)
			if metal && scrolling {submit = i64(s.GetTicksNS())}
			s.RenderPresent(c.renderer)
			if metal && scrolling {presented = i64(s.GetTicksNS())}
		}
		moving_list :=
			visible &&
			(lists_animating(&e) ||
					e.palette.active && e.palette.viewport.goal != e.palette.viewport.offset)
		if metal && visible && button == 0 && !c.pressed && scrolling {
			pace_display(&pace, c.window)
			pace_present(&pace, start, submit, presented)
		} else {pace = {}}
		animate =
			visible &&
			(moving_list ||
					transport_running(&e.rt) ||
					sync.atomic_load(&e.rt.preview_frame) > 0 ||
					max(e.meters.x, e.meters.y) > 0 ||
					e.level_ui.value > 0 ||
					e.level_ui.channels_active ||
					spectrum_animating(e.rt.scope))
		wait = 16
		if animate {
			wait = 0 if c.vsync else 8
			if pace.shift > 0 {wait = pace_wait(pace, i64(s.GetTicksNS()))}
		}
		if button != 0 {wait = 0}
	}
}

drop_keys :: proc() -> (snap, layer: bool) {
	when ODIN_OS == .Darwin {
		return appkit_drop_keys()
	} else when ODIN_OS == .Windows {
		return windows_drop_keys()
	} else {
		mod := s.GetModState()
		return mod & s.KMOD_SHIFT != {}, mod & s.KMOD_ALT != {}
	}
}

main :: proc() {
	usage :: "Usage   sig-editor [PROJECT.sigproj [--config FILE.lua] [--snapshot FILE.png [steps|roll|compose|mixer|loudness [CLIP_ID [TICK [SWAP_SAMPLE_ID]]]]]]\n        sig-editor PROJECT.sigproj --probe native|64|128|256|512|1024"
	args := os.args
	if len(args) == 2 && args[1] == "--worker-abi" {fmt.println(bridge.worker_abi()); return}
	if len(args) > 1 && args[1] == "--plugin-window" {os.exit(plugin_window_child(args[2:]))}
	preview := ""
	if len(args) >= 4 && args[len(args) - 2] == "--config" {
		preview = args[len(args) - 1]
		args = args[:len(args) - 2]
		if preview == "" || len(args) < 2 {fmt.eprintln(usage); os.exit(2)}
	} else if len(args) >= 4 && args[2] == "--config" {
		preview = args[3]
		if preview == "" {fmt.eprintln(usage); os.exit(2)}
		parsed := make([]string, len(args) - 2)
		copy(parsed, args[:2])
		copy(parsed[2:], args[4:])
		args = parsed
	}
	if len(args) == 4 && args[2] == "--probe" {
		if args[3] == "native" {os.exit(probe(args[1], 0))}
		size, ok := strconv.parse_int(args[3], 10)
		if !ok || !output_period(size) {
			fmt.eprintln("Choose native or a block size of 64, 128, 256, 512 or 1024 frames")
			os.exit(2)
		}
		os.exit(probe(args[1], size))
	}
	if len(args) == 3 && args[1] == "--iconset" {if !write_iconset(args[2]) {os.exit(1)}; return}
	if len(args) == 1 {
		home := os.get_env("HOME", context.temp_allocator)
		when ODIN_OS == .Windows {
			if profile := os.get_env("USERPROFILE", context.temp_allocator);
			   profile != "" {home = profile}
		}
		os.exit(run("", "", .Steps, "", user_home = home))
	}
	if len(args) == 2 && (args[1] == "--help" || args[1] == "-h") {fmt.println(usage); return}
	if len(args) == 2 {os.exit(run(args[1], "", .Steps, "", preview = preview))}
	if (len(args) >= 4 && len(args) <= 8) && args[2] == "--snapshot" {
		view: View
		if len(args) >= 5 {
			switch args[4] {
			case "roll", "compose":
				view = .Roll
			case "mixer", "loudness":
				view = .Mixer
			case "steps":
			case:
				fmt.eprintln(usage); os.exit(2)
			}
		}
		tick := -1
		if len(args) >= 7 {
			value, ok := strconv.parse_int(args[6], 10)
			if !ok || value <= 0 || value > model.MAX_TICK {fmt.eprintln(usage); os.exit(2)}
			tick = value
		}
		os.exit(
			run(
				args[1],
				args[3],
				view,
				args[5] if len(args) >= 6 else "",
				tick,
				len(args) >= 5 && args[4] == "compose",
				args[7] if len(args) == 8 else "",
				preview,
				len(args) >= 5 && args[4] == "loudness",
			),
		)
	}
	fmt.eprintln(usage)
	os.exit(2)
}
