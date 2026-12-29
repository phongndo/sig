// Only a deliberate record action may start this worker. File I/O and
// teardown stay off the UI. Only microphone capture opens an input device.
package main

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import bridge "../../src/monitor"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import ma "vendor:miniaudio"

Capture :: struct {
	job:    ^Capture_Job,
	worker: ^thread.Thread,
}

Capture_View :: struct {
	active, ready, finishing, done: bool,
	frames:                         int,
	peak:                           f32,
	path, problem:                  string, // borrowed through capture_close
}

CAPTURE_RING :: 1 << 17 // 2.73 s of stereo PCM, 512 KiB
CAPTURE_LIMIT :: RATE * 600

// Only borrow atomic storage in Playback. It outlives capture_close.
Capture_Clock :: struct {
	frame:  ^int,
	anchor: ^Click_Anchor,
	before: u64,
	tempo:  int,
	meter:  model.Meter,
	lead:   Count_Request,
}

@(private)
Capture_Job :: struct {
	clock:                          Capture_Clock,
	stamp:                          files.Reader_Stamp, // read only after done
	instrument:                     ^Snapshot, // pinned armed slot, nil for device capture
	transcript:                     ^bridge.Transcript,
	score:                          Take_Score, // immutable after done
	start_frame:                    int, // published once with the first nonzero produced count
	root, leaf, path:               string,
	choice:                         Capture_Choice,
	stop, ready, done:              bool,
	interrupted, overrun, underrun: bool,
	produced, consumed, peak:       int,
	skipped:                        int,
	// Producer only. The UI reads the published integer peak.
	envelope:                       f32,
	hold:                           int,
	pcm:                            [CAPTURE_RING * 2]i16,
	published:                      bool, // read along with problem only after done
	problem:                        string,
}

capture_begin :: proc(
	c: ^Capture,
	root: string,
	choice := Capture_Choice{},
	clock := Capture_Clock{},
) -> string {
	return capture_launch(c, root, capture_worker, choice, clock)
}

@(private)
capture_launch :: proc(
	c: ^Capture,
	root: string,
	worker: proc(_: ^Capture_Job),
	choice := Capture_Choice{},
	clock := Capture_Clock{},
	instrument: ^Snapshot = nil,
) -> string {
	if c.job != nil {return "Finish the current take first"}
	if root == "" || strings.contains(root, "\x00") {return "Choose a project for recording"}
	job := new(Capture_Job)
	job.choice, job.clock, job.instrument = choice, clock, instrument
	if instrument != nil {
		sync.atomic_add(&instrument.borrows, 1)
		// A missing transcript must not prevent a stereo recording.
		job.transcript, _ = new(bridge.Transcript)
		if job.transcript != nil {job.transcript.expression, _ = new(bridge.Expression_Take)}
	}
	job.root = strings.clone(root)
	job.leaf = fmt.aprintf("Take-%d.wav", time.to_unix_nanoseconds(time.now()))
	job.path = fmt.aprintf("%s/recordings/%s", root, job.leaf)
	c.job = job
	c.worker = thread.create_and_start_with_poly_data(job, worker)
	if c.worker == nil {
		capture_close(c)
		return "Cannot start the recording worker"
	}
	return ""
}

capture_stop :: proc(c: ^Capture) {
	if c.job != nil {
		count_cancel(c.job.clock.lead)
		sync.atomic_store(&c.job.stop, true)
	}
}

capture_poll :: proc(c: ^Capture) -> (v: Capture_View) {
	j := c.job
	if j == nil {return}
	v.done = sync.atomic_load(&j.done)
	v.finishing = !v.done && sync.atomic_load(&j.stop)
	v.active = !v.done && !v.finishing
	v.ready = v.active && sync.atomic_load(&j.ready)
	v.frames = sync.atomic_load(&j.produced)
	v.peak = f32(sync.atomic_load(&j.peak)) / 32768
	if v.done {
		if j.published {v.path = j.path}
		v.problem = j.problem
	}
	return
}

// Join only after done, or when exiting. A finished WAV belongs to the user.
capture_close :: proc(c: ^Capture) {
	if c.job == nil {return}
	capture_stop(c)
	if c.worker != nil {
		thread.join(c.worker)
		thread.destroy(c.worker)
	}
	if slot := c.job.instrument; slot != nil {sync.atomic_sub(&slot.borrows, 1)}
	if c.job.transcript != nil {
		if c.job.transcript.expression != nil {free(c.job.transcript.expression)}
		free(c.job.transcript)
	}
	delete(c.job.root)
	delete(c.job.leaf)
	delete(c.job.path)
	free(c.job)
	c^ = {}
}

// One producer. Never overwrite unconsumed frames or splice across a dropout.
// All supported targets are little-endian. Read the native channel count in S16.
@(private)
capture_data :: proc "c" (d: ^ma.device, output, input: rawptr, frames: u32) {
	j := (^Capture_Job)(d.pUserData)
	if frames == 0 || sync.atomic_load(&j.stop) {return}
	if input == nil || !capture_channels_ok(j.choice.channel, d.capture.channels) {
		sync.atomic_store(&j.interrupted, true)
		sync.atomic_store(&j.stop, true)
		return
	}
	start := sync.atomic_load(&j.produced)
	clock := j.clock
	lead := clock.lead
	skipped := sync.atomic_load(&j.skipped)
	if start == 0 && skipped == 0 && clock.frame != nil {
		// Latch the parked cursor for a count-in, or the live cursor on
		// the first input packet when punching into playback.
		j.start_frame = lead.frame if lead.count != nil else sync.atomic_load(clock.frame)
		click_arm(clock.anchor, clock.before, j.start_frame, clock.tempo, clock.meter)
		if lead.count != nil && !count_activate(lead) {
			sync.atomic_store(&j.stop, true)
			return
		}
	}
	skip := 0
	if lead.count != nil {
		state := sync.atomic_load(&lead.count.state)
		if state.generation != lead.waiting.generation ||
		   state.phase == .Cancelled ||
		   state.phase == .Failed {
			sync.atomic_store(&j.stop, true)
			return
		}
		// Count frames, not callback packets. A device block may contain
		// the last beat of the count and the beginning of the take.
		skip = min(int(frames), int(lead.waiting.left) - skipped)
		if skip > 0 {
			sync.atomic_store(&j.skipped, skipped + skip)
			if skip == int(frames) {return}
		}
	}
	available := int(frames) - skip
	space := CAPTURE_RING - (start - sync.atomic_load(&j.consumed))
	n := min(available, space, CAPTURE_LIMIT - start)
	stride := int(d.capture.channels)
	src := ([^]i16)(input)[skip * stride:]
	width := capture_width(j.choice.channel)
	first := int(j.choice.channel == .Mono_2)
	for i in 0 ..< n {
		at := ((start + i) & (CAPTURE_RING - 1)) * width
		a := src[i * stride + first]
		j.pcm[at] = a
		peak := abs(int(a))
		if width == 2 {
			b := src[i * stride + min(stride - 1, 1)]
			j.pcm[at + 1] = b
			peak = max(peak, abs(int(b)))
		}
		capture_meter(j, peak)
	}
	capture_produced(j, start, n, available)
}

// Hold transients for 50 ms, then fall by 40 dB/s at 48 kHz.
// Count frames so changing the driver quantum cannot change the meter.
@(private)
capture_meter :: #force_inline proc "contextless" (j: ^Capture_Job, peak: int) {
	if f32(peak) >= j.envelope {
		j.envelope, j.hold = f32(peak), RATE / 20
	} else if j.hold > 0 {
		j.hold -= 1
	} else if j.envelope > 0.5 {
		j.envelope *= 0.99990406
	} else {
		j.envelope = 0
	}
}

@(private)
capture_produced :: proc "contextless" (j: ^Capture_Job, start, n, available: int) {
	sync.atomic_store(&j.peak, int(j.envelope + 0.5))
	sync.atomic_store(&j.produced, start + n)
	if start + n == CAPTURE_LIMIT {
		sync.atomic_store(&j.stop, true)
	} else if n < available {
		sync.atomic_store(&j.overrun, true)
		sync.atomic_store(&j.stop, true)
	}
}

@(private)
capture_notice :: proc "c" (event: ^ma.device_notification) {
	j := (^Capture_Job)(event.pDevice.pUserData)
	if sync.atomic_load(&j.stop) {return}
	#partial switch event.type {
	case .stopped, .rerouted, .interruption_began:
		sync.atomic_store(&j.interrupted, true)
		sync.atomic_store(&j.stop, true)
	}
}

@(private)
capture_drain :: proc(j: ^Capture_Job, writer: ^files.Writer) -> bool {
	end := sync.atomic_load(&j.produced)
	at := sync.atomic_load(&j.consumed)
	for at < end {
		offset := at & (CAPTURE_RING - 1)
		n := min(end - at, CAPTURE_RING - offset)
		width := capture_width(j.choice.channel)
		data := ([^]byte)(&j.pcm[offset * width])[:size_of(i16) * width * n]
		if !files.write(writer, data) {return false}
		at += n
		sync.atomic_store(&j.consumed, at)
	}
	return true
}

@(private)
capture_config :: proc(j: ^Capture_Job) -> ma.device_config {
	cfg := ma.device_config_init(.capture)
	cfg.capture.format = .s16
	cfg.capture.channels = 0 // Preserve native channel order; never fold surround channels into 1 + 2.
	cfg.sampleRate = RATE
	cfg.periodSizeInFrames = 256
	cfg.coreaudio.allowNominalSampleRateChange = false
	cfg.dataCallback = capture_data
	cfg.notificationCallback = capture_notice
	cfg.pUserData = j
	return cfg
}

@(private)
capture_device :: proc(j: ^Capture_Job, writer: ^files.Writer) -> string {
	if sync.atomic_load(&j.stop) {return ""}
	cfg := capture_config(j)
	source := &j.choice.source
	ctx: ma.context_type
	context_ptr: ^ma.context_type
	defer if context_ptr != nil {ma.context_uninit(context_ptr)}
	if source.size > 0 {
		if ma.context_init(nil, 0, nil, &ctx) !=
		   .SUCCESS {return "Cannot start the audio input backend."}
		context_ptr = &ctx
		items, why := capture_list(context_ptr)
		defer delete(items)
		if why != "" {return why}
		if capture_index(source, items) <
		   0 {return "Selected input unavailable or changed. Rescan in Settings > Recording."}
		cfg.capture.pDeviceID = &source.id
	}
	if sync.atomic_load(&j.stop) {return ""}
	device: ma.device
	if ma.device_init(context_ptr, &cfg, &device) != .SUCCESS {
		return "Cannot open the audio input. Check microphone access and audio settings."
	}
	defer ma.device_uninit(&device)
	if sync.atomic_load(&j.stop) {return ""}
	if !capture_channels_ok(j.choice.channel, device.capture.channels) {
		return "Input channel unavailable. Choose Mono 1 or another input."
	}
	if device.pContext.backend == .null || ma.device_start(&device) != .SUCCESS {
		return "Cannot start the audio input. Check microphone access and audio settings."
	}
	return capture_stream(j, writer)
}

// Exactly one producer feeds the same bounded PCM ring in either mode.
// The caller must retire that producer before returning to capture_save.
@(private)
capture_stream :: proc(j: ^Capture_Job, writer: ^files.Writer) -> string {
	sync.atomic_store(&j.ready, true)
	last := time.tick_now()
	last_output := last
	previous_skipped, previous_left := 0, int(j.clock.lead.waiting.left)
	for !sync.atomic_load(&j.stop) {
		if lead := j.clock.lead; lead.count != nil {
			s := sync.atomic_load(&lead.count.state)
			if s.phase == .Failed || s.phase == .Cancelled {
				sync.atomic_store(&j.stop, true)
				break
			}
			if n := sync.atomic_load(&j.skipped); n != previous_skipped {
				last, previous_skipped = time.tick_now(), n
			}
			if int(s.left) != previous_left {
				last_output, previous_left = time.tick_now(), int(s.left)
			} else if s.phase == .Counting && time.tick_since(last_output) > 5 * time.Second {
				count_cancel(lead, .Failed)
				sync.atomic_store(&j.stop, true)
				break
			}
		}
		if sync.atomic_load(&j.produced) != sync.atomic_load(&j.consumed) {
			if !capture_drain(j, writer) {
				sync.atomic_store(&j.stop, true)
				return "Cannot write the recording. Check free disk space."
			}
			last = time.tick_now()
		} else if time.tick_since(last) > 5 * time.Second {
			sync.atomic_store(&j.interrupted, true)
			sync.atomic_store(&j.stop, true)
			break
		}
		time.sleep(5 * time.Millisecond)
	}
	return ""
}

@(private)
capture_worker :: proc(j: ^Capture_Job) {
	feed := capture_instrument if j.instrument != nil else capture_device
	j.problem = capture_save(j, feed)
	sync.atomic_store(&j.done, true)
}

@(private)
capture_save :: proc(
	j: ^Capture_Job,
	feed: proc(_: ^Capture_Job, _: ^files.Writer) -> string,
) -> string {
	root, why := files.open_dir(j.root)
	if why != "" {return why}
	defer files.close(root)
	dir := files.directory_child(root, "recordings")
	if dir == files.INVALID {
		if msg := files.create_child(root, "recordings"); msg != "" {return msg}
		dir = files.directory_child(root, "recordings")
		if dir == files.INVALID {return "Cannot open the project's recordings folder"}
	}
	defer files.close(dir)
	writer, problem := files.begin(j.leaf, dir)
	if problem != "" {return problem}
	defer files.discard(&writer)
	header := audio.header(RATE, capture_width(j.choice.channel), 0)
	if !files.write(&writer, header[:]) {return "Cannot start writing the take"}
	if msg := feed(j, &writer); msg != "" {return msg}
	if lead := j.clock.lead; lead.count != nil {
		// Never publish an empty take or a partial start after cancellation.
		s := sync.atomic_load(&lead.count.state)
		if s.phase == .Cancelled {return ""}
		if s.phase != .Started {
			count_cancel(lead, .Failed)
			if sync.atomic_load(&j.interrupted) {return "Input interrupted during count-in"}
			return "Count-in stopped. Check the transport and audio output."
		}
	}
	// The producer has joined. Drain the final callback before fixing RIFF sizes.
	if !capture_drain(j, &writer) {return "Cannot finish writing the take"}
	frames := sync.atomic_load(&j.consumed)
	if frames == 0 {
		if j.instrument != nil {
			if j.underrun {return "Plug-in audio underrun before recording started."}
			if sync.atomic_load(
				&j.interrupted,
			) {return "Instrument disconnected before recording started."}
			return "No instrument audio captured."
		}
		return "No audio captured. Check the input and microphone access."
	}
	header = audio.header(RATE, capture_width(j.choice.channel), frames)
	if !files.rewind_writer(&writer) || !files.write(&writer, header[:]) {
		return "Cannot finish the WAV header"
	}
	size := len(header) + frames * capture_width(j.choice.channel) * size_of(i16)
	j.stamp, why = files.commit_stamped(&writer, j.leaf, size)
	if why != "" {return why}
	// Publish the WAV first. A failed or empty score never blocks audio
	// placement. Both leaves are exclusive in the same pinned directory.
	if j.instrument != nil {j.score = save_take_score(j, dir, frames)}
	if !files.matches(root, j.root) || !files.matches(dir, fmt.tprintf("%s/recordings", j.root)) {
		return "Recordings folder moved. The take was saved in the original folder."
	}
	if j.stamp == {} {return "Cannot verify the saved WAV. Check the recordings folder."}
	j.published = true
	if sync.atomic_load(
		&j.overrun,
	) {return "Recording buffer overflow. Saved audio up to the dropout."}
	if j.underrun {return "Plug-in audio underrun. Saved audio up to the dropout."}
	if sync.atomic_load(&j.interrupted) {
		if j.instrument != nil {return "Instrument interrupted. Saved audio up to the dropout."}
		return "Input interrupted. Saved audio up to the dropout."
	}
	return ""
}
