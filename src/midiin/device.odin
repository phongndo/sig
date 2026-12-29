// Cross-platform live MIDI input over vendor:portmidi (static CoreMIDI on
// Darwin, static WinMM on Windows, dynamic libportmidi on Linux).
//
// Single-owner lifecycle: all PortMidi initialization, device enumeration,
// stream open/close, and termination execute strictly on the control thread.
// Close any active Input before calling devices(). One worker thread polls
// the open stream at ~1 ms latency with zero allocations while running.
package midiin

import "core:mem"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import pm "vendor:portmidi"

#assert(size_of(pm.Message) == size_of(u32))

ERR_CAP :: 256
#assert(pm.HOST_ERROR_MSG_LEN <= ERR_CAP)

POLL_INTERVAL :: time.Millisecond
READ_BATCH :: 64
MAX_BATCHES_PER_POLL :: 16
INPUT_BUFFER_SIZE :: i32(1024)
PANIC_MSG :: u32(0)

@(private = "file")
INPUT_FILTER ::
	pm.FILT_REALTIME |
	pm.FILT_SYSEX |
	pm.FILT_SYSTEMCOMMON |
	pm.FILT_POLY_AFTERTOUCH |
	pm.FILT_PROGRAM

Device :: struct {
	id:            int,
	name, backend: string,
}

// Keep the raw millisecond bits. PortMidi's signed clock can wrap, and
// its origin is unrelated to either the transport or the audio clock.
Sink :: proc "contextless" (data: rawptr, msg: u32, stamp_ms := u32(0))

Input :: struct {
	stream:  pm.Stream,
	driver:  ^Driver,
	sink:    Sink,
	data:    rawptr,
	worker:  ^thread.Thread,
	active:  bool,
	stop:    bool,
	running: bool,
	err_buf: [ERR_CAP]byte,
	err_len: int,
}

Device_Info :: struct {
	name:    string,
	backend: string,
	input:   bool,
}

Driver :: struct {
	init:          proc() -> string,
	term:          proc(),
	count_devices: proc() -> int,
	device_info:   proc(id: int) -> (Device_Info, bool),
	open_input:    proc(id: int, buffer_size: i32) -> (pm.Stream, string),
	set_filter:    proc(stream: pm.Stream, filters: i32) -> string,
	poll:          proc(stream: pm.Stream) -> int,
	read:          proc(stream: pm.Stream, buf: []pm.Event) -> int,
	close_stream:  proc(stream: pm.Stream),
	error_text:    proc(code: int, dst: []byte) -> int,
}

@(private = "file")
Client_State :: struct {
	mu:     sync.Mutex,
	active: uintptr,
	driver: ^Driver,
}

@(private = "file")
g_state: Client_State

@(private = "file")
pm_err_string :: proc(err: pm.Error) -> string {
	if text := pm.GetErrorText(err); len(text) > 0 {
		return text
	}
	return "PortMidi error"
}

@(private = "file")
pm_init :: proc() -> string {
	if err := pm.Initialize(); err != .NoError {
		return pm_err_string(err)
	}
	return ""
}

@(private = "file")
pm_term :: proc() {
	_ = pm.Terminate()
}

@(private = "file")
pm_count_devices :: proc() -> int {
	n := int(pm.CountDevices())
	return max(0, n)
}

@(private = "file")
pm_device_info :: proc(id: int) -> (Device_Info, bool) {
	info := pm.GetDeviceInfo(pm.DeviceID(id))
	if info == nil {
		return {}, false
	}
	return Device_Info {
			name = string(info.name),
			backend = string(info.interf),
			input = bool(info.input),
		},
		true
}

@(private = "file")
pm_open_input :: proc(id: int, buffer_size: i32) -> (pm.Stream, string) {
	stream: pm.Stream
	if err := pm.OpenInput(&stream, pm.DeviceID(id), nil, buffer_size, nil, nil); err != .NoError {
		return nil, pm_err_string(err)
	}
	return stream, ""
}

@(private = "file")
pm_set_filter :: proc(stream: pm.Stream, filters: i32) -> string {
	if err := pm.SetFilter(stream, filters); err != .NoError {
		return pm_err_string(err)
	}
	return ""
}

@(private = "file")
pm_poll :: proc(stream: pm.Stream) -> int {
	return int(pm.Poll(stream))
}

@(private = "file")
pm_read :: proc(stream: pm.Stream, buf: []pm.Event) -> int {
	return int(pm.Read(stream, raw_data(buf), i32(len(buf))))
}

@(private = "file")
pm_close_stream :: proc(stream: pm.Stream) {
	if stream != nil {
		_ = pm.Close(stream)
	}
}

@(private = "file")
pm_error_text :: proc(code: int, dst: []byte) -> int {
	err := pm.Error(code)
	if err == .HostError {
		if msg := pm.GetHostErrorText(dst); len(msg) > 0 {
			return len(msg)
		}
		return copy(dst, "PortMidi host error")
	}
	return copy(dst, pm_err_string(err))
}

@(private = "file")
portmidi_driver := Driver {
	init          = pm_init,
	term          = pm_term,
	count_devices = pm_count_devices,
	device_info   = pm_device_info,
	open_input    = pm_open_input,
	set_filter    = pm_set_filter,
	poll          = pm_poll,
	read          = pm_read,
	close_stream  = pm_close_stream,
	error_text    = pm_error_text,
}

@(private = "file")
active_driver_locked :: proc() -> ^Driver {
	if g_state.driver != nil {
		return g_state.driver
	}
	return &portmidi_driver
}

// Driver substitution for hardware-free lifecycle and worker testing.
// Pass nil to restore the default vendor:portmidi driver.
set_test_driver :: proc(drv: ^Driver) -> bool {
	sync.mutex_lock(&g_state.mu)
	defer sync.mutex_unlock(&g_state.mu)
	if g_state.active != 0 {
		return false
	}
	g_state.driver = drv
	return true
}

// Plug-in instruments accept all of these messages. Native Keys accepts
// only pitch wheel. Keep the sampler's note queue clear of expression.
expression :: proc "contextless" (msg: u32) -> bool {
	status := msg & 0xf0
	return status == 0xd0 || status == 0xe0 || (status == 0xb0 && (msg >> 8) & 255 == 1)
}

// Filter a raw PortMidi packed message (low byte status, data1<<8, data2<<16)
// to notes, channel pressure, pitch bend and CC 1, 64, 120, 121, 123.
filter_message :: proc "contextless" (raw: u32) -> (u32, bool) {
	status := raw & 0xFF
	data1 := (raw >> 8) & 0xFF
	data2 := (raw >> 16) & 0xFF
	if status < 0x80 || status >= 0xF0 {
		return 0, false
	}
	// Channel pressure has just one data byte. Ignore driver padding.
	if status & 0xf0 == 0xd0 && data1 < 128 {return raw & 0xffff, true}
	if (data1 | data2) & 0x80 != 0 {
		return 0, false
	}
	switch status & 0xF0 {
	case 0x80, 0x90, 0xe0:
		return raw & 0x00FF_FFFF, true
	case 0xB0:
		switch data1 {
		case 1, 64, 120, 121, 123:
			return raw & 0x00FF_FFFF, true
		}
	}
	return 0, false
}

// Enumerate available MIDI input devices into context.allocator.
// Requires no active Input to be open (close before list).
devices :: proc() -> ([]Device, string) {
	sync.mutex_lock(&g_state.mu)
	defer sync.mutex_unlock(&g_state.mu)
	if g_state.active != 0 {
		return nil, "close active MIDI input before listing devices"
	}
	drv := active_driver_locked()
	if err := drv.init(); err != "" {
		return nil, err
	}
	defer drv.term()

	count := drv.count_devices()
	n := 0
	for i in 0 ..< count {
		info, ok := drv.device_info(i)
		if ok && info.input {
			n += 1
		}
	}
	if n == 0 {
		return nil, ""
	}
	out := make([]Device, n, context.allocator)
	k := 0
	for i in 0 ..< count {
		info, ok := drv.device_info(i)
		if !ok || !info.input {
			continue
		}
		out[k] = Device {
			id      = i,
			name    = strings.clone(info.name, context.allocator),
			backend = strings.clone(info.backend, context.allocator),
		}
		k += 1
	}
	return out, ""
}

// Open one MIDI input device and spawn its polling worker thread.
// Only one active Input is allowed at a time. The caller must keep `input`
// at a stable address until close(input) returns.
open :: proc(input: ^Input, id: int, sink: Sink, data: rawptr, expected: ^Device = nil) -> string {
	if input == nil {
		return "nil MIDI input"
	}
	if sink == nil {
		return "nil MIDI sink"
	}
	if id < 0 {
		return "invalid MIDI device id"
	}

	sync.mutex_lock(&g_state.mu)
	defer sync.mutex_unlock(&g_state.mu)
	if g_state.active != 0 || input.active {
		return "MIDI input already open"
	}

	drv := active_driver_locked()
	if err := drv.init(); err != "" {
		return err
	}
	count := drv.count_devices()
	if id >= count {
		drv.term()
		return "invalid MIDI device id"
	}
	info, ok := drv.device_info(id)
	if !ok || !info.input {
		drv.term()
		return "MIDI device is not an input"
	}

	// PortMidi IDs are enumeration indices. A hot-plug between the device
	// chooser and stream creation can place a different input at the same ID.
	if expected != nil &&
	   (expected.id != id || expected.name != info.name || expected.backend != info.backend) {
		drv.term()
		return "MIDI input changed, rescan and choose again"
	}
	stream, err := drv.open_input(id, INPUT_BUFFER_SIZE)
	if err != "" {
		drv.term()
		return err
	}
	if ferr := drv.set_filter(stream, INPUT_FILTER); ferr != "" {
		drv.close_stream(stream)
		drv.term()
		return ferr
	}

	input^ = Input {
		stream = stream,
		driver = drv,
		sink   = sink,
		data   = data,
		active = true,
	}
	sync.atomic_store_explicit(&input.stop, false, .Release)
	sync.atomic_store_explicit(&input.running, true, .Release)
	sync.atomic_store_explicit(&input.err_len, 0, .Release)

	worker := thread.create(worker_proc)
	if worker == nil {
		drv.close_stream(stream)
		drv.term()
		input^ = {}
		return "failed to create MIDI worker thread"
	}
	worker.data = rawptr(input)
	input.worker = worker
	g_state.active = uintptr(input)
	thread.start(worker)
	return ""
}

// Stop and join the worker thread, close the PortMidi stream, and terminate
// PortMidi on the control thread. Idempotent and safe on nil or closed inputs.
close :: proc(input: ^Input) {
	if input == nil {
		return
	}
	sync.mutex_lock(&g_state.mu)
	defer sync.mutex_unlock(&g_state.mu)
	if !input.active || g_state.active != uintptr(input) {
		return
	}
	sync.atomic_store_explicit(&input.stop, true, .Release)
	if input.worker != nil {
		thread.join(input.worker)
		thread.destroy(input.worker)
		input.worker = nil
	}
	drv := input.driver
	if drv != nil {
		drv.close_stream(input.stream)
		drv.term()
	}
	g_state.active = 0
	input^ = {}
}

running :: proc(input: ^Input) -> bool {
	if input == nil {
		return false
	}
	return sync.atomic_load_explicit(&input.running, .Acquire)
}

error :: proc(input: ^Input) -> string {
	if input == nil {
		return ""
	}
	n := sync.atomic_load_explicit(&input.err_len, .Acquire)
	if n <= 0 || n > len(input.err_buf) {
		return ""
	}
	return string(input.err_buf[:n])
}

@(private = "file")
disconnect_with_error :: proc(input: ^Input, code: int) {
	n := input.driver.error_text(code, input.err_buf[:])
	if n <= 0 {
		n = copy(input.err_buf[:], "MIDI input error")
	}
	sync.atomic_store_explicit(&input.err_len, min(n, len(input.err_buf)), .Release)
	input.sink(input.data, PANIC_MSG, 0)
}

@(private = "file")
worker_proc :: proc(t: ^thread.Thread) {
	input := (^Input)(t.data)
	defer sync.atomic_store_explicit(&input.running, false, .Release)

	// Enforce zero dynamic allocations while polling.
	context.allocator = mem.panic_allocator()
	context.temp_allocator = mem.panic_allocator()

	batch: [READ_BATCH]pm.Event
	for !sync.atomic_load_explicit(&input.stop, .Acquire) {
		poll_rc := input.driver.poll(input.stream)
		if poll_rc < 0 {
			if !sync.atomic_load_explicit(&input.stop, .Acquire) {
				disconnect_with_error(input, poll_rc)
			}
			return
		}
		if poll_rc == 0 {
			time.sleep(POLL_INTERVAL)
			continue
		}
		for _ in 0 ..< MAX_BATCHES_PER_POLL {
			if sync.atomic_load_explicit(&input.stop, .Acquire) {
				return
			}
			n := input.driver.read(input.stream, batch[:])
			if n < 0 {
				if !sync.atomic_load_explicit(&input.stop, .Acquire) {
					disconnect_with_error(input, n)
				}
				return
			}
			if n == 0 {
				break
			}
			for i in 0 ..< n {
				if msg, ok := filter_message(u32(batch[i].message)); ok {
					input.sink(input.data, msg, u32(batch[i].timestamp))
				}
			}
			if n < len(batch) {
				break
			}
		}
	}
}
