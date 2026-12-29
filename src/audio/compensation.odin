package audio

// A single post-fader history per source serves every outgoing route,
// including the audible meter tap. Local notes on a receiving bus wait in
// a separate queue before they meet arriving sends. A reset invalidates
// both histories by moving clock to zero, without clearing the buffers.
@(private)
Delay_State :: struct {
	local, tap:              [METER_TRACKS][][2]f32,
	clock, first_wrap, span: int,
	priming:                 bool,
}

// Read before writing. A short delay may take a prefix from history and
// the remainder from this very tile. Missing history after a seek is silent.
@(private)
delay_read :: proc "contextless" (
	history, current: [][2]f32,
	clock, lag: int,
	scratch: ^[TILE][2]f32,
) -> [][2]f32 {
	if lag == 0 {return current}
	out := scratch[:len(current)]
	rest := out
	start := clock - lag
	if start < 0 {
		missing := min(-start, len(out))
		for &s in out[:missing] {s = {}}
		rest = out[missing:]
		start = 0
	}
	if len(rest) == 0 {return out}
	n := min(len(rest), clock - start)
	if n > 0 {
		at := start % len(history)
		first := copy(rest[:n], history[at:])
		copy(rest[first:n], history)
	}
	copy(rest[n:], current)
	return out
}

@(private)
delay_write :: proc "contextless" (history, current: [][2]f32, clock: int) {
	if len(history) == 0 {return}
	skip := max(0, len(current) - len(history))
	at := (clock + skip) % len(history)
	first := copy(history[at:], current[skip:])
	copy(history, current[skip + first:])
}

// Start compressors and FFT partitions at the first nonzero input even
// on isolated stems. Once a limiter is live, continue draining on silence.
@(private)
run_excited :: proc "contextless" (r: ^Rack_State, tile: [][2]f32) {
	from := 0
	if !r.started {
		for from < len(tile) && tile[from] == {} {from += 1}
		if from == len(tile) {return}
		r.started = true
	}
	rack_process(r, tile[from:])
}

// Reset the zero-latency processors at the loop seam as it arrives at
// this particular rack. Keep its limiter and the queued output intact.
// A limiter on its own can process continuously even on a one-frame loop.
@(private)
aligned_rack :: proc "contextless" (r: ^Rack_State, d: ^Delay_State, lag: int, tile: [][2]f32) {
	local := d.clock - lag
	buf := tile
	if local < 0 {
		if -local >= len(buf) {return}
		buf = buf[-local:]
		local = 0
	}
	if d.span > 0 && (r.rack.latency == 0 || r.rack.count > 1) {
		cut := d.first_wrap - local
		if cut < 0 {cut = (cut % d.span + d.span) % d.span}
		for cut < len(buf) {
			if cut > 0 {run_excited(r, buf[:cut])}
			pending := r.started && r.rack.latency > 0
			rack_reset_stages(r, false)
			r.started = pending
			buf = buf[cut:]
			cut = d.span
		}
	}
	run_excited(r, buf)
}
