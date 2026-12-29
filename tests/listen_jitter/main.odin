// Optional wall-clock probe for tests/listen_jitter.py.
// Use real IPC, the normal callback consumer and a monotonic clock.
// No logging, allocation, plugin calls or process polling inside a callback.
package main

import m "../../src/monitor"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:sync"
import "core:time"
import ma "vendor:miniaudio"

Stats :: struct {
	count, min, p50, p95, p99, max: int,
}

summarize :: proc(values: []int) -> Stats {
	n := len(values)
	if n == 0 {return {}}
	slice.sort(values)
	return {
		n,
		values[0],
		values[(n - 1) / 2],
		values[(95 * n - 1) / 100],
		values[(99 * n - 1) / 100],
		values[n - 1],
	}
}

Run :: struct {
	device_rate, device_frames, preroll_calls:                     int,
	format:                                                        string,
	rate, frames, lead, seconds, warmup_callbacks, callbacks:      int,
	open_us, stop_us, warmup_underruns, underruns, missing_frames: int,
	compressed_intervals, compressed_underruns, below_lead:        int,
	wake_us, callback_ns, depth_frames, refill_us, control_us:     Stats,
}

ns :: proc(frames: int) -> int {return frames * 1_000_000_000 / m.RATE}

measure :: proc(page: ^m.Page, run: ^Run) -> string {
	frames := run.frames
	warm := (m.RATE + frames - 1) / frames
	n := run.seconds * m.RATE / frames
	run.warmup_callbacks, run.callbacks = warm, n
	wake, duration := make([]int, n), make([]int, n)
	depth, refill := make([]int, n), make([]int, n)
	target, released := make([]int, n), make([]int, n)
	response := make([]int, n)
	observation, changes := 0, 0
	first := warm * frames
	next := ns(first + 523)
	pending := -1
	gain: f32 = 0.125
	port: m.Port
	m.connect(&port, page)
	defer m.connect(&port, nil)
	buffer: [1024][2]f32
	start := time.tick_now()
	previous := 0
	// Absolute deadlines prevent drift. Preserve catch-up bursts after a
	// late wake, but count their underruns separately (interval < 75%).
	for index in 0 ..= warm + n {
		due := ns(index * frames)
		i := index - warm
		for {
			now := int(time.tick_since(start))
			if observation < i {
				write := int(sync.atomic_load(&page.write))
				for observation < i && write >= target[observation] {
					refill[observation] = (now - released[observation]) / 1000
					observation += 1
				}
			}
			// Stagger gain changes across callback phases, one at a time.
			control := pending < 0 && next < ns((warm + n) * frames - m.RATE / 4)
			if control && now >= next {
				pending = now
				if !m.send_control(
					page,
					{1, 1 if gain == 0.125 else 0.5},
				) {return "control overflow"}
				next += ns(4877)
				continue
			}
			left := (min(due, next) if control else due) - now
			if left <= 0 {break}
			// Poll only while waiting for the ring to refill. Stay within
			// 100 us of the deadline before using the final spin.
			if left > 100_000 {
				sleep := 3 * left / 5
				if observation < i {sleep = min(sleep, 100_000)}
				time.sleep(time.Duration(sleep))
			}
		}
		if i == n {break}
		if sync.atomic_load(&page.phase) != .Playing {return "worker exited during measurement"}
		sync.atomic_add(&page.heart, 1)
		if i == 0 {run.warmup_underruns = int(sync.atomic_load(&page.underruns))}
		before := int(sync.atomic_load(&page.read))
		available := int(sync.atomic_load(&page.write)) - before
		volume := port.warm
		buffer = {}
		enter := int(time.tick_since(start))
		if !m.mix(&port, buffer[:frames], 1) {return "producer detached"}
		exit := int(time.tick_since(start))
		after := int(sync.atomic_load(&page.read))
		count := after - before
		if i >= 0 {
			wake[i] = (enter - due) / 1000
			duration[i] = exit - enter
			depth[i] = available
			target[i], released[i] = after + run.lead, exit
			if available < run.lead {run.below_lead += 1}
			if enter - previous < 3 * ns(frames) / 4 {
				run.compressed_intervals += 1
				if count < frames {run.compressed_underruns += 1}
			}
			if count < frames {
				run.underruns += 1
				run.missing_frames += frames - count
			}
		}
		previous = enter
		// Check only consumed samples, removing the exact 32-frame
		// de-click ramp after startup or starvation. A held frame from a
		// fade cannot be mistaken for a response.
		for sample, j in buffer[:count] {
			x := sample.x * m.RAMP / f32(min(volume + j + 1, m.RAMP))
			if x == gain {continue}
			if pending < 0 || (x != 0.125 && x != 0.25) {return "unexpected gain marker"}
			gain = x
			response[changes] = (enter + ns(j) - pending) / 1000
			changes += 1
			pending = -1
		}
	}
	if int(sync.atomic_load(&page.underruns)) != run.warmup_underruns + run.underruns {
		return "underrun counter mismatch"
	}
	if pending >= 0 || changes == 0 {return "missing gain marker"}
	run.wake_us = summarize(wake)
	run.callback_ns = summarize(duration)
	run.depth_frames = summarize(depth)
	run.refill_us = summarize(refill[:observation])
	run.control_us = summarize(response[:changes])
	return ""
}

number :: proc(value: string) -> int {
	n, ok := strconv.parse_int(value, 10)
	if !ok {panic("invalid argument")}
	return n
}

probe :: proc(args: []string) -> (Run, string) {
	cli, kind, module, root, revision, expected :=
		args[0], args[1], args[2], args[3], args[4], args[5]
	frames, extra, seconds := number(args[6]), number(args[7]), number(args[8])
	if frames != 64 && frames != 128 && frames != 256 && frames != 512 && frames != 1024 ||
	   seconds < 2 ||
	   seconds > 60 {panic("invalid duration or buffer")}
	report := Run {
		format  = kind,
		rate    = m.RATE,
		frames  = frames,
		seconds = seconds,
	}
	region: m.Mapping
	defer if region.page != nil {m.close(&region)}
	device: ^Device
	burst := frames
	when USE_DEVICE {
		device = new(Device)
		if why := open_device(device, &report); why != "" {return {}, why}
		burst = m.output_burst(frames, report.device_frames, report.device_rate)
	}
	defer if device != nil {ma.device_uninit(&device.audio)}
	if burst > m.MAX_BURST {return {}, "device period exceeds live capacity"}
	ok: bool
	region, ok = m.create(burst, 100000, {{1, 0.5}}, audition = true)
	if !ok {return {}, "cannot open shared page"}
	p := region.page
	p.lead += extra * m.BLOCK
	if p.lead < m.BLOCK || p.lead > m.CAPACITY - m.BLOCK {return {}, "invalid lead"}
	report.lead = p.lead
	id := "dev.sig.test.gain" if kind == "clap" else "BA43010174724D0EA6ED32719D412F71"
	cmd := []string {
		cli,
		"_listen",
		m.name(&region),
		kind,
		module,
		id,
		root,
		"src",
		revision,
		expected,
	}
	launch := time.tick_now()
	child, why := os.process_start({command = cmd})
	if why != nil {return {}, "worker start failed"}
	done := false
	defer if !done {
		_ = os.process_kill(child)
		_, _ = os.process_wait(child, 2 * time.Second)
	}
	for sync.atomic_load(&p.phase) == .Opening {
		if time.tick_since(launch) > 10 * time.Second {return {}, "worker start timed out"}
		sync.atomic_add(&p.heart, 1)
		time.sleep(100 * time.Microsecond)
	}
	report.open_us = int(time.tick_since(launch)) / 1000
	if sync.atomic_load(&p.phase) != .Playing {return {}, string(p.error[:])}
	m.unlink(&region)
	if sync.atomic_load(&p.latency) != 301 ||
	   int(sync.atomic_load(&p.total)) < (seconds + 2) * m.RATE {
		return {}, "unexpected timing or song duration"
	}
	when USE_DEVICE {
		if err := measure_device(device, p, &report); err != "" {return {}, err}
	} else {
		if err := measure(p, &report); err != "" {return {}, err}
	}
	stop := time.tick_now()
	sync.atomic_store(&p.stop, true)
	state, err := os.process_wait(child, 2 * time.Second)
	report.stop_us = int(time.tick_since(stop)) / 1000
	done = err == nil
	if !done ||
	   !state.success ||
	   sync.atomic_load(&p.phase) != .Stopped {return {}, "worker did not stop normally"}
	return report, ""
}

main :: proc() {
	if len(os.args) != 10 {panic("Use tests/listen_jitter.py build/sig")}
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	report, why := probe(os.args[1:])
	if why != "" {fmt.eprintln(why); os.exit(1)}
	data, err := json.marshal(report)
	if err != nil {panic("cannot encode probe result")}
	fmt.println(string(data))
}
