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
}

Rack_Stage :: struct {
	id:         string,
	kind:       Rack_Kind,
	compressor: dsp.Compressor_Params,
	limiter:    dsp.Limiter_Config,
	convolver:  dsp.Convolver_Params,
	kernel:     ^dsp.Convolver_Kernel, // immutable; shared across Rack_State instances
	latency:    int,
	tail:       int,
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
	dry: bool,
) -> (
	^dsp.Convolver_Kernel,
	string,
) {
	ir: [][2]f32
	for entry in cache.impulses[:cache.count] {
		if entry.id != id {continue}
		ir = entry.ir
		if entry.delay == delay && entry.kernel != nil && !dry {
			return entry.kernel, ""
		}
	}
	if cache.count == len(cache.impulses) {return nil, "too many convolvers"}
	if ir == nil {
		err: string
		{
			context.allocator = cache.temp
			ir, err = rack_impulse(cache, root, id, rate)
		}
		if err != "" {return nil, strings.clone(err)}
	}
	if len(ir) + delay > dsp.CONVOLVER_MAX_IR {
		return nil, "impulse response exceeds 480000 frames including pre-delay"
	}
	entry := &cache.impulses[cache.count]
	cache.count += 1
	entry.id, entry.delay, entry.ir = id, delay, ir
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
			return nil, "active limiter must be the last active processor on master"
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
			if owner != "" {return nil, "limiter is allowed on master only"}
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
			gain_db := model.effect_value(&fx, "gain_db")
			pre_delay_ms := model.effect_value(&fx, "pre_delay_ms")
			pre_delay := max(0, int(math.round(pre_delay_ms * f64(rate) / 1000.0)))
			stage.convolver = dsp.Convolver_Params {
				wet  = wet,
				gain = f32(math.pow(10.0, gain_db / 20.0)),
			}

			kernel, kerr := rack_kernel(cache, root, fx.asset, rate, pre_delay, wet == 0)
			if kerr != "" {return nil, kerr}
			if kernel != nil {
				stage.kernel = kernel
				stage.latency = dsp.convolver_latency()
				stage.tail = max(0, kernel.total_frames - 1)
			}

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
		}
	}
	state.last_reduction_db = deepest
}
