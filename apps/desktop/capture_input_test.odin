package main

import "../../src/audio"
import "../../src/files"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import ma "vendor:miniaudio"
import s "vendor:sdl3"

@(test)
capture_input_choices :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	p := &e.settings.capture
	defer capture_picker_close(p)
	capture_settings(e)
	testing.expect(t, e.settings.active && e.settings.page == .Recording && !settings_dirty(e))
	testing.expect(t, p.scan == nil && !p.scanned && len(p.list) == 0)
	testing.expect(t, p.draft.source.size == 0 && p.draft.channel == .Stereo)
	// A completed synthetic scan. Identical names are not identities.
	p.scan = new(Capture_Scan)
	p.worker = thread.create_and_start_with_poly_data(p.scan, proc(scan: ^Capture_Scan) {
		scan.list = make([]Capture_Input, CAPTURE_ROWS + 3, vm.arena_allocator(&scan.arena))
		for &d, i in scan.list {
			d.id.winmm = u32(i + 1)
			d.size = copy(d.name[:], "Studio input")
		}
		sync.atomic_store(&scan.done, true)
	})
	if !testing.expect(t, p.worker != nil) {free(p.scan); p.scan = nil; return}
	start := time.tick_now()
	for !p.scanned && time.tick_since(start) < 3 * time.Second {
		if capture_picker_poll(p) {break}
		time.sleep(time.Millisecond)
	}
	if !testing.expect(t, p.scanned && !capture_picker_poll(p)) {return}
	settings_key(e, {key = s.K_DOWN})
	settings_key(e, {key = s.K_END})
	testing.expect_value(t, p.first, 4)
	testing.expect_value(t, capture_index(&p.draft.source, p.list), len(p.list))
	settings_key(e, {key = s.K_DOWN})
	settings_key(e, {key = s.K_DOWN})
	settings_key(e, {key = s.K_RIGHT})
	testing.expect(t, p.draft.channel == .Mono_1 && settings_dirty(e))
	settings_action(e, settings_option(.Cancel))
	capture_settings(e)
	testing.expect(t, !settings_dirty(e) && p.draft.source.size == 0 && p.draft.channel == .Stereo)
	settings_action(e, settings_option(.CaptureDevice, 2))
	settings_action(e, settings_option(.CaptureChannel, 2))
	settings_action(e, settings_option(.Apply))
	if !testing.expect(t, !e.settings.active && p.choice.channel == .Mono_2) {return}
	testing.expect_value(t, capture_index(&p.choice.source, p.list), 2)
	p.list[1], p.list[3] = p.list[3], p.list[1]
	testing.expect_value(t, capture_index(&p.choice.source, p.list), 4)
	p.list[0] = p.list[3]
	testing.expect_value(t, capture_index(&p.choice.source, p.list), -1)
	p.list[0].id.winmm = 1
	p.list[3].name[0] = 'X'
	testing.expect_value(t, capture_index(&p.choice.source, p.list), -1)
	capture_settings(e)
	settings_action(e, settings_option(.CaptureChannel, 0))
	settings_action(e, settings_option(.Apply))
	testing.expect(t, e.settings.active && e.settings.failed && p.choice.channel == .Mono_2)
	settings_action(e, settings_option(.Reset))
	settings_action(e, settings_option(.Apply))
	testing.expect(
		t,
		!e.settings.active && p.choice.source.size == 0 && p.choice.channel == .Stereo,
	)
}

@(test)
capture_multichannel :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-input-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	for channel in Capture_Channel {
		j := new(Capture_Job)
		defer free(j)
		j.root = dir
		j.leaf = fmt.tprintf("Take-%d.wav", int(channel))
		j.choice.channel = channel
		msg := capture_save(j, proc(j: ^Capture_Job, w: ^files.Writer) -> string {
			device := ma.device {
				pUserData = j,
			}
			device.capture.channels = 4
			data := [3][4]i16 {
				{1, -4, 32767, -32768},
				{2, -5, 32767, -32768},
				{3, -6, 32767, -32768},
			}
			capture_data(&device, nil, &data[0], 2)
			if !capture_drain(j, w) {return "Write failed"}
			capture_data(&device, nil, &data[2], 1)
			return ""
		})
		if !testing.expect_value(t, msg, "") {return}
		data, why := files.read(fmt.tprintf("%s/recordings/%s", dir, j.leaf), 1024)
		if !testing.expect_value(t, why, "") {return}
		defer delete(data)
		pcm, problem := audio.parse_wave(data)
		if !testing.expect_value(t, problem, "") {return}
		testing.expect_value(t, pcm.frames, 3)
		testing.expect_value(t, pcm.channels, 2 if channel == .Stereo else 1)
		testing.expect_value(t, j.peak, 3 if channel == .Mono_1 else 6)
		samples := ([^]i16)(raw_data(pcm.data))[:len(pcm.data) / 2]
		for sample, i in samples {
			left := channel == .Mono_1 || channel == .Stereo && i % 2 == 0
			frame := i / pcm.channels
			testing.expect_value(t, sample, i16(frame + 1 if left else -(frame + 4)))
		}
	}
	j := new(Capture_Job)
	defer free(j)
	device := ma.device {
		pUserData = j,
	}
	device.capture.channels = 1
	data := [2]i16{234, -123}
	capture_data(&device, nil, &data[0], 2)
	testing.expect(t, j.pcm[0] == 234 && j.pcm[1] == 234 && j.pcm[2] == -123 && j.pcm[3] == -123)
	j.choice.channel = .Mono_2
	capture_data(&device, nil, &data[0], 2)
	testing.expect(t, j.stop && j.interrupted && j.produced == 2)
}
