// Private executable mode. No document, automation, MIDI or audio objects
// travel here. One isolated process owns one inactive plug-in and SDL loop.
package pluginwindow

import m "../monitor"
import host "../pluginhost"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:time"
import s "vendor:sdl3"

@(private)
FIXTURE :: #config(SIG_WINDOW_FIXTURE, false)

run :: proc(args: []string) -> int {
	if len(args) != 5 && len(args) != 6 {return 2}
	if (args[1] != "clap" && args[1] != "vst3") ||
	   !os.is_absolute_path(args[2]) ||
	   args[3] == "" ||
	   len(args[3]) > 1024 ||
	   !os.is_absolute_path(args[4]) {return 2}
	input := args[5] if len(args) == 6 else ""
	if input != "" && !os.is_absolute_path(input) {return 2}
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	region, ok := m.attach(args[0])
	if !ok {return 2}
	defer m.close(&region)
	p := region.page
	if sync.atomic_load(&p.phase) != .Opening ||
	   sync.atomic_load(&p.window) != .Requested {return 2}
	sync.atomic_store(&p.window, .Attached)
	started := time.tick_now()
	for sync.atomic_load(&p.window) != .Authorized {
		if time.tick_since(started) > 5 * time.Second || sync.atomic_load(&p.stop) {return 2}
		time.sleep(8 * time.Millisecond)
	}
	captured, why := edit(p, args[1], args[2], args[3], args[4], input)
	if why != "" {m.fail(p, why); return 1}
	sync.atomic_store(&p.phase, m.Phase.Captured if captured else m.Phase.Stopped)
	return 0
}

@(private)
resize :: proc "c" (owner: rawptr, w, h: u32) -> bool {
	if w == 0 || h == 0 || w > 8192 || h > 8192 {return false}
	window := (^s.Window)(owner)
	tw, th := i32(w), i32(h)
	when ODIN_OS == .Windows && !FIXTURE {
		// VST3 HWND views report physical pixels. On Windows SDL3 window coords
		// are physical pixels whenever pixel density is 1.0; only divide if SDL3
		// reports a >1.0 pixel-to-point density so HiDPI Windows monitors never
		// clip Kontakt 8 or Serum 2.
		density := s.GetWindowPixelDensity(window)
		if density > 1.01 {
			tw = max(i32(160), i32(f32(w) / density + 0.5))
			th = max(i32(120), i32(f32(h) / density + 0.5))
		}
	}
	return s.SetWindowSize(window, tw, th)
}

@(private)
edit :: proc(p: ^m.Page, format, path, id, output, input: string) -> (bool, string) {
	if sync.atomic_load(&p.stop) {return false, ""}
	com_owned := com_init()
	defer com_uninit(com_owned)
	when FIXTURE {
		s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	} else when ODIN_OS == .Linux {
		// Choose XWayland where available. Never hand a Wayland surface
		// to a plug-in expecting a numeric X11 window.
		if _, available := os.lookup_env("DISPLAY", context.allocator); available {
			s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "x11", .DEFAULT)
		}
	}
	if !s.Init({.VIDEO}) {return false, "cannot start plug-in video display"}
	defer s.Quit()
	when ODIN_OS == .Linux && !FIXTURE {
		if string(s.GetCurrentVideoDriver()) !=
		   "x11" {return false, "Plug-in editors need X11 or XWayland"}
	}
	flags := s.WindowFlags{.HIDDEN, .HIGH_PIXEL_DENSITY}
	when !FIXTURE {
		flags += {.RESIZABLE}
	}
	window := s.CreateWindow("Sig · Plug-in editor", 480, 320, flags)
	if window == nil {return false, "cannot create plug-in window"}
	defer s.DestroyWindow(window)
	props := s.GetWindowProperties(window)
	if props == 0 {return false, "cannot read native plug-in window properties"}
	parent: rawptr
	when FIXTURE {
		parent = window
		when ODIN_OS == .Darwin {
			parent = fixture_view()
			defer release_fixture_view(parent)
		}
	} else when ODIN_OS == .Darwin {
		parent = content_view(s.GetPointerProperty(props, s.PROP_WINDOW_COCOA_WINDOW_POINTER, nil))
	} else when ODIN_OS == .Windows {
		parent = s.GetPointerProperty(props, s.PROP_WINDOW_WIN32_HWND_POINTER, nil)
	} else when ODIN_OS == .Linux {
		parent = rawptr(uintptr(s.GetNumberProperty(props, s.PROP_WINDOW_X11_WINDOW_NUMBER, 0)))
	}
	if parent == nil {return false, "unsupported native plug-in window"}
	controls: [m.MAX_PARAMS]host.Setting
	for c, i in p.initial[:p.initial_count] {controls[i] = {c.id, c.value}}
	if sync.atomic_load(&p.stop) {return false, ""}
	scale := f64(s.GetWindowDisplayScale(window))
	e, why := host.open_editor(
		format,
		path,
		id,
		input,
		controls[:p.initial_count],
		parent,
		window,
		resize,
		scale,
	)
	if why != "" {return false, why}
	defer host.close(e.instance)
	defer host.deactivate_live_editor(&e)
	if sync.atomic_load(&p.stop) {return false, ""}
	// Plug-ins can resize or close their editor while attaching.
	// Service those requests before the first visible frame.
	if closed, problem := host.service_editor(&e, 0); closed || problem != "" {
		return false, problem
	}
	if sync.atomic_load(&p.stop) {return false, ""}
	s.SetWindowTitle(
		window,
		fmt.ctprintf("%s · Close window to keep changes in Sig", e.instance.info.name),
	)
	live_audio := false
	keys: m.Keys
	notes: [m.MAX_NOTES]m.Note
	events: [m.MAX_LIVE_EVENTS]host.Event
	silence := new([2][m.BLOCK]f32)
	samples := new([2][m.BLOCK]f32)
	live_in: [2][]f32
	if e.instance.info.has_audio_input {live_in = {silence[0][:], silence[1][:]}}
	live_out := [2][]f32{samples[0][:], samples[1][:]}
	live_frame := 0
	live_head: u32
	live_primed := false
	live_lead := u32(clamp(p.lead, m.BLOCK, m.CAPACITY - m.BLOCK))
	live_tempo := f64(p.tempo_milli if p.tempo_milli >= 20_000 else 120_000) / 1000.0
	when !FIXTURE {
		if !s.ShowWindow(window) {return false, "cannot show plug-in window"}
		_ = s.RaiseWindow(window)
		if e.instance.info.has_note_input && p.lead >= m.BLOCK {
			if host.activate_live_editor(&e, m.RATE, m.BLOCK) == "" {
				live_audio = true
			}
		}
	} else {
		// Both synthetic editors request this size while attaching.
		w, h: i32
		if !s.GetWindowSize(window, &w, &h) || w != 512 || h != 256 {
			return false, "incorrect initial fixture window size"
		}
	}
	sync.atomic_store(&p.window, .Shown)
	heart := sync.atomic_load(&p.heart)
	started, beat := time.tick_now(), time.tick_now()
	for {
		now := sync.atomic_load(&p.heart)
		if now != heart {heart, beat = now, time.tick_now()}
		if time.tick_since(beat) > 5 * time.Second {return false, "plug-in editor lost its owner"}
		sync.atomic_add(&p.progress, 1)
		ev: s.Event
		for i := 0; i < 64 && s.PollEvent(&ev); i += 1 {
			if ev.type == .QUIT || ev.type == .WINDOW_CLOSE_REQUESTED {
				when FIXTURE {
					return false, ""
				} else {
					host.deactivate_live_editor(&e)
					if err := host.save_editor(&e, output); err != "" {return false, err}
					return true, ""
				}
			}
			if ev.type == .WINDOW_DISPLAY_SCALE_CHANGED {
				host.scale_editor(&e, f64(s.GetWindowDisplayScale(window)))
			}
		}
		closed, problem := host.service_editor(
			&e,
			u64(time.tick_since(started) / time.Millisecond),
		)
		if closed || problem != "" {return false, problem}
		when !FIXTURE {
			if live_audio {
				blocks := 0
				for blocks < 8 {
					depth := live_head - sync.atomic_load(&p.read)
					if depth > m.CAPACITY {
						live_audio = false
						host.deactivate_live_editor(&e)
						break
					}
					if depth >= live_lead {
						if !live_primed {
							sync.atomic_store(&p.phase, .Playing)
							live_primed = true
						}
						break
					}
					count := m.notes(&keys, p, &notes)
					gestures := m.gestures(&keys)
					packet := editor_live_events(notes[:count], gestures, &events)
					if host.process_editor_audio(
						   &e,
						   live_in,
						   live_out,
						   packet,
						   live_frame,
						   live_tempo,
					   ) !=
					   "" {
						live_audio = false
						host.deactivate_live_editor(&e)
						break
					}
					at := live_head & (m.CAPACITY - 1)
					for &dest, idx in p.samples[at:at + m.BLOCK] {
						dest = {samples[0][idx], samples[1][idx]}
					}
					live_head += m.BLOCK
					live_frame += m.BLOCK
					sync.atomic_store(&p.write, live_head)
					blocks += 1
				}
				if live_audio &&
				   !live_primed &&
				   live_head - sync.atomic_load(&p.read) >= live_lead {
					sync.atomic_store(&p.phase, .Playing)
					live_primed = true
				}
			}
		}
		if sync.atomic_load(&p.stop) {
			if !p.capture {return false, ""}
			host.deactivate_live_editor(&e)
			if err := host.save_editor(&e, output); err != "" {return false, err}
			return true, ""
		}
		time.sleep(1 * time.Millisecond if live_audio else 8 * time.Millisecond)
	}
}

@(private)
editor_live_events :: proc(
	notes: []m.Note,
	gestures: []m.Gesture,
	events: ^[m.MAX_LIVE_EVENTS]host.Event,
) -> []host.Event {
	i, j := 0, 0
	for i < len(notes) || j < len(gestures) {
		if j < len(gestures) && gestures[j].before == i {
			g := gestures[j]
			events[i + j] = {
				offset = g.offset,
				midi   = g.msg,
			}
			j += 1
		} else {
			n := notes[i]
			events[i + j] = {
				offset   = n.offset,
				note_id  = n.id,
				key      = n.pitch,
				velocity = n.velocity,
				channel  = n.channel & 15,
			}
			i += 1
		}
	}
	return events[:i + j]
}
