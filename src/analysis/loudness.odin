package analysis

import "core:math"

// BS.1770 stereo K-weighting. The two sections have independent channel state.
// Coefficients follow the sample-rate parameterization in FFmpeg's ebur128
// filter. In particular the RLB numerator is left unnormalized. See docs/loudness.md.
@(private = "file")
K_Section :: struct {
	b0, b1, b2, a1, a2: f64,
	z1, z2:             [2]f64,
}

@(private = "file")
k_section :: proc(rate: int, shelf: bool) -> K_Section {
	f := 1681.974450955533 if shelf else 38.13547087602444
	q := 0.7071752369554196 if shelf else 0.5003270373238773
	k := math.tan(math.PI * f / f64(rate))
	d := 1 + k / q + k * k
	s := K_Section {
		b0 = 1,
		b1 = -2,
		b2 = 1,
		a1 = 2 * (k * k - 1) / d,
		a2 = (1 - k / q + k * k) / d,
	}
	if shelf {
		h := math.pow(10.0, 3.999843853973347 / 20.0)
		b := math.pow(h, 0.4996667741545416)
		s.b0 = (h + b * k / q + k * k) / d
		s.b1 = 2 * (k * k - h) / d
		s.b2 = (h - b * k / q + k * k) / d
	}
	return s
}

@(private = "file")
k_filter :: #force_inline proc(s: ^K_Section, channel: int, x: f64) -> f64 {
	y := s.b0 * x + s.z1[channel]
	s.z1[channel] = s.b1 * x - s.a1 * y + s.z2[channel]
	s.z2[channel] = s.b2 * x - s.a2 * y
	return y
}

// Fixed-state, ungated rolling levels. Initialized outside processing. The two
// outputs are powers, updated on complete 100 ms boundaries. Convert to LUFS
// off the audio thread. No history of the full programme is needed here.
Loudness_Levels :: struct {
	shelf, rlb:               K_Section,
	rate, frames, next, hops: int,
	sum:                      f64,
	ring:                     [30]f64,
	momentary, short_term:    f64,
}

loudness_levels_init :: proc(l: ^Loudness_Levels, rate: int) -> bool {
	l^ = {}
	if rate < 8000 || rate > 192000 {return false}
	l.rate = rate
	l.shelf = k_section(rate, true)
	l.rlb = k_section(rate, false)
	l.next = (rate + 5) / 10
	return true
}

// A true result marks a new reading. Boundaries are rounded from the origin,
// so e.g. 11025 Hz alternates 1103 and 1102 frames without cumulative drift.
loudness_step :: proc(l: ^Loudness_Levels, frame: [2]f32) -> bool {
	if l.rate == 0 {return false}
	for x, i in frame {
		v := f64(x) if !math.is_nan(x) && !math.is_inf(x) else 0
		y := k_filter(&l.rlb, i, k_filter(&l.shelf, i, v))
		l.sum += y * y
	}
	l.frames += 1
	if l.frames != l.next {return false}
	l.ring[l.hops % len(l.ring)] = l.sum
	l.sum = 0
	l.hops += 1
	l.next = ((l.hops + 1) * l.rate + 5) / 10

	// Sum at most 30 positive values afresh. Subtracting outgoing energy from
	// a running total can leave a fictitious noise floor after a loud passage.
	energy: f64
	for i in 1 ..= min(l.hops, len(l.ring)) {
		energy += l.ring[(l.hops - i) % len(l.ring)]
		if i == 4 || i == 30 {
			frames := l.frames - ((l.hops - i) * l.rate + 5) / 10
			if i == 4 {
				l.momentary = energy / f64(frames)
			} else {
				l.short_term = energy / f64(frames)
			}
		}
	}
	return true
}

loudness_lufs :: proc(power: f64) -> Maybe(f64) {
	if power <= 0 {return nil}
	return -0.691 + 10 * math.log10(power)
}

// The offline renderer permits at most 600 seconds. Keep each full block's
// energy for an exact relative gate without a second render or a histogram.
// Initialize at its final address because peak references the embedded kernel.
Loudness_Meter :: struct {
	levels:                        Loudness_Levels,
	kernel:                        True_Peak_Kernel,
	peak:                          True_Peak_Meter,
	power:                         [600 * 10 - 3]f64,
	momentary_max, short_term_max: f64,
	failed:                        bool,
}

Loudness_Report :: struct {
	frames, blocks, gated_blocks: int,
	integrated_lufs:              Maybe(f64),
	momentary_max_lufs:           Maybe(f64),
	short_term_max_lufs:          Maybe(f64),
	true_peak_dbtp:               Maybe(f64),
	peak:                         True_Peak_Report,
}

loudness_init :: proc(m: ^Loudness_Meter, rate: int) -> bool {
	m^ = {}
	if !loudness_levels_init(&m.levels, rate) {return false}
	true_peak_kernel_init(&m.kernel)
	return true_peak_init(&m.peak, &m.kernel)
}

loudness_append :: proc(m: ^Loudness_Meter, frames: [][2]f32) {
	if m.failed || m.peak.flushed {return}
	l := &m.levels
	if l.rate == 0 || len(frames) > 600 * l.rate - l.frames {
		m.failed = true
		return
	}
	true_peak_append(&m.peak, frames)
	for frame in frames {
		if loudness_step(l, frame) && l.hops >= 4 {
			m.power[l.hops - 4] = l.momentary
			m.momentary_max = max(m.momentary_max, l.momentary)
			m.short_term_max = max(m.short_term_max, l.short_term)
		}
	}
}

@(private = "file")
above_gate :: proc(powers: []f64, gate: f64) -> (mean: f64, count: int) {
	for power in powers {
		if power > gate {
			mean += power
			count += 1
		}
	}
	if count > 0 {mean /= f64(count)}
	return
}

loudness_finish :: proc(m: ^Loudness_Meter) -> Loudness_Report {
	if m.failed || m.levels.rate == 0 {return {}}
	r := Loudness_Report {
		frames              = m.levels.frames,
		blocks              = max(m.levels.hops - 3, 0),
		momentary_max_lufs  = loudness_lufs(m.momentary_max),
		short_term_max_lufs = loudness_lufs(m.short_term_max),
		peak                = true_peak_flush(&m.peak),
	}
	if r.peak.peak > 0 {r.true_peak_dbtp = 20 * math.log10(r.peak.peak)}
	absolute := math.pow(10.0, (-70.0 + 0.691) / 10.0)
	blocks := m.power[:r.blocks]
	first, _ := above_gate(blocks, absolute)
	mean, count := above_gate(blocks, max(absolute, first / 10))
	r.gated_blocks = count
	r.integrated_lufs = loudness_lufs(mean)
	return r
}
