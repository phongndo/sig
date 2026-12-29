package main

import bridge "../../src/monitor"

import "../../src/audio"
import "../../src/midiin"
import "../../src/model"
import "core:fmt"
import "core:sync"
import s "vendor:sdl3"

// Opening the chooser enumerates ports. Nothing starts automatically. The
// stable Input and controller pointers live until their owners have joined.
Midi_Device :: struct {
	input:                   midiin.Input,
	wheel:                   ^Take_Wheel,
	take_points:             []model.Tempo_Point,
	devices:                 []midiin.Device,
	menu:                    bool,
	selected, cursor, first: int,
	// Do not retry a failed sample load on every frame.
	revision, row:           int,
	bound:                   bool,
	// Align audio-frame timestamps to the take's monotonic nanosecond clock.
	anchored:                bool,
	anchor_ns:               u64,
	anchor_frame:            int,
	awaiting_panic:          bool,
}

Midi_Command :: enum {
	Menu,
	Panic,
	Off,
	Select,
	Rescan,
	Dismiss,
	Prev,
	Next,
	None,
}

@(private = "file")
MIDI_PAGE :: 8

@(private = "file")
MIDI_MASK :: s.Keycode(0x80000000)

midi_code :: proc(code: s.Keycode) -> bool {return code & MIDI_MASK != 0}

midi_init :: proc(e: ^Editor) {
	if e.rt.controller == nil {e.rt.controller = new(audio.Controller)}
}

@(private)
midi_sink :: proc "contextless" (data: rawptr, msg: u32, stamp_ms := u32(0)) {
	rt := (^Playback)(data)
	// Capture the route before deciding whether this belongs to the sampler.
	epoch := audio.controller_route(rt.controller)
	if !bridge.midi(&rt.monitor, msg, stamp_ms) &&
	   (msg & 0xf0 == 0xe0 || !midiin.expression(msg)) {
		audio.controller_push_at(rt.controller, msg, epoch, stamp_ms)
	}
}

@(private = "file")
free_midi_devices :: proc(d: ^Midi_Device) {
	for item in d.devices {delete(item.name); delete(item.backend)}
	delete(d.devices)
	d.devices = nil
}

// Device shutdown occurs after the last audio block. Stop the MIDI producer
// before reclaiming either the event rings or their sample banks.
midi_close :: proc(e: ^Editor) {
	d := &e.midi
	if d.input.active {midiin.close(&d.input)}
	free_midi_devices(d)
	if d.wheel != nil {e.take.wheel = nil; free(d.wheel)}
	delete(d.take_points)
	e.take.points = nil
	d^ = {}
	if e.rt.controller != nil {
		audio.destroy_controller(e.rt.controller)
		free(e.rt.controller)
		e.rt.controller = nil
	}
}

@(private = "file")
midi_finish_notes :: proc(e: ^Editor, tick, tempo: int, playing: bool, now: u64) {
	for &held in e.take.held {
		if held.active && midi_code(held.code) {
			finalize_held_hit(&e.take, &held, tick, tempo, playing, now)
		}
	}
}

@(private = "file")
midi_capture :: proc(e: ^Editor, ev: ^audio.Performance) {
	d := &e.midi
	if ev.key < 0 {d.awaiting_panic = false}
	if d.awaiting_panic || !d.input.active || e.current == nil {return}
	p := e.current.project
	tempo := ev.tempo_milli if ev.tempo_milli > 0 else p.tempo_milli
	if !d.anchored {
		// Backdate a buffered first event so a UI stall cannot shift the
		// entire MIDI performance relative to the computer keyboard.
		lag := max(0, sync.atomic_load(&e.rt.controller.clock) - ev.clock)
		lag_ns := u64(i128(lag) * 1_000_000_000 / RATE)
		now := s.GetTicksNS()
		d.anchor_frame, d.anchor_ns, d.anchored = ev.clock, now - min(now, lag_ns), true
	}
	ns := d.anchor_ns + u64(i128(max(0, ev.clock - d.anchor_frame)) * 1_000_000_000 / RATE)
	// Timestamped events carry only values. The audible plan may already
	// have retired before this UI drain. Never reinterpret an old attack
	// through its replacement, but always deliver releases and panic.
	tempo_id := ev.tempo_id
	tick := ev.tick
	if !ev.mapped {
		if ev.tempo_milli > 0 {tick = model.tick_at_frame(ev.frame, tempo, RATE)} else {
			tick = model.tick_at_frame(ev.frame, model.clock(p), RATE)
			tempo_id = take_tempo_id(e)
		}
	}
	release_tick := tick if tempo_id == e.take.tempo_id else -1
	if ev.key < 0 {
		midi_finish_notes(e, release_tick, tempo, ev.playing, ns)
		if ev.dropped {notice(e, "MIDI queue full · take may be incomplete", true)}
		return
	}
	if ev.channel < 0 || ev.channel >= 16 {return}
	if ev.moved {
		if tempo_id != e.take.tempo_id {return}
		if ev.dropped {
			take_wheel_gap(&e.take)
			notice(e, "MIDI queue full · wheel capture incomplete", true)
		} else {
			remember_wheel(
				&e.take,
				u8(ev.channel + 1),
				ev.wheel,
				release_tick,
				tempo,
				ev.playing,
				ns,
			)
		}
		return
	}
	// Channels may simultaneously hold the same key. Use the high bit that
	// SDL leaves unused to keep their bindings distinct from laptop keys.
	code := MIDI_MASK | s.Keycode(ev.channel * 128 + ev.key)
	if ev.velocity == 0 {
		release_held_hit(&e.take, code, release_tick, tempo, ev.playing, ns)
	} else if ev.size >= 0 && ev.size <= len(ev.sample) {
		id := string(ev.sample[:ev.size])
		// An unbound controller never emits attacks. A zero-length ID
		// identifies the temporary Keys bank until the user keeps a take.
		if id == "" && ev.source == .Keys || id != "" && model.index(p.samples, id) >= 0 {
			if tempo_id != take_tempo_id(e) {
				notice(e, "Tempo changed before MIDI capture · play the take again", true)
				return
			}
			take_start_clock(e, tempo_id)
			if ev.source == .Keys && d.wheel == nil {d.wheel = new(Take_Wheel)}
			remember_held(
				&e.take,
				code,
				id,
				ev.key,
				tick,
				tempo,
				ev.playing,
				ns,
				ev.velocity,
				ev.source,
				d.wheel,
				u8(ev.channel + 1) if ev.source == .Keys else 0,
				ev.wheel,
			)
		}
	}
}

@(private)
drain_midi :: proc(e: ^Editor) -> bool {
	for i in 0 ..< audio.CONTROLLER_CAPTURE_CAP {
		event, ok := audio.next_performance(e.rt.controller)
		if !ok {return i > 0}
		midi_capture(e, &event)
	}
	return true
}

@(private)
midi_disconnect :: proc(e: ^Editor) {
	d := &e.midi
	if !d.input.active {return}
	midiin.close(&d.input)
	monitor_panic(e)
	// Discard queued events, then require a block-boundary panic acknowledgement
	// before recording a newly opened source into this or a different project.
	drain_midi(e)
	d.awaiting_panic = true
	audio.controller_panic(e.rt.controller)
	_ = audio.bind_controller(e.rt.controller, "", "", RATE, 0, 0)
	d.bound, d.anchored = false, false
	if e.current != nil {
		tempo := e.current.project.tempo_milli
		tick := take_release_tick(e)
		midi_finish_notes(e, tick, tempo, transport_running(&e.rt), s.GetTicksNS())
	}
}

midi_reset :: proc(e: ^Editor) {
	midi_disconnect(e)
	e.midi.menu = false
	free_midi_devices(&e.midi)
}

// UI only, after joining the audio consumer. Preserve already sounded
// notes in the take, then stop the producer if there is no replacement
// output. Settings can reconnect the saved port once audio is running.
@(private)
midi_output_quiet :: proc(e: ^Editor, disconnect: bool) {
	p := e.rt.controller
	if p == nil {return}
	drain_midi(e)
	if disconnect {midi_disconnect(e)}
	audio.controller_panic(p)
	// Consume the panic and finish the five-millisecond release locally.
	// There may never be another callback on this endpoint.
	discard: [RATE / 200][2]f32
	audio.controller_mix(p, discard[:], e.rt.frame, false)
	drain_midi(e)
	e.midi.anchored = false
}

// A paused output switch keeps its current MIDI port. Drop any events
// received while the new device was opening, up to the first callback.
// This also covers a failed switch that reopens the previous endpoint.
@(private)
midi_before_output_start :: proc(e: ^Editor) {
	p := e.rt.controller
	if p != nil &&
	   (e.midi.input.active ||
			   sync.atomic_load(&p.event_write) != sync.atomic_load(&p.event_read)) {
		e.midi.awaiting_panic = true
		audio.controller_panic(p)
	}
}

// Called only by the UI. Device events bypass the UI on their way to audio.
// The UI consumes what the controller actually sounded, including sustain.
midi_tick :: proc(e: ^Editor) -> bool {
	d := &e.midi
	if !d.input.active && !d.awaiting_panic {return false}
	changed := drain_midi(e)
	if !d.input.active {return changed}
	if !midiin.running(&d.input) {
		notice(e, fmt.tprintf("MIDI disconnected · %s", midiin.error(&d.input)), true)
		midi_disconnect(e)
		return true
	}
	// Monitor input has its own routing and transcript. Rebinding here
	// would decode the newly printed WAV for an unused sampler bank.
	if e.current == nil || sync.atomic_load(&e.rt.monitor.current) != nil {return changed}
	if d.bound && d.row == e.grid.row && d.revision == e.current.revision {return changed}
	d.row, d.revision, d.bound = e.grid.row, e.current.revision, true
	sample := keyboard_source(e)
	err := audio.bind_controller(
		e.rt.controller,
		e.root,
		sample.id,
		RATE,
		sample.loop_start,
		sample.loop_end,
		sample.kind,
	)
	if err == "" {return true}
	if err == audio.CONTROLLER_BANK_BUSY {d.bound = false} else {notice(e, err, true)}
	_ = audio.bind_controller(e.rt.controller, "", "", RATE, 0, 0)
	return true
}

@(private)
midi_scan :: proc(e: ^Editor) {
	d := &e.midi
	if d.input.active {return}
	free_midi_devices(d)
	d.first, d.cursor = 0, 0
	why: string
	d.devices, why = midiin.devices()
	if why != "" {notice(e, why, true)}
}

@(private)
midi_select :: proc(e: ^Editor, row: int) {
	d := &e.midi
	if !d.menu || row < 0 || row >= len(d.devices) {return}
	d.menu = false
	if !e.device || e.rt.controller == nil {
		notice(e, "Connect an audio output before enabling MIDI", true)
		return
	}
	if d.input.active && d.selected == row {return}
	midi_disconnect(e)
	port := &d.devices[row]
	if err := midiin.open(&d.input, port.id, midi_sink, &e.rt, port); err != "" {
		notice(e, err, true)
		return
	}
	d.selected = row
	notice(e, fmt.tprintf("MIDI · %s   ·   Keep take to save notes", port.name))
	midi_tick(e)
}

@(private = "file")
midi_move :: proc(d: ^Midi_Device, delta: int) {
	d.cursor = clamp(d.cursor + delta, 0, max(0, len(d.devices) - 1))
	if abs(delta) == MIDI_PAGE {
		d.first = clamp(d.first + delta, 0, max(0, len(d.devices) - MIDI_PAGE))
	}
	d.first = clamp(d.first, max(0, d.cursor - MIDI_PAGE + 1), d.cursor)
}

midi_action :: proc(e: ^Editor, a: Action) {
	d := &e.midi
	switch Midi_Command(a.delta) {
	case .Menu:
		d.menu = !d.menu
		if d.menu {
			browser_blur(e)
			if d.input.active {d.cursor = d.selected; midi_move(d, 0)} else {midi_scan(e)}
		}
	case .Panic:
		monitor_panic(e)
		audio.controller_panic(e.rt.controller)
		notice(e, "Released MIDI notes")
		d.menu = false
	case .Off:
		drain_midi(e)
		midi_disconnect(e)
		notice(e, "MIDI input off")
		d.menu = false
	case .Select:
		midi_select(e, a.row)
	case .Rescan:
		if d.menu {midi_scan(e)}
	case .Dismiss:
		d.menu = false
	case .Prev:
		midi_move(d, -MIDI_PAGE)
	case .Next:
		midi_move(d, MIDI_PAGE)
	case .None:
	}
}

midi_key :: proc(e: ^Editor, event: s.KeyboardEvent) -> bool {
	d := &e.midi
	if !d.menu {return false}
	switch event.key {
	case s.K_UP, s.K_DOWN:
		midi_move(d, -1 if event.key == s.K_UP else 1)
	case s.K_PAGEUP, s.K_PAGEDOWN:
		midi_move(d, -MIDI_PAGE if event.key == s.K_PAGEUP else MIDI_PAGE)
	case s.K_ESCAPE:
		d.menu = false
	case s.K_RETURN, s.K_KP_ENTER:
		if !event.repeat {midi_select(e, d.cursor)}
	case s.K_R:
		if !event.repeat {midi_scan(e)}
	case s.K_P, s.K_O:
		if d.input.active && !event.repeat {
			command := Midi_Command.Panic if event.key == s.K_P else Midi_Command.Off
			midi_action(e, {op = .MidiDevice, delta = int(command)})
		}
	}
	return true
}

// The overlay owns pointer hits while visible, including empty space, so
// dismissing it never edits an underlying clip.
draw_midi_menu :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	d := &e.midi
	if !d.menu {return}
	n := len(d.devices)
	h := 132 + 30 * clamp(n, 1, MIDI_PAGE)
	r := Box{(c.w - 418) / 2, (c.h - h) / 2, 418, h}
	shade(c, Box{0, 0, c.w, c.h}, c.theme.bg, 48)
	fill(c, r, c.theme.strip)
	outline(c, r, c.theme.rule)
	a^ = {
		op    = .MidiDevice,
		delta = int(Midi_Command.None if over(c, r) else Midi_Command.Dismiss),
	}
	x, y := r.x + 12, r.y + 6
	icon(c, {x, y, 24, 28}, .Piano, c.theme.accent)
	label(c, {x + 30, y, 250, 28}, "MIDI input", c.theme.fg, .Title)
	if tool(c, {r.x + r.w - 35, y, 25, 28}, .Close) {a.delta = int(Midi_Command.Dismiss)}
	label(
		c,
		{x + 3, y + 28, 390, 22},
		"Play the selected sample. Keep take saves the last notes.",
		c.theme.dim,
		.Caption,
	)
	y += 56
	if n == 0 {
		label(c, {x, y, 394, 30}, "No MIDI inputs found", c.theme.soft, .Body, true)
	}
	for row in d.first ..< min(n, d.first + MIDI_PAGE) {
		dev := d.devices[row]
		b := Box{x, y + (row - d.first) * 30, 394, 29}
		hot, on := over(c, b), d.input.active && d.selected == row
		fill(c, b, c.theme.hover if hot else (c.theme.focus if d.cursor == row else c.theme.panel))
		if d.cursor == row {fill(c, {x, b.y + 1, 2, 27}, c.theme.accent)}
		if on {icon(c, {x + 4, b.y, 24, 29}, .Check, c.theme.positive)}
		label(c, {x + 31, b.y, 250, 29}, dev.name, c.theme.fg, .Body)
		label(c, {x + 286, b.y, 104, 29}, dev.backend, c.theme.soft, .Small, true)
		if hot {a.delta = int(Midi_Command.Select); a.row = row}
	}
	y = r.y + r.h - 68
	if n > MIDI_PAGE {
		if tool(c, {x, y, 24, 24}, .Left, false, d.first > 0) {a.delta = int(Midi_Command.Prev)}
		label(
			c,
			{x + 27, y, 95, 24},
			fmt.tprintf("%d–%d / %d", d.first + 1, min(n, d.first + MIDI_PAGE), n),
			c.theme.dim,
			.Small,
			true,
		)
		if tool(
			c,
			{x + 124, y, 24, 24},
			.Right,
			false,
			d.first + MIDI_PAGE < n,
		) {a.delta = int(Midi_Command.Next)}
	}
	label(
		c,
		{x + 158, y, 236, 24},
		"↑ ↓   Select     Enter   Connect     Esc   Close",
		c.theme.soft,
		.Small,
		true,
	)
	y += 30
	active := d.input.active
	if sound_button(
		c,
		{x, y, 108, 27},
		.Redo,
		"Rescan",
		!active,
	) {a.delta = int(Midi_Command.Rescan)}
	if sound_button(
		c,
		{x + 153, y, 108, 27},
		.Stop,
		"Panic",
		active,
	) {a.delta = int(Midi_Command.Panic)}
	if sound_button(
		c,
		{x + 269, y, 125, 27},
		.Power,
		"Input off",
		active,
	) {a.delta = int(Midi_Command.Off)}
}
