package main

import "../../src/audio"
import "core:fmt"
import "core:strings"
import "core:sync"
import ma "vendor:miniaudio"

AUDIO_PERIODS :: [5]int{64, 128, 256, 512, 1024}
AUDIO_OFFLINE :: "@offline"

@(private)
Output_Item :: struct {
	id:     ma.device_id,
	name:   [ma.MAX_DEVICE_NAME_LENGTH + 1]byte,
	size:   int,
	system: bool,
}

@(private)
Output_Stream :: struct {
	device:                          ma.device,
	rt:                              ^Playback,
	rerouted:                        bool,
	stopped:                         bool,
	// Rerouting can change the native converter and device period. Never
	// query backends from their notification or data callbacks.
	rate, channels, frames, periods: u32,
}

// UI-only state. The miniaudio objects have stable addresses and are never
// copied, including while the device list is refreshed.
Audio_Devices :: struct {
	ctx:                                           ^ma.context_type,
	stream:                                        ^Output_Stream,
	list:                                          []Output_Item,
	target:                                        Output_Item,
	current:                                       Output_Item,
	count, selected, frames:                       int,
	actual_frames, actual_rate, channels, periods: int,
	explicit, offline, silent_test:                bool,
}

audio_name :: proc(e: ^Editor, index: int) -> string {
	if index == 0 {return "System default"}
	if index < 0 {return "Disconnected"}
	d := &e.outputs
	if index > d.count - 1 {return ""}
	item := &d.list[index - 1]
	return string(item.name[:item.size])
}

audio_current :: proc(e: ^Editor) -> string {
	d := &e.outputs
	if d.stream == nil {return "Disconnected"}
	item := &d.current
	if item.size == 0 {return audio_name(e, d.selected)}
	return string(item.name[:item.size])
}

audio_preference :: proc(e: ^Editor) -> string {
	d := &e.outputs
	if d.offline {return AUDIO_OFFLINE}
	return string(d.target.name[:d.target.size]) if d.explicit else ""
}

audio_backend :: proc(e: ^Editor) -> string {
	if e.outputs.stream == nil {return "Offline"}
	return string(ma.get_backend_name(e.outputs.ctx.backend))
}

@(private)
output_context :: proc(d: ^Audio_Devices) -> ma.result {
	if d.ctx != nil {return .SUCCESS}
	ctx := new(ma.context_type)
	result: ma.result
	if d.silent_test {
		backend := ma.backend.null
		result = ma.context_init(&backend, 1, nil, ctx)
	} else {result = ma.context_init(nil, 0, nil, ctx)}
	if result != .SUCCESS {free(ctx); return result}
	if ctx.backend == .null && !d.silent_test {
		ma.context_uninit(ctx)
		free(ctx)
		return .NO_DEVICE
	}
	d.ctx = ctx
	return .SUCCESS
}

@(private)
output_error :: proc(e: ^Editor, reason: string, result: ma.result) {
	notice(e, fmt.tprintf("%s · %s", reason, string(ma.result_description(result))), true)
}

output_match :: proc(d: ^Audio_Devices, name: string) -> int {
	found := -1
	for &item, i in d.list {
		if string(item.name[:item.size]) != name {continue}
		if found != -1 {return -1}
		found = i + 1
	}
	return found
}

audio_scan :: proc(e: ^Editor) -> bool {
	d := &e.outputs
	if result := output_context(d); result != .SUCCESS {
		output_error(e, "Audio backend unavailable", result)
		return false
	}
	infos: [^]ma.device_info
	n: u32
	result := ma.context_get_devices(d.ctx, &infos, &n, nil, nil)
	if result != .SUCCESS {output_error(e, "Cannot list audio outputs", result); return false}
	list := make([]Output_Item, int(n))
	selected := 0 if e.device && !d.explicit else -1
	for &item, i in list {
		info := &infos[i]
		item.id = info.id
		item.system = bool(info.isDefault)
		for ch in info.name {
			if ch == 0 {break}
			item.name[item.size] = byte(ch)
			item.size += 1
		}
		if e.device && d.explicit && ma.device_id_equal(&d.target.id, &item.id) {selected = i + 1}
	}
	delete(d.list)
	d.list = list
	d.count = len(list) + 1
	d.selected = selected
	if d.stream != nil && selected < 0 {
		output_lost(e)
	}
	return true
}

@(private)
output_notice :: proc "c" (event: ^ma.device_notification) {
	stream := (^Output_Stream)(event.pDevice.pUserData)
	#partial switch event.type {
	case .stopped:
		sync.atomic_store(&stream.stopped, true)
	case .rerouted:
		p := &event.pDevice.playback
		sync.atomic_store(&stream.rate, p.internalSampleRate)
		sync.atomic_store(&stream.channels, p.internalChannels)
		sync.atomic_store(&stream.frames, p.internalPeriodSizeInFrames)
		sync.atomic_store(&stream.periods, p.internalPeriods)
		sync.atomic_store(&stream.rerouted, true)
	}
}

@(private)
output_data :: proc "c" (device: ^ma.device, output, input: rawptr, frames: u32) {
	stream := (^Output_Stream)(device.pUserData)
	device_output(stream.rt, ([^][2]f32)(output)[:frames])
}

@(private)
output_start :: proc(e: ^Editor, index, frames: int) -> ma.result {
	d := &e.outputs
	stream := new(Output_Stream)
	stream.rt = &e.rt
	cfg := output_config(frames)
	cfg.notificationCallback = output_notice
	cfg.dataCallback = output_data
	cfg.pUserData = stream
	if index > 0 {cfg.playback.pDeviceID = &d.list[index - 1].id}
	dev := &stream.device
	result := ma.device_init(d.ctx, &cfg, dev)
	if result != .SUCCESS {free(stream); return result}
	actual := int(dev.playback.internalPeriodSizeInFrames)
	rate := int(dev.playback.internalSampleRate)
	channels := int(dev.playback.internalChannels)
	periods := int(dev.playback.internalPeriods)
	current: Output_Item
	for ch in dev.playback.name {
		if ch == 0 {break}
		current.name[current.size] = byte(ch)
		current.size += 1
	}
	midi_before_output_start(e)
	if !start_primer(&e.rt) {
		ma.device_uninit(dev)
		free(stream)
		return .OUT_OF_MEMORY
	}
	result = ma.device_start(dev)
	if result != .SUCCESS {
		ma.device_uninit(dev)
		stop_primer(&e.rt)
		free(stream)
		return result
	}
	d.stream = stream
	d.actual_frames, d.actual_rate, d.channels, d.periods = actual, rate, channels, periods
	d.current = current
	d.frames, d.selected = frames, index
	d.explicit, d.offline = index > 0, false
	d.target = d.list[index - 1] if index > 0 else Output_Item{}
	e.device = true
	return .SUCCESS
}

@(private)
output_stop :: proc(e: ^Editor) {
	d := &e.outputs
	if d.stream != nil {
		ma.device_uninit(&d.stream.device)
		stop_primer(&e.rt)
		free(d.stream)
		d.stream = nil
	}
	d.actual_frames, d.actual_rate, d.channels, d.periods = 0, 0, 0, 0
	d.current = {}
	d.selected = -1
	e.device = false
}

audio_close :: proc(e: ^Editor) {
	d := &e.outputs
	output_stop(e)
	midi_output_quiet(e, true)
	if d.ctx != nil {ma.context_uninit(d.ctx); free(d.ctx)}
	delete(d.list)
	d^ = {}
}

@(private)
output_period :: proc(frames: int) -> bool {
	for n in AUDIO_PERIODS {if frames == n {return true}}
	return false
}

audio_open :: proc(e: ^Editor, preferred: string = "", frames := 256) {
	d := &e.outputs
	if d.stream != nil {return}
	// A reconnect request can borrow a name from the current device list.
	// Rescanning replaces that list, so keep the name alive through lookup.
	snapshot := len(d.list) != 0 && preferred != ""
	name := strings.clone(preferred) if snapshot else preferred
	defer {if snapshot {delete(name)}}
	d.count, d.selected, d.frames = 1, -1, frames if output_period(frames) else 256
	d.offline = name == AUDIO_OFFLINE
	if d.offline {return}
	if !audio_scan(e) && d.ctx == nil {return}
	if name != "" {
		index := output_match(d, name)
		if index > 0 && output_start(e, index, d.frames) == .SUCCESS {return}
		notice(e, "Saved audio output unavailable or ambiguous · using system default", true)
	}
	if result := output_start(e, 0, d.frames);
	   result != .SUCCESS {output_error(e, "Audio device offline", result)}
}

audio_choose :: proc(e: ^Editor, index, frames: int) -> bool {
	return output_switch(e, index, frames, output_start)
}

@(private)
output_switch :: proc(
	e: ^Editor,
	index, frames: int,
	start: proc(e: ^Editor, index, frames: int) -> ma.result,
) -> bool {
	d := &e.outputs
	if transport_running(&e.rt) || e.swap.active {
		notice(e, "Pause playback before changing audio output", true)
		return false
	}
	if index < -1 || index >= d.count || !output_period(frames) {
		notice(e, "Select a listed output and valid engine block size", true)
		return false
	}
	if index >= 0 && d.ctx == nil && !audio_scan(e) {return false}
	if index == d.selected && frames == d.frames && d.stream != nil {return true}
	if index >= 0 &&
	   (e.browser.audition ||
			   e.browser.worker != nil && e.browser.job.path != "" ||
			   e.plugin.worker != nil && e.plugin.job != nil && e.plugin.job.task == .Preview) {
		notice(e, "Wait for the current preview before switching outputs", true)
		return false
	}
	previous, prior_frames := d.selected, d.frames
	output_stop(e)
	output_quiet(e, index < 0)
	if index < 0 {
		d.frames, d.offline, d.explicit = frames, true, false
		notice(e, "Audio disconnected")
		return true
	}
	if result := start(e, index, frames); result != .SUCCESS {
		if previous >= 0 && output_start(e, previous, prior_frames) == .SUCCESS {
			output_error(e, "Change failed · previous output restored", result)
		} else {
			midi_output_quiet(e, true)
			output_error(e, "Audio output unavailable", result)
		}
		return false
	}
	notice(e, "")
	return true
}

audio_poll :: proc(e: ^Editor) -> bool {
	d := &e.outputs
	if d.stream == nil {return false}
	if p := e.rt.primer; p != nil && sync.atomic_exchange(&p.failed, false) {
		notice(e, "Playback paused · could not prepare mixer history", true)
		return true
	}
	if sync.atomic_load(&d.stream.stopped) {
		output_lost(e)
		return true
	}
	if sync.atomic_exchange(&d.stream.rerouted, false) {
		d.actual_rate = int(sync.atomic_load(&d.stream.rate))
		d.channels = int(sync.atomic_load(&d.stream.channels))
		d.actual_frames = int(sync.atomic_load(&d.stream.frames))
		d.periods = int(sync.atomic_load(&d.stream.periods))
		monitor_rerouted(e)
		if audio_scan(e) && d.stream != nil {
			if d.explicit {d.current = d.list[d.selected - 1]} else {
				d.current = {}
				for item in d.list {if item.system {d.current = item; break}}
			}
		}
		return true
	}
	return false
}

@(private)
output_lost :: proc(e: ^Editor) {
	transport_pause(&e.rt)
	output_stop(e)
	output_quiet(e, true)
	notice(e, "Audio disconnected · choose an output in Settings", true)
}

@(private)
output_quiet :: proc(e: ^Editor, disconnect_midi: bool) {
	// Called only after the device consumer has been joined. A previous
	// audition or unconsumed transport fade must never reach a new endpoint.
	instrument_capture_interrupt(&e.recorder.input)
	monitor_stop(e)
	// The previous consumer has joined. Do not fade the final sample
	// from its output into the first callback on a different device.
	e.rt.audition = {}
	if slot := e.rt.active; slot != nil {
		slot.input.warm, slot.input.last = 0, {}
	}
	e.browser.generation += 1
	e.browser.audition = false
	release_audition(&e.rt)
	end_typing(e)
	if e.rt.scope != nil {e.rt.scope^ = {}}
	e.rt.track_peaks, e.rt.peak = {}, {}
	e.channels, e.meters, e.level_ui = {}, {}, {}
	e.rt.keys.voices = {}
	e.rt.playing = false
	audio.mark_reset(&e.rt.cursor)
	midi_output_quiet(e, disconnect_midi)
}
