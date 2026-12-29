// Compiled per-track or master effects chain bridging model.Effect to src/dsp.
// Immutable Rack (including compiled convolver kernels) lives in the caller's
// compile/plan arena; mutable Rack_State is preallocated separately per
// playback/render stream so multiple streams can share one Rack safely.
package audio

import "../dsp"
import "../model"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:strings"

Rack_Kind :: enum {
	Compressor,
	Limiter,
	Convolver,
	EQ,
	Custom_DSP,
}

Rack_Stage :: struct {
	id:           string,
	kind:         Rack_Kind,
	compressor:   dsp.Compressor_Params,
	limiter:      dsp.Limiter_Config,
	convolver:    dsp.Convolver_Params,
	eq:           dsp.EQ_Params,
	custom_dsp:   dsp.Custom_DSP_Params,
	custom_asset: string,
	kernel:       ^dsp.Convolver_Kernel, // immutable; shared across Rack_State instances
	latency:      int,
	tail:         int,
}

// Immutable compiled effects chain for one owner ("" = master, else track ID).
Rack :: struct {
	rate:    int,
	latency: int, // total chain latency in frames
	tail:    int, // total chain ring-out/delay tail in frames
	count:   int,
	stages:  [model.MAX_TRACK_EFFECTS]Rack_Stage,
}

// Mutable per-stream runtime state for a compiled Rack. Exclusively owned by
// one processing thread; zero allocations during rack_reset or rack_process.
Rack_State :: struct {
	rack:              ^Rack,
	started:           bool, // track route has delivered its first nonzero frame
	compressors:       [model.MAX_TRACK_EFFECTS]dsp.Compressor,
	limiters:          [model.MAX_TRACK_EFFECTS]^dsp.Limiter,
	convolvers:        [model.MAX_TRACK_EFFECTS]^dsp.Convolver_State,
	eqs:               [model.MAX_TRACK_EFFECTS]dsp.EQ,
	custom_dsps:       [model.MAX_TRACK_EFFECTS]^dsp.Custom_DSP,
	gain_reduction_db: [model.MAX_TRACK_EFFECTS]f32, // per-stage peak GR in last block (<= 0 dB)
	last_reduction_db: f32, // deepest GR across all stages in last block (<= 0 dB)
}

@(private = "file")
rack_validate_params :: proc(fx: ^model.Effect) -> string {
	specs := model.effect_parameters(fx.kind)
	if len(specs) == 0 {return "unknown effect kind"}
	seen: [16]bool
	for p in fx.parameters {
		idx := -1
		for s, i in specs {
			if s.name == p.name {idx = i; break}
		}
		if idx < 0 {return "unknown effect parameter"}
		if seen[idx] {return "duplicate effect parameter"}
		seen[idx] = true
		spec := specs[idx]
		if math.is_nan(p.value) || math.is_inf(p.value) {return "non-finite effect parameter"}
		if p.value < spec.minimum || p.value > spec.maximum {
			return "effect parameter out of range"
		}
		if spec.unit == "bool" && p.value != 0.0 && p.value != 1.0 {
			return "boolean effect parameter must be 0 or 1"
		}
		if fx.kind == "compressor" &&
		   spec.name == "detector_hp" &&
		   p.value != 0.0 &&
		   p.value < 20.0 {
			return "detector_hp must be 0 or 20..500 Hz"
		}
		if fx.kind == "eq" && spec.name == "high_pass_hz" && p.value != 0.0 && p.value < 20.0 {
			return "high_pass_hz must be 0 or 20..500 Hz"
		}
	}
	if fx.kind == "convolver" {
		if model.effect_value(fx, "ir_end") - model.effect_value(fx, "ir_start") < 0.009999 {
			return "convolver ir_end must exceed ir_start"
		}
	}
	return ""
}

@(private = "file")
rack_normalize_wav_ir :: proc(ir: [][2]f32) {
	if len(ir) == 0 {return}
	energy_l, energy_r: f64
	for s in ir {
		energy_l += f64(s.x) * f64(s.x)
		energy_r += f64(s.y) * f64(s.y)
	}
	// Cap both stereo RMS energy and per-channel L2 norm at <= 1.0.
	max_l2 := max(math.sqrt(energy_l), math.sqrt(energy_r))
	if max_l2 > 1.0 {
		scale := f32(1.0 / max_l2)
		for &s in ir {
			s.x *= scale
			s.y *= scale
		}
	}
}

@(private = "file")
rack_resample_ir :: proc(sample: Sample, target_rate: int) -> ([][2]f32, string) {
	if len(sample.frames) <= 1 {return nil, "empty impulse response"}
	src_len := len(sample.frames) - 1 // exclude trailing interpolation sentinel
	if sample.rate == target_rate {
		if src_len > dsp.CONVOLVER_MAX_IR {
			return nil, "impulse response exceeds 10s limit at 48 kHz"
		}
		// May alias a sampler voice. The caller copies it before normalization.
		return sample.frames[:src_len], ""
	}

	dst_len_f := math.round(f64(src_len) * f64(target_rate) / f64(sample.rate))
	if math.is_nan(dst_len_f) || math.is_inf(dst_len_f) || dst_len_f > f64(dsp.CONVOLVER_MAX_IR) {
		return nil, "impulse response exceeds 10s limit at 48 kHz"
	}
	dst_len := max(1, int(dst_len_f))
	if dst_len > dsp.CONVOLVER_MAX_IR {
		return nil, "impulse response exceeds 10s limit at 48 kHz"
	}
	out, err := make([][2]f32, dst_len)
	if err != nil {return nil, "cannot allocate resampled impulse response"}

	// Low-pass before decimation. Linear point sampling can lose a
	// reflection entirely if it falls between output frames. Scale the
	// impulse for a constant passband transfer across rates. The window
	// table keeps transcendental functions out of the inner tap loop.
	LOBES :: 16
	PHASES :: 512
	table, table_err := make([]f64, LOBES * PHASES + 1)
	if table_err != nil {return nil, "cannot allocate impulse resampling filter"}
	table[0] = 1
	for i in 1 ..< len(table) {
		x := math.PI * f64(i) / PHASES
		win := 0.42 + 0.5 * math.cos(x / LOBES) + 0.08 * math.cos(2 * x / LOBES)
		table[i] = win * math.sin(x) / x
	}
	step := f64(sample.rate) / f64(target_rate)
	cutoff := min(1.0, 1.0 / step)
	radius := int(math.ceil(LOBES / cutoff))
	gain := min(step, 1.0)
	for &frame, i in out {
		pos := f64(i) * step
		start := max(0, int(pos) - radius)
		stop := min(src_len, int(pos) + radius + 1)
		sum: [2]f64
		for j in start ..< stop {
			u := abs(pos - f64(j)) * cutoff * PHASES
			k := int(u)
			if k >= len(table) - 1 {continue}
			weight := table[k] + (table[k + 1] - table[k]) * (u - f64(k))
			sum.x += weight * f64(sample.frames[j].x)
			sum.y += weight * f64(sample.frames[j].y)
		}
		frame = {f32(sum.x * gain), f32(sum.y * gain)}
	}
	return out, ""
}

Convolver_Shape :: struct {
	ir_start:    f64,
	ir_end:      f64,
	fade_in_ms:  f64,
	fade_out_ms: f64,
	reverse:     bool,
	env_pts:     [3][2]f64, // optional multipoint envelope breakpoints {x in (0,1), y in [0,1]}
}

// Evaluate custom multipoint envelope gain at normalized position frac in [0, 1]
// along the trimmed impulse. Active points (x > 0) are sorted by x and connected
// with smooth cosine segments from (0, 1) through each point to (1, 1).
convolver_multipoint_gain :: proc "contextless" (pts: [3][2]f64, frac: f64) -> f64 {
	// Collect and insertion-sort up to 3 active breakpoints.
	active: [5][2]f64
	n := 0
	active[n] = {0.0, 1.0}; n += 1
	for p in pts {
		if p[0] <= 0.001 || p[0] >= 0.999 {continue}
		x := clamp(p[0], 0.001, 0.999)
		y := clamp(p[1], 0.0, 1.0)
		// Insert sorted by x
		ins := n
		for ins > 1 && active[ins - 1][0] > x {
			active[ins] = active[ins - 1]
			ins -= 1
		}
		active[ins] = {x, y}
		n += 1
	}
	if n == 1 {return 1.0}
	active[n] = {1.0, 1.0}; n += 1
	f := clamp(frac, 0.0, 1.0)
	for i in 0 ..< n - 1 {
		x0, y0 := active[i][0], active[i][1]
		x1, y1 := active[i + 1][0], active[i + 1][1]
		if f <= x1 || i == n - 2 {
			span := max(1e-6, x1 - x0)
			u := clamp((f - x0) / span, 0.0, 1.0)
			s := 0.5 - 0.5 * math.cos(math.PI * u)
			return y0 + (y1 - y0) * s
		}
	}
	return 1.0
}

// Non-destructively trim, reverse, and fade an impulse response, then L2-normalize.
// Shared between the DSP compiler and desktop IR waveform preview so what you see
// in the Convolver editor is bit-identical to what the audio engine convolves.
shape_impulse :: proc(
	raw: [][2]f32,
	rate: int,
	shape: Convolver_Shape,
	allocator := context.allocator,
) -> (
	[][2]f32,
	string,
) {
	if len(raw) == 0 {return nil, "empty impulse response"}
	total := len(raw)
	lo := clamp(int(math.floor(shape.ir_start * f64(total))), 0, total - 1)
	hi := clamp(int(math.ceil(shape.ir_end * f64(total))), lo + 1, total)
	n := hi - lo
	out, err := make([][2]f32, n, allocator)
	if err != nil {return nil, "cannot allocate shaped impulse response"}
	if shape.reverse {
		for i in 0 ..< n {
			out[i] = raw[hi - 1 - i]
		}
	} else {
		copy(out, raw[lo:hi])
	}
	fade_in := clamp(int(math.round(shape.fade_in_ms * f64(rate) / 1000.0)), 0, n)
	if fade_in > 0 {
		for i in 0 ..< fade_in {
			t := f32(i) / f32(fade_in)
			g := t * t * (3.0 - 2.0 * t)
			out[i] *= g
		}
	}
	fade_out := clamp(int(math.round(shape.fade_out_ms * f64(rate) / 1000.0)), 0, n)
	if fade_out > 0 {
		for i in 0 ..< fade_out {
			t := f32(i) / f32(fade_out)
			g := t * t * (3.0 - 2.0 * t)
			out[n - 1 - i] *= g
		}
	}
	has_env := false
	for p in shape.env_pts {if p[0] > 0.001 && p[0] < 0.999 {has_env = true; break}}
	if has_env && n > 1 {
		inv := 1.0 / f64(n - 1)
		for i in 0 ..< n {
			g := f32(convolver_multipoint_gain(shape.env_pts, f64(i) * inv))
			out[i] *= g
		}
	}
	rack_normalize_wav_ir(out)
	return out, ""
}

// Compute a display peak envelope for a convolver's impulse response (built-in or WAV).
convolver_waveform_peaks :: proc(
	root, asset: string,
	rate: int,
	shape: Convolver_Shape,
	bins: int,
	allocator := context.allocator,
) -> (
	[]f32,
	string,
) {
	peaks, _, err := convolver_waveform_info(root, asset, rate, shape, bins, allocator)
	return peaks, err
}

// Compute normalized stereo-max waveform peaks AND the raw impulse duration in ms
// for interactive Convolver envelope editing on the control thread.
convolver_waveform_info :: proc(
	root, asset: string,
	rate: int,
	shape: Convolver_Shape,
	bins: int,
	allocator := context.allocator,
) -> (
	[]f32,
	f64,
	string,
) {
	if bins < 1 || asset == "" {return nil, 0, ""}
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)
	cache := Rack_Cache {
		budget = 64 << 20,
		temp   = temp,
	}
	raw: [][2]f32
	err: string
	{
		context.allocator = temp
		raw, err = rack_impulse(&cache, root, asset, rate)
	}
	if err != "" {return nil, 0, strings.clone(err, allocator)}
	raw_ms := f64(len(raw)) * 1000.0 / f64(max(1, rate))
	shaped, serr := shape_impulse(raw, rate, shape, temp)
	if serr != "" {return nil, raw_ms, strings.clone(serr, allocator)}
	out, aerr := make([]f32, bins, allocator)
	if aerr != nil {return nil, raw_ms, "cannot allocate waveform peaks"}
	n := len(shaped)
	max_peak: f32 = 0
	for b in 0 ..< bins {
		s0 := b * n / bins
		s1 := max(s0 + 1, (b + 1) * n / bins)
		if s1 > n {s1 = n}
		pk: f32 = 0
		for i in s0 ..< s1 {
			v := max(abs(shaped[i].x), abs(shaped[i].y))
			if v > pk {pk = v}
		}
		out[b] = pk
		if pk > max_peak {max_peak = pk}
	}
	if max_peak > 1e-6 {
		inv := 1.0 / max_peak
		for &v in out {v *= inv}
	}
	return out, raw_ms, ""
}

// Evaluate exact composite 4-band + HPF parametric EQ response (dB) across freqs_hz.
eq_response_curve :: proc(p: dsp.EQ_Params, rate: int, freqs_hz: []f64, out_db: []f64) {
	eq: dsp.EQ
	if !dsp.eq_init(&eq, rate, p) {return}
	n := min(len(freqs_hz), len(out_db))
	for i in 0 ..< n {
		out_db[i] = dsp.eq_magnitude_db(&eq, freqs_hz[i])
	}
}

eq_params_from_effect :: proc(fx: ^model.Effect) -> dsp.EQ_Params {
	return {
		high_pass_hz = model.effect_value(fx, "high_pass_hz"),
		band1_freq = model.effect_value(fx, "band1_freq"),
		band1_gain = model.effect_value(fx, "band1_gain"),
		band2_freq = model.effect_value(fx, "band2_freq"),
		band2_gain = model.effect_value(fx, "band2_gain"),
		band2_q = model.effect_value(fx, "band2_q"),
		band3_freq = model.effect_value(fx, "band3_freq"),
		band3_gain = model.effect_value(fx, "band3_gain"),
		band3_q = model.effect_value(fx, "band3_q"),
		band4_freq = model.effect_value(fx, "band4_freq"),
		band4_gain = model.effect_value(fx, "band4_gain"),
		output_db = model.effect_value(fx, "output_db"),
	}
}

// One compilation owns one view of each asset and one shared read budget.
// IR spectra can be shared across tracks. State and gain never are.
@(private)
Rack_Cache :: struct {
	samples:  map[string]Sample_Slot,
	budget:   int,
	temp:     mem.Allocator,
	impulses: [model.MAX_CONVOLVERS]struct {
		id:     string,
		delay:  int,
		shape:  Convolver_Shape,
		raw:    [][2]f32,
		ir:     [][2]f32,
		kernel: ^dsp.Convolver_Kernel,
	},
	count:    int,
}

@(private = "file")
rack_impulse :: proc(cache: ^Rack_Cache, root, id: string, rate: int) -> ([][2]f32, string) {
	if strings.has_prefix(id, ":") {return dsp.room_ir(rate, id[1:])}
	sample := cache.samples[id].data
	borrowed := sample.frames != nil
	if !borrowed {
		why: string
		sample, why = load_sample(root, id, &cache.budget, ir_rate = rate)
		if why != "" {return nil, fmt.aprintf("assets/%s.wav: %s", id, why)}
	}
	ir, err := rack_resample_ir(sample, rate)
	if err != "" {return nil, err}
	if borrowed && sample.rate == rate {
		writable, alloc_err := make([][2]f32, len(ir))
		if alloc_err != nil {return nil, "cannot allocate impulse response"}
		copy(writable, ir)
		ir = writable
	}
	rack_normalize_wav_ir(ir)
	return ir, ""
}

@(private = "file")
rack_kernel :: proc(
	cache: ^Rack_Cache,
	root, id: string,
	rate, delay: int,
	shape: Convolver_Shape,
	dry: bool,
) -> (
	^dsp.Convolver_Kernel,
	string,
) {
	raw: [][2]f32
	for entry in cache.impulses[:cache.count] {
		if entry.id != id {continue}
		raw = entry.raw
		if entry.delay == delay && entry.shape == shape && entry.kernel != nil && !dry {
			return entry.kernel, ""
		}
	}
	if cache.count == len(cache.impulses) {return nil, "too many convolvers"}
	if raw == nil {
		err: string
		{
			context.allocator = cache.temp
			raw, err = rack_impulse(cache, root, id, rate)
		}
		if err != "" {return nil, strings.clone(err)}
	}
	ir: [][2]f32
	is_default :=
		shape.ir_start == 0.0 &&
		shape.ir_end == 1.0 &&
		shape.fade_in_ms == 0.0 &&
		shape.fade_out_ms == 0.0 &&
		!shape.reverse
	if is_default {
		ir = raw
	} else {
		serr: string
		ir, serr = shape_impulse(raw, rate, shape, cache.temp)
		if serr != "" {return nil, strings.clone(serr)}
	}
	if len(ir) + delay > dsp.CONVOLVER_MAX_IR {
		return nil, "impulse response exceeds 480000 frames including pre-delay"
	}
	entry := &cache.impulses[cache.count]
	cache.count += 1
	entry.id, entry.delay, entry.shape, entry.raw, entry.ir = id, delay, shape, raw, ir
	if dry {return nil, ""}
	kernel, err := dsp.convolver_kernel_init(ir, delay)
	entry.kernel = kernel
	return kernel, err
}

// Compile all enabled effects for owner ("" = master, else track ID) into an
// immutable Rack in the active allocator (outside RT). Returns (nil, "") when
// no enabled effects match owner.
compile_rack :: proc(
	effects: []model.Effect,
	owner: string,
	root: string,
	rate: int,
) -> (
	^Rack,
	string,
) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	cache := Rack_Cache {
		budget = 128 << 20,
		temp   = vm.arena_allocator(&scratch),
	}
	return compile_owner(effects, owner, root, rate, &cache)
}

@(private)
compile_owner :: proc(
	effects: []model.Effect,
	owner, root: string,
	rate: int,
	cache: ^Rack_Cache,
) -> (
	^Rack,
	string,
) {
	if rate < MIN_RATE || rate > MAX_RATE {
		return nil, "invalid sample rate"
	}

	matched := 0
	for fx in effects {
		if fx.track == owner && !fx.bypassed {
			matched += 1
		}
	}
	if matched == 0 {
		return nil, ""
	}
	if matched > model.MAX_TRACK_EFFECTS {
		return nil, "too many effects on chain"
	}

	rack_alloc := context.allocator

	r, alloc_err := new(Rack, rack_alloc)
	if alloc_err != nil {return nil, "cannot allocate rack"}
	r.rate = rate

	convolver_count := 0
	seen_limiter := false

	for &fx in effects {
		if fx.track != owner || fx.bypassed {continue}
		if seen_limiter {
			return nil, "active limiter must be the last active processor in its chain"
		}
		if why := rack_validate_params(&fx); why != "" {
			return nil, why
		}

		stage := &r.stages[r.count]
		stage.id = strings.clone(fx.id, rack_alloc)

		switch fx.kind {
		case "compressor":
			if fx.asset != "" {return nil, "compressor does not accept an asset"}
			stage.kind = .Compressor
			stage.compressor = dsp.Compressor_Params {
				threshold_db = model.effect_value(&fx, "threshold_db"),
				ratio        = model.effect_value(&fx, "ratio"),
				knee_db      = model.effect_value(&fx, "knee_db"),
				attack_ms    = model.effect_value(&fx, "attack_ms"),
				release_ms   = model.effect_value(&fx, "release_ms"),
				makeup_db    = model.effect_value(&fx, "makeup_db"),
				mix          = model.effect_value(&fx, "mix"),
				detector_hp  = model.effect_value(&fx, "detector_hp"),
				bypass       = false,
			}
			stage.latency = 0
			stage.tail = 0

		case "limiter":
			if fx.asset != "" {return nil, "limiter does not accept an asset"}
			stage.kind = .Limiter
			stage.limiter = dsp.Limiter_Config {
				ceiling_db   = f32(model.effect_value(&fx, "ceiling_db")),
				drive_db     = f32(model.effect_value(&fx, "drive_db")),
				release_ms   = f32(model.effect_value(&fx, "release_ms")),
				lookahead_ms = f32(model.effect_value(&fx, "lookahead_ms")),
				true_peak    = model.effect_value(&fx, "true_peak") >= 0.5,
			}
			probe: dsp.Limiter
			if !dsp.limiter_init(&probe, rate, stage.limiter) {
				return nil, "cannot initialize limiter"
			}
			lat := dsp.limiter_latency(&probe)
			stage.latency = lat
			stage.tail = lat
			seen_limiter = true

		case "eq":
			if fx.asset != "" {return nil, "eq does not accept an asset"}
			stage.kind = .EQ
			stage.eq = dsp.EQ_Params {
				high_pass_hz = model.effect_value(&fx, "high_pass_hz"),
				band1_freq   = model.effect_value(&fx, "band1_freq"),
				band1_gain   = model.effect_value(&fx, "band1_gain"),
				band2_freq   = model.effect_value(&fx, "band2_freq"),
				band2_gain   = model.effect_value(&fx, "band2_gain"),
				band2_q      = model.effect_value(&fx, "band2_q"),
				band3_freq   = model.effect_value(&fx, "band3_freq"),
				band3_gain   = model.effect_value(&fx, "band3_gain"),
				band3_q      = model.effect_value(&fx, "band3_q"),
				band4_freq   = model.effect_value(&fx, "band4_freq"),
				band4_gain   = model.effect_value(&fx, "band4_gain"),
				output_db    = model.effect_value(&fx, "output_db"),
			}
			stage.latency = 0
			stage.tail = 0

		case "convolver":
			convolver_count += 1
			if convolver_count > model.MAX_CONVOLVERS {
				return nil, "too many convolvers"
			}
			if fx.asset == "" {
				return nil, "convolver requires an impulse asset"
			}
			stage.kind = .Convolver
			wet := f32(model.effect_value(&fx, "wet"))
			has_dry := model.effect_has_param(&fx, "dry")
			dry := f32(model.effect_value(&fx, "dry"))
			gain_db := model.effect_value(&fx, "gain_db")
			pre_delay_ms := model.effect_value(&fx, "pre_delay_ms")
			pre_delay := max(0, int(math.round(pre_delay_ms * f64(rate) / 1000.0)))
			shape := Convolver_Shape {
				ir_start    = model.effect_value(&fx, "ir_start"),
				ir_end      = model.effect_value(&fx, "ir_end"),
				fade_in_ms  = model.effect_value(&fx, "fade_in_ms"),
				fade_out_ms = model.effect_value(&fx, "fade_out_ms"),
				reverse     = model.effect_value(&fx, "reverse") >= 0.5,
				env_pts     = {
					{model.effect_value(&fx, "env1_x"), model.effect_value(&fx, "env1_y")},
					{model.effect_value(&fx, "env2_x"), model.effect_value(&fx, "env2_y")},
					{model.effect_value(&fx, "env3_x"), model.effect_value(&fx, "env3_y")},
				},
			}
			stage.convolver = dsp.Convolver_Params {
				wet     = wet,
				gain    = f32(math.pow(10.0, gain_db / 20.0)),
				dry     = dry,
				has_dry = has_dry,
			}

			kernel, kerr := rack_kernel(cache, root, fx.asset, rate, pre_delay, shape, wet == 0)
			if kerr != "" {return nil, kerr}
			if kernel != nil {
				stage.kernel = kernel
				stage.latency = dsp.convolver_latency()
				stage.tail = max(0, kernel.total_frames - 1)
			}

		case "custom_dsp":
			stage.kind = .Custom_DSP
			stage.custom_asset = fx.asset
			stage.custom_dsp = dsp.Custom_DSP_Params {
				drive     = model.effect_value(&fx, "drive"),
				bias      = model.effect_value(&fx, "bias"),
				fold      = model.effect_value(&fx, "fold"),
				crush     = model.effect_value(&fx, "crush"),
				bits      = model.effect_value(&fx, "bits"),
				width     = model.effect_value(&fx, "width"),
				tone_hz   = model.effect_value(&fx, "tone_hz"),
				mix       = model.effect_value(&fx, "mix"),
				output_db = model.effect_value(&fx, "output_db"),
			}
			if _, cerr := dsp.custom_dsp_compile(fx.asset); cerr != "" {
				return nil, cerr
			}
			stage.latency = 0
			stage.tail = 0

		case:
			return nil, "unknown effect kind"
		}

		r.latency += stage.latency
		r.tail += stage.tail
		r.count += 1
	}

	return r, ""
}

// Preallocate mutable runtime state for one playback/render stream sharing r.
new_rack_state :: proc(r: ^Rack, allocator := context.allocator) -> (^Rack_State, string) {
	if r == nil {return nil, "missing rack"}
	st, err := new(Rack_State, allocator)
	if err != nil {return nil, "cannot allocate rack state"}
	st.rack = r

	for i in 0 ..< r.count {
		stg := &r.stages[i]
		switch stg.kind {
		case .Compressor:
			if !dsp.compressor_init(&st.compressors[i], r.rate, stg.compressor) {
				return nil, "cannot initialize compressor state"
			}
		case .Limiter:
			lim, lim_err := new(dsp.Limiter, allocator)
			if lim_err != nil {return nil, "cannot allocate limiter state"}
			st.limiters[i] = lim
			if !dsp.limiter_init(lim, r.rate, stg.limiter) {
				return nil, "cannot initialize limiter state"
			}
		case .Convolver:
			if stg.kernel == nil {continue}
			cs, cerr := dsp.convolver_state_init(stg.kernel, allocator)
			if cerr != "" {return nil, cerr}
			st.convolvers[i] = cs
		case .EQ:
			if !dsp.eq_init(&st.eqs[i], r.rate, stg.eq) {
				return nil, "cannot initialize EQ state"
			}
		case .Custom_DSP:
			cd, cd_err := new(dsp.Custom_DSP, allocator)
			if cd_err != nil {return nil, "cannot allocate custom DSP state"}
			if perr := dsp.custom_dsp_prepare(cd, f64(r.rate), stg.custom_asset, stg.custom_dsp);
			   perr != "" {return nil, perr}
			st.custom_dsps[i] = cd
		}
	}
	return st, ""
}

// Real-time safe bounded reset: clears envelopes, lookahead buffers, and
// convolver head/FDL valid count without allocating or zeroing large FDL arrays.
rack_reset :: proc "contextless" (state: ^Rack_State) {
	rack_reset_stages(state, true)
}

@(private)
rack_reset_stages :: proc "contextless" (state: ^Rack_State, reset_limiter: bool) {
	if state == nil || state.rack == nil {return}
	r := state.rack
	state.started = false
	for i in 0 ..< r.count {
		switch r.stages[i].kind {
		case .Compressor:
			dsp.compressor_reset(&state.compressors[i])
		case .Limiter:
			if reset_limiter {dsp.limiter_reset(state.limiters[i])}
		case .Convolver:
			dsp.convolver_reset(state.convolvers[i])
		case .EQ:
			dsp.eq_reset(&state.eqs[i])
		case .Custom_DSP:
			dsp.custom_dsp_reset(state.custom_dsps[i])
		}
		state.gain_reduction_db[i] = 0.0
	}
	state.last_reduction_db = 0.0
}

// Real-time safe in-place stereo processing in exact project stage order.
// Never skips processing on silent blocks so tails and lookahead delays drain.
rack_process :: proc "contextless" (state: ^Rack_State, buf: [][2]f32) {
	if state == nil || state.rack == nil || len(buf) == 0 {return}
	r := state.rack
	deepest: f32 = 0.0
	for i in 0 ..< r.count {
		stg := &r.stages[i]
		switch stg.kind {
		case .Compressor:
			m := dsp.compressor_process(&state.compressors[i], buf)
			state.gain_reduction_db[i] = m.peak_reduction_db
			if m.peak_reduction_db < deepest {deepest = m.peak_reduction_db}
		case .Limiter:
			m := dsp.limiter_process(state.limiters[i], buf)
			state.gain_reduction_db[i] = m.gain_reduction_db
			if m.gain_reduction_db < deepest {deepest = m.gain_reduction_db}
		case .Convolver:
			if stg.kernel != nil {
				dsp.convolver_process(stg.kernel, state.convolvers[i], buf, stg.convolver)
			} else if stg.convolver.gain != 1 {
				// A static dry mix retains the output gain, with no reverb tail.
				for &s in buf {s *= stg.convolver.gain}
			}
			state.gain_reduction_db[i] = 0.0
		case .EQ:
			dsp.eq_process(&state.eqs[i], buf)
			state.gain_reduction_db[i] = 0.0
		case .Custom_DSP:
			dsp.custom_dsp_process(state.custom_dsps[i], buf)
			state.gain_reduction_db[i] = 0.0
		}
	}
	state.last_reduction_db = deepest
}
