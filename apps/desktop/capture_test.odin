package main

import "../../src/audio"
import "../../src/files"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import ma "vendor:miniaudio"

// Synthetic input only. The test worker runs the real callback, streamed
// writes and asynchronous publication without initializing a hardware backend.
@(private)
capture_fixture :: proc(j: ^Capture_Job, w: ^files.Writer) -> string {
	device := ma.device {
		pUserData = j,
	}
	device.capture.channels = 2
	data := [3][2]i16{{-32768, 32767}, {1234, -2345}, {321, -432}}
	capture_data(&device, nil, &data[0], 3)
	if !capture_drain(j, w) {return "Write failed"}
	capture_data(&device, nil, &data[0], 1)
	sync.atomic_store(&j.ready, true)
	start := time.tick_now()
	for !sync.atomic_load(&j.stop) {
		if time.tick_since(start) > 5 * time.Second {return "Timed out waiting for Stop"}
		time.sleep(time.Millisecond)
	}
	// A late hardware callback after Stop cannot extend a take.
	capture_data(&device, nil, &data[0], 3)
	return ""
}

@(test)
capture_publication :: proc(t: ^testing.T) {
	root, err := os.mkdir_temp("", "sig-capture-écho-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(root)
	defer os.remove_all(root)
	c: Capture
	defer capture_close(&c)
	testing.expect(t, capture_begin(&c, "") != "")
	msg := capture_launch(&c, root, proc(j: ^Capture_Job) {
		j.problem = capture_save(j, capture_fixture)
		sync.atomic_store(&j.done, true)
	})
	if !testing.expect_value(t, msg, "") {return}
	testing.expect(t, capture_begin(&c, root) != "")
	start := time.tick_now()
	for !capture_poll(&c).ready &&
	    !capture_poll(&c).done &&
	    time.tick_since(start) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
	v := capture_poll(&c)
	if !testing.expect(
		t,
		v.active && v.ready && v.frames == 4 && v.peak == 1 && v.path == "",
	) {return}
	path := strings.clone(c.job.path)
	defer delete(path)
	testing.expect(t, !os.exists(path))
	capture_stop(&c)
	capture_stop(&c)
	for !capture_poll(&c).done &&
	    time.tick_since(start) < 5 * time.Second {time.sleep(time.Millisecond)}
	v = capture_poll(&c)
	if !testing.expect(
		t,
		v.done && !v.active && !v.ready && !v.finishing && v.frames == 4,
	) {return}
	testing.expect_value(t, v.path, path)
	testing.expect_value(t, v.problem, "")
	capture_close(&c)
	testing.expect_value(t, capture_poll(&c), Capture_View{})
	data, why := files.read(path, 1024)
	if !testing.expect_value(t, why, "") {return}
	defer delete(data)
	pcm, problem := audio.parse_wave(data)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect(t, pcm.frames == 4 && pcm.rate == RATE && pcm.channels == 2 && pcm.width == 2)
	pairs := ([^][2]i16)(raw_data(pcm.data))[:pcm.frames]
	testing.expect_value(t, pairs[0], [2]i16{-32768, 32767})
	testing.expect_value(t, pairs[1], [2]i16{1234, -2345})
	testing.expect_value(t, pairs[2], [2]i16{321, -432})
	testing.expect_value(t, pairs[3], pairs[0])
}

@(test)
capture_dropouts :: proc(t: ^testing.T) {
	root, err := os.mkdir_temp("", "sig-dropout-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(root)
	defer os.remove_all(root)
	j := new(Capture_Job)
	defer free(j)
	j.root, j.leaf = root, "Take-test.wav"
	msg := capture_save(
	j,
	proc(j: ^Capture_Job, w: ^files.Writer) -> string {
		device := ma.device {
			pUserData = j,
		}
		device.capture.channels = 2
		block := make([][2]i16, CAPTURE_RING + 1)
		defer delete(block)
		for &frame, i in block {frame = {i16(i), i16(-i)}}
		capture_data(&device, nil, raw_data(block), CAPTURE_RING - 1)
		if !capture_drain(j, w) {return "Write failed"}
		// Force a wrap, then exhaust the available space by exactly one frame.
		capture_data(&device, nil, raw_data(block), CAPTURE_RING + 1)
		capture_data(&device, nil, raw_data(block), 1)
		return ""
	},
	)
	testing.expect(t, j.overrun && j.stop && j.published && strings.contains(msg, "dropout"))
	path := fmt.aprintf("%s/recordings/Take-test.wav", root)
	defer delete(path)
	data, why := files.read(path, 2 << 20)
	if !testing.expect_value(t, why, "") {return}
	defer delete(data)
	pcm, problem := audio.parse_wave(data)
	if !testing.expect_value(t, problem, "") {return}
	if !testing.expect_value(t, pcm.frames, CAPTURE_RING * 2 - 1) {return}
	pairs := ([^][2]i16)(raw_data(pcm.data))[:pcm.frames]
	for frame, i in pairs {
		index := i if i < CAPTURE_RING - 1 else i - (CAPTURE_RING - 1)
		if !testing.expect_value(t, frame, [2]i16{i16(index), i16(-index)}) {return}
	}
	// An interrupted stream still publishes its uninterrupted prefix, and
	// publication with a colliding name can never replace an earlier take.
	disconnect :: proc(j: ^Capture_Job, w: ^files.Writer) -> string {
		device := ma.device {
			pUserData = j,
		}
		device.capture.channels = 2
		data := [2]i16{123, 321}
		event := ma.device_notification {
			pDevice = &device,
			type    = .rerouted,
		}
		capture_data(&device, nil, &data, 1)
		capture_notice(&event)
		capture_data(&device, nil, &data, 1)
		return ""
	}
	k := new(Capture_Job)
	defer free(k)
	k.root, k.leaf = root, j.leaf
	testing.expect(t, capture_save(k, disconnect) != "" && !k.published)
	other := new(Capture_Job)
	defer free(other)
	other.root, other.leaf = root, "Take-disconnect.wav"
	testing.expect(t, strings.contains(capture_save(other, disconnect), "dropout"))
	testing.expect(t, other.published && other.consumed == 1)
	original, result := files.read(path, 2 << 20)
	defer delete(original)
	testing.expect(t, result == "" && string(original) == string(data))
}

@(test)
capture_limits :: proc(t: ^testing.T) {
	j := new(Capture_Job)
	defer free(j)
	j.produced, j.consumed = CAPTURE_LIMIT - 2, CAPTURE_LIMIT - 2
	device := ma.device {
		pUserData = j,
	}
	device.capture.channels = 2
	block := [3][2]i16{{0, 1}, {-16384, 123}, {32767, 32767}}
	{
		context.allocator = mem.panic_allocator()
		context.temp_allocator = mem.panic_allocator()
		capture_data(&device, nil, &block[0], 3)
	}
	testing.expect(t, j.produced == CAPTURE_LIMIT && j.stop && !j.overrun && j.peak == 16384)
	j.stop = false
	capture_data(&device, nil, nil, 1)
	testing.expect(t, j.interrupted && j.stop)
	writer: files.Writer
	testing.expect(t, !files.rewind_writer(nil) && !files.rewind_writer(&writer))
}
