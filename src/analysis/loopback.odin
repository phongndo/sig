// Offline correlation on the raw input WAV. The saved samples start
// after the count-in, before any placement correction in the project.
package analysis

import "core:math"

LOOPBACK_RATE :: 48_000
LOOPBACK_FRAMES :: 7 * LOOPBACK_RATE
LOOPBACK_PROBES :: 5
LOOPBACK_LIMIT :: 20 * LOOPBACK_RATE

Loopback_Channel :: struct {
	input_channel, output_channel:                          int, // one-based WAV and reference channels
	delay_frames, spread_frames:                            int,
	probe_frames:                                           [LOOPBACK_PROBES]int,
	inverted:                                               bool,
	peak, min_correlation, max_echo_ratio, max_other_ratio: f64,
}

@(private = "file")
STARTS :: [LOOPBACK_PROBES]int{57_600, 109_920, 168_000, 222_720, 276_480}

@(private = "file")
SHAPE :: [?]i32{1, 2, 3, 4, 4, 3, 2, 1}

@(private = "file")
Code :: [256]i32

@(private = "file")
BURST :: len(Code) * len(SHAPE)

@(private = "file")
STEP :: 2

// Search a little beyond the legal correction, never clamp an
// out-of-range arrival to the nearest legal lag.
@(private = "file")
SEARCH :: LOOPBACK_RATE + 2 * STEP

// Each output and probe has its own balanced sign sequence. Uneven spacing
// and distinct codes prevent a missing burst from slipping by one period.
// Stagger the channels so an ADC with both outputs summed is identifiable.
@(private = "file")
probe :: proc(index, side: int) -> (start: int, code: Code) {
	starts := STARTS
	start = starts[index] + side * 3072
	for &v, i in code {v = 1 if i % 2 == 0 else -1}
	x := u32((2 * index + side + 1) * 0x9e3779b9)
	for i := len(code) - 1; i > 0; i -= 1 {
		x ~= x << 13
		x ~= x >> 17
		x ~= x << 5
		j := int(x) % (i + 1)
		code[i], code[j] = code[j], code[i]
	}
	return
}

// Interleaved stereo PCM16, peak 1024 (-30.1 dBFS), owned by the caller.
loopback_reference :: proc() -> []i16 {
	pcm := make([]i16, 2 * LOOPBACK_FRAMES)
	for index in 0 ..< LOOPBACK_PROBES {
		for side in 0 ..< 2 {
			start, code := probe(index, side)
			for sign, i in code {
				for weight, j in SHAPE {
					pcm[2 * (start + i * len(SHAPE) + j) + side] = i16(sign * weight * 256)
				}
			}
		}
	}
	return pcm
}

// For the broad search prefilter once by the eight-sample pulse shape,
// then slide the signed chips on a two-frame grid. The largest possible
// dot product is 32768 * 20 * 256, within signed 32-bit range. Keep the
// strongest competitor outside the main lobe, even if its polarity differs.
@(private = "file")
find_probe :: proc(
	filtered, scratch: []i32,
	frames, start: int,
	code: ^Code,
) -> (
	lag: int,
	peak, echo: i32,
) {
	lo, hi := start - SEARCH, min(start + SEARCH, frames - BURST)
	scores := scratch[:(hi - lo) / STEP + 1]
	for &s in scores {s = 0}
	for sign, i in code^ {
		base := (lo + i * len(SHAPE)) / STEP
		row := filtered[base:base + len(scores)]
		for &s, j in scores {s += sign * row[j]}
	}
	winner := 0
	for s, i in scores {
		if abs(s) > peak {winner, peak = i, abs(s)}
	}
	for s, i in scores {
		if abs(i - winner) * STEP >= len(SHAPE) {echo = max(echo, abs(s))}
	}
	lag = winner * STEP - SEARCH
	return
}

// Refine the winning match at every integer frame, measuring confidence
// against the complete local waveform. Balance removes DC from the dot.
@(private = "file")
refine :: proc(
	pcm: []i16,
	channels, side, start, guess: int,
	code: ^Code,
) -> (
	lag: int,
	correlation: f64,
	inverted: bool,
) {
	best: i32
	last := min(guess + STEP, len(pcm) / channels - BURST - start)
	for d in guess - STEP ..= last {
		dot: i32
		at := (start + d) * channels + side
		for sign in code^ {
			for weight in SHAPE {
				dot += sign * weight * i32(pcm[at])
				at += channels
			}
		}
		if abs(dot) > abs(best) {best, lag = dot, d}
	}
	power: f64
	for i in 0 ..< BURST {
		v := f64(pcm[(start + lag + i) * channels + side])
		power += v * v
	}
	energy: f64
	for w in SHAPE {energy += f64(w * w)}
	if power > 0 {correlation = f64(abs(best)) / math.sqrt(power * energy * len(Code))}
	inverted = best < 0
	return
}

@(private = "file")
measure_channel :: proc(
	pcm: []i16,
	channels, side, output: int,
	filtered, scratch: []i32,
) -> (
	result: Loopback_Channel,
	err: string,
) {
	result.input_channel, result.output_channel = side + 1, output + 1
	peak: i32
	frames := len(pcm) / channels
	for i in 0 ..< frames {peak = max(peak, abs(i32(pcm[i * channels + side])))}
	if peak >=
	   32760 {return {}, "loopback take clipped or near full scale. Lower the return level"}
	result.peak = f64(peak) / 32768
	for &v, i in filtered {
		v = 0
		for w, j in SHAPE {v += w * i32(pcm[(i * STEP + j) * channels + side])}
	}
	result.min_correlation = 1
	for &delay, i in result.probe_frames {
		start, code := probe(i, output)
		guess, direct, echo := find_probe(filtered, scratch, frames, start, &code)
		other_start, other_code := probe(i, 1 - output)
		other_lag, other, _ := find_probe(filtered, scratch, frames, other_start, &other_code)
		// At least about -60 dBFS of matched signal. Noise alone must not
		// qualify a very quiet recording, even if its loudest peak is high.
		floor :: 8 * 60 * len(Code)
		if other >= floor && other > direct {
			_, score, _ := refine(pcm, channels, side, other_start, other_lag, &other_code)
			if score >= 0.75 {
				return {}, "wrong loopback output. Check channel selection and swapped cables"
			}
		}
		if direct < floor {
			return {},
				"loopback probe missing or too quiet. Check the raw take and count-in from frame zero"
		}
		lag, score, inverted := refine(pcm, channels, side, start, guess, &code)
		// A one-frame truncation can still resemble an arrival one frame
		// early. Require ten milliseconds of recorded margin after it.
		if start + lag + BURST + LOOPBACK_RATE / 100 > frames {
			return {}, "loopback probe cut short. Record the full seven-second reference"
		}
		if score < 0.75 {
			return {}, "weak loopback match. Check noise, count-in, reference and 48 kHz clocks"
		}
		if abs(lag) >
		   LOOPBACK_RATE {return {}, "loopback delay exceeds the one-second correction range"}
		if i > 0 &&
		   inverted != result.inverted {return {}, "loopback polarity changed during the take"}
		result.inverted = inverted
		result.min_correlation = min(result.min_correlation, score)
		result.max_echo_ratio = max(result.max_echo_ratio, f64(echo) / f64(direct))
		result.max_other_ratio = max(result.max_other_ratio, f64(other) / f64(direct))
		if result.max_other_ratio > 0.40 {
			return {}, "loopback channels are mixed. Check bleed and turn off input monitoring"
		}
		if result.max_echo_ratio > 0.45 {
			return {}, "ambiguous loopback echo. Turn off direct and software input monitoring"
		}
		delay = lag
	}
	ordered := result.probe_frames
	for i in 1 ..< len(ordered) {
		for j := i; j > 0 && ordered[j] < ordered[j - 1]; j -= 1 {
			ordered[j], ordered[j - 1] = ordered[j - 1], ordered[j]
		}
	}
	result.delay_frames = ordered[len(ordered) / 2]
	result.spread_frames = ordered[len(ordered) - 1] - ordered[0]
	if result.spread_frames > 16 {
		return {},
			"loopback timing varies by more than 16 frames. Check dropouts and device clocks"
	}
	return
}

// Measure the original, interleaved PCM16 take. In stereo, measure both
// cable paths. A mono file needs an explicit one-based reference output.
// The caller owns the returned slice. Any ambiguous probe invalidates
// the whole recommendation, even if the other route looks clean.
measure_loopback :: proc(
	pcm: []i16,
	rate, channels: int,
	output := 0,
) -> (
	rows: []Loopback_Channel,
	delay: int,
	err: string,
) {
	if rate != LOOPBACK_RATE {return nil, 0, "expected the original 48 kHz loopback take"}
	if channels == 1 {
		if output != 1 &&
		   output !=
			   2 {return nil, 0, "mono takes require --channel 1 or 2 for the connected output"}
	} else if channels != 2 || output != 0 {
		return nil, 0, "use both channels for stereo loopback. Use --channel only with a mono take"
	}
	frames := len(pcm) / channels
	if frames < LOOPBACK_FRAMES - LOOPBACK_RATE || len(pcm) % channels != 0 {
		return nil, 0, "short loopback take. Record the full seven-second reference"
	}
	if frames > LOOPBACK_LIMIT {return nil, 0, "loopback take exceeds 20 seconds"}
	filtered := make([]i32, (frames - len(SHAPE)) / STEP + 1)
	defer delete(filtered)
	scratch := make([]i32, 2 * SEARCH / STEP + 1)
	defer delete(scratch)
	rows = make([]Loopback_Channel, channels)
	for &row, side in rows {
		source := side if channels == 2 else output - 1
		row, err = measure_channel(pcm, channels, side, source, filtered, scratch)
		if err != "" {delete(rows); return nil, 0, err}
	}
	delay = rows[0].delay_frames
	if channels == 2 {
		if abs(delay - rows[1].delay_frames) > 8 {
			delete(rows)
			return nil,
				0,
				"loopback channels disagree by more than eight frames. Check both routes"
		}
		delay = (delay + rows[1].delay_frames) / 2
	}
	return
}
