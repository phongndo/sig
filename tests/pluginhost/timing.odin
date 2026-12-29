package fixture_entry

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:time"

// Reserved sample rates let both fixtures simulate a plug-in that first
// learns its actual latency and tail while processing the first samples.
Timing :: struct {
	rate, blocks, write: int,
	latency, tail:       u32,
	delay:               [512][2]f32,
}

timing_setup :: proc "contextless" (t: ^Timing, rate: f64) {
	t^ = {
		rate = int(rate),
	}
	wait := t.rate == 44009
	// Freezing always uses 48 kHz. Let a single synthetic CLI process
	// opt into the same timing probes without changing its actual rate.
	if t.rate == 48000 {
		context = runtime.default_context()
		if probe, ok := os.lookup_env("SIG_TEST_FREEZE", context.allocator); ok {
			defer delete(probe)
			switch probe {
			case "delay":
				t.latency, t.tail = 512, 3
			case "wait":
				wait = true
			}
		}
	}
	if t.rate == 44002 {t.latency, t.tail = 512, 3}
	// Test-only rendezvous in setup, before any audio processing. Give
	// the CLI test a bounded opportunity to replace the manifest on disk.
	if wait {
		context = runtime.default_context()
		fmt.eprintln("Track fixture ready")
		for _ in 0 ..< 500 {
			if !os.exists("fixture-wait") {break}
			time.sleep(10 * time.Millisecond)
		}
	}
}

// The finite worker has a fixed rate. Reserve 100 BPM in live mode for
// a transport probe with a delay longer than two blocks and an odd tail.
listening :: proc "contextless" (t: ^Timing, tempo: f64) -> bool {
	if t.rate != 48000 || tempo != 100 {return false}
	t.latency, t.tail = 301, 3
	return true
}

timing_process :: proc "contextless" (t: ^Timing, left, right: [^]f32, n: int) -> bool {
	before := t.latency
	t.blocks += 1
	switch t.rate {
	case 44001, 44008:
		t.latency, t.tail = 512, 3
	case 44002:
		t.latency, t.tail = 0, 0
	case 44003:
		if t.blocks == 2 {t.latency = 512}
	case 44004:
		t.latency = 512 if t.blocks == 1 else 0
	case 44005:
		t.latency = 500000
	case 44006:
		if t.blocks == 2 {t.tail = 3}
	case 44007:
		t.tail = 500000
	}
	if t.latency > 0 && t.latency <= len(t.delay) {
		for i in 0 ..< n {
			old := t.delay[t.write]
			t.delay[t.write] = {left[i], right[i]}
			left[i], right[i] = old[0], old[1]
			t.write = (t.write + 1) % int(t.latency)
		}
	}
	return t.latency != before
}
