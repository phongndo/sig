package fixture_entry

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
	if t.rate == 44002 {t.latency, t.tail = 512, 3}
}

timing_process :: proc "contextless" (t: ^Timing, left, right: [^]f32, n: int) -> bool {
	before := t.latency
	t.blocks += 1
	switch t.rate {
	case 44001:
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
	if t.latency == len(t.delay) {
		for i in 0 ..< n {
			old := t.delay[t.write]
			t.delay[t.write] = {left[i], right[i]}
			left[i], right[i] = old[0], old[1]
			t.write = (t.write + 1) % len(t.delay)
		}
	}
	return t.latency != before
}
