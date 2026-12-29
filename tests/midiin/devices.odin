package midiin_tests

import "../../src/midiin"
import vm "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import pm "vendor:portmidi"

@(private = "file")
pack :: proc "contextless" (status, d1, d2: u8) -> u32 {
	return u32(status) | (u32(d1) << 8) | (u32(d2) << 16)
}

@(test)
midiin_vendor_portmidi_symbols_linked :: proc(t: ^testing.T) {
	// Verify installed vendor:portmidi symbols resolve at link and runtime
	// without initializing PortMidi or opening any MIDI device.
	testing.expect(t, pm.Initialize != nil)
	testing.expect(t, pm.Terminate != nil)
	testing.expect(t, pm.CountDevices != nil)
	testing.expect(t, pm.GetDeviceInfo != nil)
	testing.expect(t, pm.OpenInput != nil)
	testing.expect(t, pm.SetFilter != nil)
	testing.expect(t, pm.Poll != nil)
	testing.expect(t, pm.Read != nil)
	testing.expect(t, pm.Close != nil)

	// Pure compile-time constant string lookup in portmidi_s.a (no device I/O).
	overflow_text := pm.GetErrorText(.BufferOverflow)
	testing.expect(t, len(overflow_text) > 0)
	testing.expect(t, strings.contains(overflow_text, "overflow"))
	no_err_text := pm.GetErrorText(.NoError)
	testing.expect_value(t, no_err_text, "")
}

@(test)
midiin_driver_free_message_parser :: proc(t: ^testing.T) {
	// Note Off (0x80..0x8F) and Note On (0x90..0x9F) pass across all 16 channels.
	for ch in u8(0) ..< 16 {
		on := pack(0x90 | ch, 60, 127)
		got, ok := midiin.filter_message(on)
		testing.expect(t, ok)
		testing.expect_value(t, got, on)

		on_zero := pack(0x90 | ch, 60, 0)
		got, ok = midiin.filter_message(on_zero)
		testing.expect(t, ok)
		testing.expect_value(t, got, on_zero)

		off := pack(0x80 | ch, 60, 64)
		got, ok = midiin.filter_message(off)
		testing.expect(t, ok)
		testing.expect_value(t, got, off)

		// High byte outside 24-bit packed range is masked off.
		got, ok = midiin.filter_message(on | 0xA500_0000)
		testing.expect(t, ok)
		testing.expect_value(t, got, on)
	}

	// Two-byte pressure ignores padding. Wheel messages use both data bytes.
	for ch in u8(0) ..< 16 {
		p := pack(0xd0 | ch, 65, 0)
		got, ok := midiin.filter_message(p | 0xffff0000)
		testing.expect(t, ok && got == p && midiin.expression(got))
		for value in ([]u8{0, 1, 64, 127}) {
			raw := pack(0xe0 | ch, 127 - value, value)
			got, ok = midiin.filter_message(raw)
			testing.expect(t, ok && got == raw && midiin.expression(got))
		}
	}

	// Only CC 1, 64, 120, 121, 123 pass on all 16 channels.
	for ch in u8(0) ..< 16 {
		for cc in u8(0) ..< 128 {
			raw := pack(0xB0 | ch, cc, 127)
			got, ok := midiin.filter_message(raw)
			testing.expect_value(t, midiin.expression(raw), cc == 1)
			want := cc == 1 || cc == 64 || cc == 120 || cc == 121 || cc == 123
			testing.expect_value(t, ok, want)
			if want {
				testing.expect_value(t, got, raw)
			} else {
				testing.expect_value(t, got, u32(0))
			}
		}
	}

	// Rejected statuses: zero panic sentinel, data bytes, poly pressure,
	// program, SysEx, system common, real-time, and invalid 8-bit data bytes.
	rejected := []u32 {
		0,
		pack(0x00, 60, 100),
		pack(0x7F, 60, 100),
		pack(0xA0, 60, 64), // poly aftertouch
		pack(0xC0, 12, 0), // program change
		pack(0xD0, 128, 0), // invalid pressure
		pack(0xE0, 128, 64), // invalid bend LSB
		pack(0xE0, 0, 128), // invalid bend MSB
		pack(0xF0, 0x7E, 0x7F), // sysex start
		pack(0xF1, 0, 0), // MTC
		pack(0xF2, 0, 0), // song position
		pack(0xF7, 0, 0), // EOX
		pack(0xF8, 0, 0), // clock
		pack(0xFE, 0, 0), // active sensing
		pack(0xFF, 0, 0), // reset
		pack(0x90, 0x80, 100), // invalid data1 high bit
		pack(0x90, 60, 0x80), // invalid data2 high bit
		pack(0xB0, 64, 0xFF), // invalid CC data2 high bit
	}
	for raw in rejected {
		got, ok := midiin.filter_message(raw)
		testing.expect(t, !ok && got == 0)
	}
}

@(private = "file")
Mock_State :: struct {
	mu:                sync.Mutex,
	control_tid:       int,
	worker_tid:        int,
	wrong_control_tid: bool,
	wrong_worker_tid:  bool,
	multiple_workers:  bool,
	inited:            bool,
	init_count:        int,
	term_count:        int,
	open_count:        int,
	close_count:       int,
	stream_open:       bool,
	read_after_close:  bool,
	filter_mask:       i32,
	devices:           [4]midiin.Device_Info,
	device_count:      int,
	queue:             [64]pm.Event,
	q_head:            int,
	q_tail:            int,
	poll_error:        int,
	read_error:        int,
	fail_init:         bool,
	fail_open:         bool,
}

@(private = "file")
g_test_mu: sync.Mutex

@(private = "file")
g_mock: Mock_State

@(private = "file")
mock_reset :: proc() {
	g_mock = Mock_State {
		control_tid = sync.current_thread_id(),
		device_count = 3,
		devices = {
			0 = {name = "USB Keys", backend = "CoreMIDI", input = true},
			1 = {name = "Synth Out", backend = "CoreMIDI", input = false},
			2 = {name = "Pad Grid", backend = "CoreMIDI", input = true},
		},
	}
}

@(private = "file")
mock_push :: proc(raw: u32, stamp_ms := pm.Timestamp(0)) {
	sync.mutex_lock(&g_mock.mu)
	defer sync.mutex_unlock(&g_mock.mu)
	if g_mock.q_tail < len(g_mock.queue) {
		g_mock.queue[g_mock.q_tail] = pm.Event {
			message   = pm.Message(raw),
			timestamp = stamp_ms,
		}
		g_mock.q_tail += 1
	}
}

@(private = "file")
mock_init :: proc() -> string {
	sync.mutex_lock(&g_mock.mu)
	defer sync.mutex_unlock(&g_mock.mu)
	if sync.current_thread_id() != g_mock.control_tid {
		g_mock.wrong_control_tid = true
	}
	if g_mock.fail_init {
		return "mock init failure"
	}
	g_mock.inited = true
	g_mock.init_count += 1
	return ""
}

@(private = "file")
mock_term :: proc() {
	sync.mutex_lock(&g_mock.mu)
	defer sync.mutex_unlock(&g_mock.mu)
	if sync.current_thread_id() != g_mock.control_tid {
		g_mock.wrong_control_tid = true
	}
	g_mock.inited = false
	g_mock.term_count += 1
}

@(private = "file")
mock_count_devices :: proc() -> int {
	sync.mutex_lock(&g_mock.mu)
	defer sync.mutex_unlock(&g_mock.mu)
	return g_mock.device_count
}

@(private = "file")
mock_device_info :: proc(id: int) -> (midiin.Device_Info, bool) {
	sync.mutex_lock(&g_mock.mu)
	defer sync.mutex_unlock(&g_mock.mu)
	if id < 0 || id >= g_mock.device_count {
		return {}, false
	}
	return g_mock.devices[id], true
}

@(private = "file")
mock_open_input :: proc(id: int, buffer_size: i32) -> (pm.Stream, string) {
	_ = id
	_ = buffer_size
	sync.mutex_lock(&g_mock.mu)
	defer sync.mutex_unlock(&g_mock.mu)
	if sync.current_thread_id() != g_mock.control_tid {
		g_mock.wrong_control_tid = true
	}
	if g_mock.fail_open {
		return nil, "mock open failure"
	}
	g_mock.open_count += 1
	g_mock.stream_open = true
	return pm.Stream(uintptr(0x1234)), ""
}

@(private = "file")
mock_set_filter :: proc(stream: pm.Stream, filters: i32) -> string {
	_ = stream
	sync.mutex_lock(&g_mock.mu)
	defer sync.mutex_unlock(&g_mock.mu)
	if sync.current_thread_id() != g_mock.control_tid {
		g_mock.wrong_control_tid = true
	}
	g_mock.filter_mask = filters
	return ""
}

@(private = "file")
mock_record_worker_tid :: proc() {
	tid := sync.current_thread_id()
	if tid == g_mock.control_tid {
		g_mock.wrong_worker_tid = true
	}
	if g_mock.worker_tid == 0 {
		g_mock.worker_tid = tid
	} else if g_mock.worker_tid != tid {
		g_mock.multiple_workers = true
	}
	if !g_mock.stream_open {
		g_mock.read_after_close = true
	}
}

@(private = "file")
mock_poll :: proc(stream: pm.Stream) -> int {
	_ = stream
	sync.mutex_lock(&g_mock.mu)
	defer sync.mutex_unlock(&g_mock.mu)
	mock_record_worker_tid()
	if g_mock.poll_error < 0 {
		return g_mock.poll_error
	}
	if g_mock.q_head < g_mock.q_tail || g_mock.read_error < 0 {
		return 1
	}
	return 0
}

@(private = "file")
mock_read :: proc(stream: pm.Stream, buf: []pm.Event) -> int {
	_ = stream
	sync.mutex_lock(&g_mock.mu)
	defer sync.mutex_unlock(&g_mock.mu)
	mock_record_worker_tid()
	if g_mock.q_head < g_mock.q_tail {
		avail := g_mock.q_tail - g_mock.q_head
		n := min(avail, len(buf))
		for i in 0 ..< n {
			buf[i] = g_mock.queue[g_mock.q_head + i]
		}
		g_mock.q_head += n
		return n
	}
	if g_mock.read_error < 0 {
		return g_mock.read_error
	}
	return 0
}

@(private = "file")
mock_close_stream :: proc(stream: pm.Stream) {
	_ = stream
	sync.mutex_lock(&g_mock.mu)
	defer sync.mutex_unlock(&g_mock.mu)
	if sync.current_thread_id() != g_mock.control_tid {
		g_mock.wrong_control_tid = true
	}
	g_mock.stream_open = false
	g_mock.close_count += 1
}

@(private = "file")
mock_error_text :: proc(code: int, dst: []byte) -> int {
	switch pm.Error(code) {
	case .BufferOverflow:
		return copy(dst, "mock buffer overflow")
	case .DeviceRemoved:
		return copy(dst, "mock device removed")
	case .HostError:
		return copy(dst, "mock host error")
	case .NoError,
	     .GotData,
	     .InvalidDeviceId,
	     .InsufficientMemory,
	     .BufferTooSmall,
	     .BadPtr,
	     .BadData,
	     .InternalError,
	     .BufferMaxSize,
	     .NotImplemented,
	     .InterfaceNotSupported,
	     .NameConflict:
		return copy(dst, "mock portmidi error")
	}
	return copy(dst, "mock portmidi error")
}

@(private = "file")
g_mock_driver := midiin.Driver {
	init          = mock_init,
	term          = mock_term,
	count_devices = mock_count_devices,
	device_info   = mock_device_info,
	open_input    = mock_open_input,
	set_filter    = mock_set_filter,
	poll          = mock_poll,
	read          = mock_read,
	close_stream  = mock_close_stream,
	error_text    = mock_error_text,
}

@(private = "file")
Sink_Log :: struct {
	msgs, stamps: [64]u32,
	count:        int, // atomic
}

@(private = "file")
record_sink :: proc "contextless" (data: rawptr, msg, stamp_ms: u32) {
	log := (^Sink_Log)(data)
	idx := sync.atomic_load_explicit(&log.count, .Relaxed)
	if idx < len(log.msgs) {
		log.msgs[idx], log.stamps[idx] = msg, stamp_ms
		sync.atomic_store_explicit(&log.count, idx + 1, .Release)
	}
}

@(private = "file")
wait_for_count :: proc(log: ^Sink_Log, want: int, limit := 250 * time.Millisecond) -> bool {
	deadline := time.tick_now()
	for time.tick_since(deadline) < limit {
		if sync.atomic_load_explicit(&log.count, .Acquire) >= want {
			return true
		}
		time.sleep(time.Millisecond)
	}
	return sync.atomic_load_explicit(&log.count, .Acquire) >= want
}

@(private = "file")
wait_stopped :: proc(input: ^midiin.Input, limit := 250 * time.Millisecond) -> bool {
	deadline := time.tick_now()
	for time.tick_since(deadline) < limit {
		if !midiin.running(input) {
			return true
		}
		time.sleep(time.Millisecond)
	}
	return !midiin.running(input)
}

@(test)
midiin_lifecycle_thread_ownership_and_cleanup :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_test_mu)
	defer sync.mutex_unlock(&g_test_mu)
	mock_reset()
	testing.expect(t, midiin.set_test_driver(&g_mock_driver))
	defer midiin.set_test_driver(nil)

	// 1. Device enumeration copies strings into caller's arena and terminates PortMidi.
	{
		a: vm.Arena
		defer vm.arena_destroy(&a)
		context.allocator = vm.arena_allocator(&a)

		devs, err := midiin.devices()
		if !testing.expect_value(t, err, "") {return}
		testing.expect_value(t, len(devs), 2)
		testing.expect_value(t, devs[0].id, 0)
		testing.expect_value(t, devs[0].name, "USB Keys")
		testing.expect_value(t, devs[0].backend, "CoreMIDI")
		testing.expect_value(t, devs[1].id, 2)
		testing.expect_value(t, devs[1].name, "Pad Grid")
		testing.expect_value(t, devs[1].backend, "CoreMIDI")
		testing.expect_value(t, g_mock.init_count, 1)
		testing.expect_value(t, g_mock.term_count, 1)
		testing.expect(t, !g_mock.inited)
	}

	// 2. Invalid open arguments and backend init/open errors fail cleanly with balanced init/term.
	input: midiin.Input
	log: Sink_Log
	testing.expect(t, midiin.open(nil, 0, record_sink, &log) != "")
	testing.expect(t, midiin.open(&input, 0, nil, &log) != "")
	testing.expect(t, midiin.open(&input, -1, record_sink, &log) != "")
	testing.expect(t, midiin.open(&input, 1, record_sink, &log) != "") // output-only device
	testing.expect(t, midiin.open(&input, 99, record_sink, &log) != "") // out of range
	// A hot-plug reused the selected index. Reject before opening a stream.
	stale := midiin.Device {
		id      = 0,
		name    = "Old Keyboard",
		backend = "CoreMIDI",
	}
	testing.expect(t, midiin.open(&input, 0, record_sink, &log, &stale) != "")
	testing.expect_value(t, g_mock.open_count, 0)
	g_mock.fail_init = true
	testing.expect(t, midiin.open(&input, 0, record_sink, &log) != "")
	g_mock.fail_init = false
	g_mock.fail_open = true
	testing.expect(t, midiin.open(&input, 0, record_sink, &log) != "")
	g_mock.fail_open = false
	testing.expect_value(t, g_mock.init_count, g_mock.term_count)
	testing.expect(t, !g_mock.inited)

	// 3. Queue mixed valid/invalid messages, open input, verify filtering & single client.
	m_note_on := pack(0x90, 60, 100)
	m_cc1 := pack(0xB0, 1, 64)
	m_cc64 := pack(0xB0, 64, 127)
	m_pitch := pack(0xE0, 0, 64)
	m_cc120 := pack(0xB2, 120, 0)
	m_cc121 := pack(0xB2, 121, 0)
	m_cc123 := pack(0xB2, 123, 0)
	m_note_off := pack(0x80, 60, 0)

	mock_push(m_note_on, -2)
	mock_push(m_cc1, -1)
	mock_push(m_cc64, 1)
	mock_push(m_pitch)
	mock_push(pack(0xa0, 66, 95)) // filtered out
	mock_push(m_cc120)
	mock_push(m_cc121)
	mock_push(m_cc123)
	mock_push(m_note_off)

	err := midiin.open(&input, 0, record_sink, &log)
	if !testing.expect_value(t, err, "") {return}
	testing.expect(t, midiin.running(&input))
	testing.expect_value(t, midiin.error(&input), "")
	testing.expect(t, g_mock.filter_mask != 0)

	// Close-before-list and single-active-client enforcement.
	_, list_err := midiin.devices()
	testing.expect(t, list_err != "")
	other: midiin.Input
	testing.expect(t, midiin.open(&other, 2, record_sink, &log) != "")

	testing.expect_value(
		t,
		g_mock.filter_mask & (pm.FILT_CHANNEL_AFTERTOUCH | pm.FILT_PITCHBEND | pm.FILT_CONTROL),
		0,
	)
	want := [?]u32{m_note_on, m_cc1, m_cc64, m_pitch, m_cc120, m_cc121, m_cc123, m_note_off}
	testing.expect(t, wait_for_count(&log, len(want)))
	testing.expect_value(t, sync.atomic_load_explicit(&log.count, .Acquire), len(want))
	for msg, i in want {testing.expect_value(t, log.msgs[i], msg)}
	testing.expect_value(t, log.stamps[0], max(u32) - 1)
	testing.expect_value(t, log.stamps[1], max(u32))
	testing.expect_value(t, log.stamps[2], 1)

	// Clean close joins worker before closing stream and terminating PortMidi.
	midiin.close(&input)
	midiin.close(&input) // idempotent
	midiin.close(nil)
	testing.expect(t, !midiin.running(&input))
	testing.expect_value(t, midiin.error(&input), "")
	testing.expect(t, !g_mock.wrong_control_tid)
	testing.expect(t, !g_mock.wrong_worker_tid)
	testing.expect(t, !g_mock.multiple_workers)
	testing.expect(t, !g_mock.read_after_close)
	testing.expect(t, g_mock.worker_tid != 0)
	testing.expect(t, !g_mock.stream_open)
	testing.expect(t, !g_mock.inited)
	testing.expect_value(t, g_mock.init_count, g_mock.term_count)
	testing.expect_value(t, g_mock.open_count, g_mock.close_count)

	// Listing works again after close.
	{
		a: vm.Arena
		defer vm.arena_destroy(&a)
		context.allocator = vm.arena_allocator(&a)
		devs, err2 := midiin.devices()
		testing.expect_value(t, err2, "")
		testing.expect_value(t, len(devs), 2)
	}
}

@(test)
midiin_overflow_and_poll_error_panic_disconnect :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_test_mu)
	defer sync.mutex_unlock(&g_test_mu)
	mock_reset()
	testing.expect(t, midiin.set_test_driver(&g_mock_driver))
	defer midiin.set_test_driver(nil)

	// Case 1: Read returns BufferOverflow after delivering one note -> emits msg=0 panic and disconnects.
	{
		log: Sink_Log
		input: midiin.Input
		note := pack(0x90, 64, 90)
		mock_push(note)
		g_mock.read_error = int(pm.Error.BufferOverflow)

		err := midiin.open(&input, 0, record_sink, &log)
		if !testing.expect_value(t, err, "") {return}
		defer midiin.close(&input)

		testing.expect(t, wait_stopped(&input))
		testing.expect(t, wait_for_count(&log, 2))
		testing.expect_value(t, log.msgs[0], note)
		testing.expect_value(t, log.msgs[1], u32(0)) // all-channel panic sentinel
		testing.expect(t, !midiin.running(&input))
		testing.expect_value(t, midiin.error(&input), "mock buffer overflow")

		// Still requires close() before devices() because control thread owns PortMidi termination.
		_, list_err := midiin.devices()
		testing.expect(t, list_err != "")

		midiin.close(&input)
		testing.expect_value(t, g_mock.init_count, g_mock.term_count)
		testing.expect_value(t, g_mock.open_count, g_mock.close_count)
	}

	// Case 2: Poll returns DeviceRemoved -> emits msg=0 panic and disconnects cleanly.
	{
		mock_reset()
		log: Sink_Log
		input: midiin.Input
		g_mock.poll_error = int(pm.Error.DeviceRemoved)

		err := midiin.open(&input, 2, record_sink, &log)
		if !testing.expect_value(t, err, "") {return}
		defer midiin.close(&input)

		testing.expect(t, wait_stopped(&input))
		testing.expect(t, wait_for_count(&log, 1))
		testing.expect_value(t, log.msgs[0], u32(0))
		testing.expect(t, !midiin.running(&input))
		testing.expect_value(t, midiin.error(&input), "mock device removed")

		midiin.close(&input)
		testing.expect(t, !g_mock.wrong_control_tid)
		testing.expect(t, !g_mock.wrong_worker_tid)
		testing.expect(t, !g_mock.read_after_close)
		testing.expect_value(t, g_mock.init_count, g_mock.term_count)
		testing.expect_value(t, g_mock.open_count, g_mock.close_count)
	}
}
