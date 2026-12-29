package dsp

import "core:math"

CONVOLVER_BLOCK :: 64 // internal quantum & direct head length
CONVOLVER_MAX_IR :: 480_000 // 10 s @ 48 kHz (ir + static pre_delay)
CONVOLVER_LATENCY :: 0
CONVOLVER_MAX_GAIN :: f32(16.0) // +24 dB output clamp prevents +/-Inf overflow
CONVOLVER_SMOOTH_SAMPLES :: 256 // ~5.3 ms @ 48 kHz click-free wet/gain ramp
CONVOLVER_DENORM :: f32(1e-24) // subnormal flush threshold (~-480 dBFS)

@(private = "file")
CONVOLVER_TIERS :: 4
@(private = "file")
Convolver_Vec :: #simd[4]f32

// Non-uniform deadline-spread Gardner partition schedule (exact [0, 480000) coverage):
//   Head   : direct SIMD FIR       lags [0, 64)          (64 taps)
//   Tier 0 : B=64   (FFT=128)      lags [64, 512)        (<=7 parts, sync every 64f)
//   Tier 1 : B=256  (FFT=512)      lags [512, 2048)      (<=6 parts, spread over 4x64f)
//   Tier 2 : B=1024 (FFT=2048)     lags [2048, 8192)     (<=6 parts, spread over 16x64f)
//   Tier 3 : B=4096 (FFT=8192)     lags [8192, 483328)   (<=116 parts, spread over 64x64f)
// Staggered FFT/IFFT sub-steps ensure no two spread tiers run an FFT/IFFT on the same 64f tick.
@(private = "file")
Convolver_Tier_Spec :: struct {
	block:       int,
	fft:         int,
	bins:        int,
	stride:      int,
	vecs:        int,
	lag_start:   int,
	max_parts:   int,
	quanta:      int,
	fft_sub:     int,
	mac_start:   int,
	mac_per_sub: int,
	ifft_sub:    int,
}

@(private = "file")
convolver_tier_spec :: proc "contextless" (tier: int) -> Convolver_Tier_Spec {
	switch tier {
	case 0:
		return {64, 128, 65, 68, 17, 64, 7, 1, 0, 0, 7, 0}
	case 1:
		return {256, 512, 257, 260, 65, 512, 6, 4, 0, 0, 2, 3}
	case 2:
		return {1024, 2048, 1025, 1028, 257, 2048, 6, 16, 1, 2, 1, 14}
	case:
		return {4096, 8192, 4097, 4100, 1025, 8192, 116, 64, 2, 3, 2, 61}
	}
}

// Dry/wet mix and linear output gain for convolver_process:
//   out = (dry * input + wet * conv(input)) * gain
// When has_dry is false, dry defaults to (1 - wet) for backward compatibility.
// dry [0, 1], wet [0, 1], and gain [0, CONVOLVER_MAX_GAIN] smooth click-free over 256 samples.
Convolver_Params :: struct {
	wet:     f32,
	gain:    f32,
	dry:     f32,
	has_dry: bool,
}

@(private = "file")
Convolver_Kernel_Tier :: struct {
	parts:      int,
	tail_re:    [2][]Convolver_Vec, // [parts * vecs], pre-scaled by 1/fft
	tail_im:    [2][]Convolver_Vec,
	bitrev:     []u16,
	twiddle_re: []f32,
	twiddle_im: []f32,
}

// Immutable partitioned stereo impulse response (diagonal independent L/R).
// Allocated outside RT and safely shareable read-only across Convolver_State instances.
Convolver_Kernel :: struct {
	ir_frames:    int,
	pre_delay:    int,
	total_frames: int,
	head_skip:    int,
	head_len:     int,
	head_vecs:    int,
	head_rev:     [2][CONVOLVER_BLOCK / 4]Convolver_Vec, // reversed head taps, zero-padded
	tail_parts:   int, // total tail partitions across all tiers
	tiers:        [CONVOLVER_TIERS]Convolver_Kernel_Tier,
}

@(private = "file")
Convolver_State_Tier :: struct {
	parts:         int,
	pos:           int,
	in_bank:       int,
	work_bank:     int,
	work_active:   bool,
	tail_valid:    bool,
	overlap_valid: bool,
	next_ready:    bool,
	mac_done:      int,
	fdl_head:      int,
	fdl_valid:     int,
	in_buf:        [2][2][]f32, // [bank][ch][block]
	tail_out:      [2][]f32, // [ch][block]
	next_tail_out: [2][]f32, // [ch][block]
	overlap:       [2][]f32, // [ch][block]
	fft_re:        []f32, // [fft]
	fft_im:        []f32, // [fft]
	acc_re:        [2][]Convolver_Vec, // [ch][vecs]
	acc_im:        [2][]Convolver_Vec, // [ch][vecs]
	fdl_re:        [2][]Convolver_Vec, // [ch][parts * vecs]
	fdl_im:        [2][]Convolver_Vec, // [ch][parts * vecs]
}

// Per-stream mutable convolution state owned exclusively by one audio thread.
// Preallocated outside RT; convolver_reset is strictly O(1) (~1 KiB cleared).
Convolver_State :: struct {
	tail_parts:   int,
	head_hist:    [2][CONVOLVER_BLOCK * 2 + 4]f32, // mirrored ring + 4-float SIMD guard
	head_pos:     int,
	q_pos:        int,
	tick:         int,
	params_ready: bool,
	dry_start:    f32,
	dry_target:   f32,
	dry_cur:      f32,
	wet_start:    f32,
	wet_target:   f32,
	wet_cur:      f32,
	gain_start:   f32,
	gain_target:  f32,
	gain_cur:     f32,
	smooth_pos:   int,
	tiers:        [CONVOLVER_TIERS]Convolver_State_Tier,
}

convolver_latency :: proc "contextless" () -> int {
	return CONVOLVER_LATENCY
}

@(private = "file")
convolver_is_finite :: proc "contextless" (x: f32) -> bool {
	return (x - x) == 0
}

@(private = "file")
convolver_flush :: proc "contextless" (x: f32) -> f32 {
	return 0 if (x > -CONVOLVER_DENORM && x < CONVOLVER_DENORM) else x
}

@(private = "file")
convolver_fft :: proc "contextless" (
	fft_n: int,
	bitrev: []u16,
	tw_re, tw_im: []f32,
	re, im: []f32,
	$inverse: bool,
) {
	for i in 0 ..< fft_n {
		j := int(bitrev[i])
		if i < j {
			re[i], re[j] = re[j], re[i]
			im[i], im[j] = im[j], im[i]
		}
	}
	for half := 1; half < fft_n; half <<= 1 {
		step := half << 1
		tw_stride := fft_n / step
		for k in 0 ..< half {
			idx := k * tw_stride
			wr := tw_re[idx]
			wi := tw_im[idx] when inverse else -tw_im[idx]
			for base := k; base < fft_n; base += step {
				v := base + half
				tr := wr * re[v] - wi * im[v]
				ti := wr * im[v] + wi * re[v]
				re[v] = re[base] - tr
				im[v] = im[base] - ti
				re[base] += tr
				im[base] += ti
			}
		}
	}
}

@(private = "file")
convolver_unpack_stereo :: proc "contextless" (
	spec: Convolver_Tier_Spec,
	re, im: []f32,
	l_re_v, l_im_v, r_re_v, r_im_v: []Convolver_Vec,
	scale: f32,
) {
	l_re := ([^]f32)(raw_data(l_re_v))[:spec.stride]
	l_im := ([^]f32)(raw_data(l_im_v))[:spec.stride]
	r_re := ([^]f32)(raw_data(r_re_v))[:spec.stride]
	r_im := ([^]f32)(raw_data(r_im_v))[:spec.stride]
	l_re[0] = re[0] * scale
	l_im[0] = 0
	r_re[0] = im[0] * scale
	r_im[0] = 0
	half := spec.block
	l_re[half] = re[half] * scale
	l_im[half] = 0
	r_re[half] = im[half] * scale
	r_im[half] = 0
	hs := 0.5 * scale
	for k in 1 ..< half {
		m := spec.fft - k
		rk, ik := re[k], im[k]
		rm, im_m := re[m], im[m]
		l_re[k] = (rk + rm) * hs
		l_im[k] = (ik - im_m) * hs
		r_re[k] = (ik + im_m) * hs
		r_im[k] = (rm - rk) * hs
	}
	for k in spec.bins ..< spec.stride {
		l_re[k] = 0
		l_im[k] = 0
		r_re[k] = 0
		r_im[k] = 0
	}
}

@(private = "file")
convolver_pack_stereo :: proc "contextless" (
	spec: Convolver_Tier_Spec,
	l_re_v, l_im_v, r_re_v, r_im_v: []Convolver_Vec,
	re, im: []f32,
) {
	l_re := ([^]f32)(raw_data(l_re_v))[:spec.stride]
	l_im := ([^]f32)(raw_data(l_im_v))[:spec.stride]
	r_re := ([^]f32)(raw_data(r_re_v))[:spec.stride]
	r_im := ([^]f32)(raw_data(r_im_v))[:spec.stride]
	re[0] = l_re[0]
	im[0] = r_re[0]
	half := spec.block
	re[half] = l_re[half]
	im[half] = r_re[half]
	for k in 1 ..< half {
		m := spec.fft - k
		lr, li := l_re[k], l_im[k]
		rr, ri := r_re[k], r_im[k]
		re[k] = lr - ri
		im[k] = li + rr
		re[m] = lr + ri
		im[m] = rr - li
	}
}

// Free a kernel allocated from a non-arena allocator. Safe to skip with arena_destroy.
convolver_kernel_destroy :: proc(kernel: ^Convolver_Kernel, allocator := context.allocator) {
	if kernel == nil {return}
	for &tier in kernel.tiers {
		delete(tier.bitrev, allocator)
		delete(tier.twiddle_re, allocator)
		delete(tier.twiddle_im, allocator)
		for ch in 0 ..< 2 {
			delete(tier.tail_re[ch], allocator)
			delete(tier.tail_im[ch], allocator)
		}
	}
	free(kernel, allocator)
}

// Free a streaming state allocated from a non-arena allocator. Safe to skip with arena_destroy.
convolver_state_destroy :: proc(state: ^Convolver_State, allocator := context.allocator) {
	if state == nil {return}
	for &tier in state.tiers {
		delete(tier.fft_re, allocator)
		delete(tier.fft_im, allocator)
		for ch in 0 ..< 2 {
			delete(tier.in_buf[0][ch], allocator)
			delete(tier.in_buf[1][ch], allocator)
			delete(tier.tail_out[ch], allocator)
			delete(tier.next_tail_out[ch], allocator)
			delete(tier.overlap[ch], allocator)
			delete(tier.acc_re[ch], allocator)
			delete(tier.acc_im[ch], allocator)
			delete(tier.fdl_re[ch], allocator)
			delete(tier.fdl_im[ch], allocator)
		}
	}
	free(state, allocator)
}

// Compile an immutable stereo diagonal impulse response kernel in allocator.
// Rejects empty IR, negative pre_delay, total > CONVOLVER_MAX_IR, or non-finite samples.
// Cleans up partial allocations on failure so heap allocators never leak.
convolver_kernel_init :: proc(
	ir: [][2]f32,
	pre_delay := 0,
	allocator := context.allocator,
) -> (
	^Convolver_Kernel,
	string,
) {
	if len(ir) == 0 {return nil, "empty impulse response"}
	if pre_delay < 0 {return nil, "negative pre-delay"}
	if pre_delay > CONVOLVER_MAX_IR - len(ir) {
		return nil, "impulse response exceeds 10s limit at 48 kHz"
	}
	for s in ir {
		if !convolver_is_finite(s.x) || !convolver_is_finite(s.y) {
			return nil, "impulse response contains non-finite sample"
		}
	}

	k, alloc_err := new(Convolver_Kernel, allocator)
	if alloc_err != nil {return nil, "cannot allocate convolver kernel"}
	ok := false
	defer if !ok {convolver_kernel_destroy(k, allocator)}

	k.ir_frames = len(ir)
	k.pre_delay = pre_delay
	k.total_frames = pre_delay + len(ir)

	// Head partition [0, 64): reversed taps padded into 16-byte SIMD vectors.
	head_end := min(k.total_frames, CONVOLVER_BLOCK)
	k.head_skip = min(pre_delay, head_end)
	k.head_len = head_end - k.head_skip
	k.head_vecs = (k.head_len + 3) / 4
	h_l := ([^]f32)(&k.head_rev[0][0])[:CONVOLVER_BLOCK]
	h_r := ([^]f32)(&k.head_rev[1][0])[:CONVOLVER_BLOCK]
	for idx in 0 ..< k.head_len {
		lag := head_end - 1 - idx
		s := ir[lag - pre_delay]
		h_l[idx] = s.x
		h_r[idx] = s.y
	}

	// Build only the Gardner tiers needed for k.total_frames.
	scratch_re, scratch_im: [8192]f32
	for t in 0 ..< CONVOLVER_TIERS {
		spec := convolver_tier_spec(t)
		if k.total_frames <= spec.lag_start {break}
		tier_end := min(k.total_frames, spec.lag_start + spec.max_parts * spec.block)
		parts := (tier_end - spec.lag_start + spec.block - 1) / spec.block
		if parts <= 0 {continue}

		tier := &k.tiers[t]
		tier.parts = parts
		k.tail_parts += parts

		err1, err2, err3: type_of(alloc_err)
		tier.bitrev, err1 = make([]u16, spec.fft, allocator)
		tier.twiddle_re, err2 = make([]f32, spec.fft / 2, allocator)
		tier.twiddle_im, err3 = make([]f32, spec.fft / 2, allocator)
		if err1 != nil || err2 != nil || err3 != nil {
			return nil, "cannot allocate convolver twiddles"
		}

		bits := u32(0)
		for n := spec.fft; n > 1; n >>= 1 {bits += 1}
		for i in 0 ..< spec.fft {
			v := u32(i)
			r := u32(0)
			for _ in 0 ..< bits {
				r = (r << 1) | (v & 1)
				v >>= 1
			}
			tier.bitrev[i] = u16(r)
		}
		for i in 0 ..< spec.fft / 2 {
			angle := math.TAU * f64(i) / f64(spec.fft)
			tier.twiddle_re[i] = f32(math.cos(angle))
			tier.twiddle_im[i] = f32(math.sin(angle))
		}

		total_vecs := parts * spec.vecs
		for ch in 0 ..< 2 {
			re_err, im_err: type_of(alloc_err)
			tier.tail_re[ch], re_err = make([]Convolver_Vec, total_vecs, allocator)
			tier.tail_im[ch], im_err = make([]Convolver_Vec, total_vecs, allocator)
			if re_err != nil || im_err != nil {
				return nil, "cannot allocate convolver tail partitions"
			}
		}

		re := scratch_re[:spec.fft]
		im := scratch_im[:spec.fft]
		inv_n := f32(1.0 / f64(spec.fft))
		for p in 0 ..< parts {
			for i in 0 ..< spec.fft {re[i] = 0; im[i] = 0}
			base_lag := spec.lag_start + p * spec.block
			for j in 0 ..< spec.block {
				lag := base_lag + j
				if lag >= pre_delay && lag < k.total_frames {
					s := ir[lag - pre_delay]
					re[j] = s.x
					im[j] = s.y
				}
			}
			convolver_fft(spec.fft, tier.bitrev, tier.twiddle_re, tier.twiddle_im, re, im, false)
			off := p * spec.vecs
			convolver_unpack_stereo(
				spec,
				re,
				im,
				tier.tail_re[0][off:off + spec.vecs],
				tier.tail_im[0][off:off + spec.vecs],
				tier.tail_re[1][off:off + spec.vecs],
				tier.tail_im[1][off:off + spec.vecs],
				inv_n,
			)
		}
	}

	ok = true
	return k, ""
}

// Allocate streaming state matching a compiled kernel in allocator (outside RT).
// Cleans up partial allocations on failure.
convolver_state_init :: proc(
	kernel: ^Convolver_Kernel,
	allocator := context.allocator,
) -> (
	^Convolver_State,
	string,
) {
	if kernel == nil {return nil, "missing convolver kernel"}
	st, err := new(Convolver_State, allocator)
	if err != nil {return nil, "cannot allocate convolver state"}
	ok := false
	defer if !ok {convolver_state_destroy(st, allocator)}

	st.tail_parts = kernel.tail_parts
	for t in 0 ..< CONVOLVER_TIERS {
		parts := kernel.tiers[t].parts
		if parts == 0 {continue}
		spec := convolver_tier_spec(t)
		ts := &st.tiers[t]
		ts.parts = parts

		e1, e2: type_of(err)
		ts.fft_re, e1 = make([]f32, spec.fft, allocator)
		ts.fft_im, e2 = make([]f32, spec.fft, allocator)
		if e1 != nil || e2 != nil {return nil, "cannot allocate convolver fft scratch"}

		total_vecs := parts * spec.vecs
		for ch in 0 ..< 2 {
			b0_e, b1_e, t_e, nt_e, ov_e, ar_e, ai_e, fr_e, fi_e: type_of(err)
			ts.in_buf[0][ch], b0_e = make([]f32, spec.block, allocator)
			if t > 0 {
				ts.in_buf[1][ch], b1_e = make([]f32, spec.block, allocator)
				ts.next_tail_out[ch], nt_e = make([]f32, spec.block, allocator)
			}
			ts.tail_out[ch], t_e = make([]f32, spec.block, allocator)
			ts.overlap[ch], ov_e = make([]f32, spec.block, allocator)
			ts.acc_re[ch], ar_e = make([]Convolver_Vec, spec.vecs, allocator)
			ts.acc_im[ch], ai_e = make([]Convolver_Vec, spec.vecs, allocator)
			ts.fdl_re[ch], fr_e = make([]Convolver_Vec, total_vecs, allocator)
			ts.fdl_im[ch], fi_e = make([]Convolver_Vec, total_vecs, allocator)
			if b0_e != nil ||
			   b1_e != nil ||
			   t_e != nil ||
			   nt_e != nil ||
			   ov_e != nil ||
			   ar_e != nil ||
			   ai_e != nil ||
			   fr_e != nil ||
			   fi_e != nil {
				return nil, "cannot allocate convolver tier buffers"
			}
		}
	}

	ok = true
	return st, ""
}

// Convenience initializer allocating both an immutable kernel and streaming state.
convolver_init :: proc(
	ir: [][2]f32,
	pre_delay := 0,
	allocator := context.allocator,
) -> (
	^Convolver_Kernel,
	^Convolver_State,
	string,
) {
	kernel, kerr := convolver_kernel_init(ir, pre_delay, allocator)
	if kerr != "" {return nil, nil, kerr}
	state, serr := convolver_state_init(kernel, allocator)
	if serr != "" {
		convolver_kernel_destroy(kernel, allocator)
		return nil, nil, serr
	}
	return kernel, state, ""
}

// Strictly O(1) realtime reset: clears only the 1 KiB head ring and scalar flags.
// Validity flags (tail_valid, overlap_valid, fdl_valid) avoid clearing any large buffers.
convolver_reset :: proc "contextless" (state: ^Convolver_State) {
	if state == nil {return}
	state.head_hist = {}
	state.head_pos = 0
	state.q_pos = 0
	state.tick = 0
	state.params_ready = false
	state.smooth_pos = CONVOLVER_SMOOTH_SAMPLES
	for &tier in state.tiers {
		tier.pos = 0
		tier.in_bank = 0
		tier.work_bank = 0
		tier.work_active = false
		tier.tail_valid = false
		tier.overlap_valid = false
		tier.next_ready = false
		tier.mac_done = 0
		tier.fdl_head = 0
		tier.fdl_valid = 0
	}
}

@(private = "file")
convolver_tier_fwd_fft :: proc "contextless" (
	spec: Convolver_Tier_Spec,
	kt: ^Convolver_Kernel_Tier,
	ts: ^Convolver_State_Tier,
	bank: int,
) {
	in_l := ts.in_buf[bank][0]
	in_r := ts.in_buf[bank][1]
	for j in 0 ..< spec.block {
		ts.fft_re[j] = in_l[j]
		ts.fft_im[j] = in_r[j]
	}
	for j in spec.block ..< spec.fft {
		ts.fft_re[j] = 0
		ts.fft_im[j] = 0
	}
	convolver_fft(spec.fft, kt.bitrev, kt.twiddle_re, kt.twiddle_im, ts.fft_re, ts.fft_im, false)
	off := ts.fdl_head * spec.vecs
	convolver_unpack_stereo(
		spec,
		ts.fft_re,
		ts.fft_im,
		ts.fdl_re[0][off:off + spec.vecs],
		ts.fdl_im[0][off:off + spec.vecs],
		ts.fdl_re[1][off:off + spec.vecs],
		ts.fdl_im[1][off:off + spec.vecs],
		1.0,
	)
	if ts.fdl_valid < kt.parts {ts.fdl_valid += 1}
	for ch in 0 ..< 2 {
		ar := ts.acc_re[ch]
		ai := ts.acc_im[ch]
		for v in 0 ..< spec.vecs {
			ar[v] = 0
			ai[v] = 0
		}
	}
	ts.mac_done = 0
}

@(private = "file")
convolver_tier_mac_slice :: proc "contextless" (
	spec: Convolver_Tier_Spec,
	kt: ^Convolver_Kernel_Tier,
	ts: ^Convolver_State_Tier,
	count: int,
) {
	valid := min(ts.fdl_valid, kt.parts)
	end_p := min(valid, ts.mac_done + count)
	if ts.mac_done >= end_p {return}
	parts := kt.parts
	for p in ts.mac_done ..< end_p {
		fdl_idx := ts.fdl_head - p
		if fdl_idx < 0 {fdl_idx += parts}
		h_off := p * spec.vecs
		x_off := fdl_idx * spec.vecs
		for ch in 0 ..< 2 {
			ar := ts.acc_re[ch]
			ai := ts.acc_im[ch]
			hr := kt.tail_re[ch][h_off:h_off + spec.vecs]
			hi := kt.tail_im[ch][h_off:h_off + spec.vecs]
			xr := ts.fdl_re[ch][x_off:x_off + spec.vecs]
			xi := ts.fdl_im[ch][x_off:x_off + spec.vecs]
			for v in 0 ..< spec.vecs {
				x_r := xr[v]
				x_i := xi[v]
				h_r := hr[v]
				h_i := hi[v]
				ar[v] += x_r * h_r - x_i * h_i
				ai[v] += x_r * h_i + x_i * h_r
			}
		}
	}
	ts.mac_done = end_p
}

@(private = "file")
convolver_tier_inv_fft :: proc "contextless" (
	spec: Convolver_Tier_Spec,
	kt: ^Convolver_Kernel_Tier,
	ts: ^Convolver_State_Tier,
	out_l, out_r: []f32,
) {
	convolver_pack_stereo(
		spec,
		ts.acc_re[0],
		ts.acc_im[0],
		ts.acc_re[1],
		ts.acc_im[1],
		ts.fft_re,
		ts.fft_im,
	)
	convolver_fft(spec.fft, kt.bitrev, kt.twiddle_re, kt.twiddle_im, ts.fft_re, ts.fft_im, true)
	ov_l := ts.overlap[0]
	ov_r := ts.overlap[1]
	if ts.overlap_valid {
		for j in 0 ..< spec.block {
			out_l[j] = convolver_flush(ov_l[j] + ts.fft_re[j])
			out_r[j] = convolver_flush(ov_r[j] + ts.fft_im[j])
			ov_l[j] = convolver_flush(ts.fft_re[spec.block + j])
			ov_r[j] = convolver_flush(ts.fft_im[spec.block + j])
		}
	} else {
		for j in 0 ..< spec.block {
			out_l[j] = convolver_flush(ts.fft_re[j])
			out_r[j] = convolver_flush(ts.fft_im[j])
			ov_l[j] = convolver_flush(ts.fft_re[spec.block + j])
			ov_r[j] = convolver_flush(ts.fft_im[spec.block + j])
		}
		ts.overlap_valid = true
	}
	ts.fdl_head += 1
	if ts.fdl_head >= kt.parts {ts.fdl_head = 0}
}

@(private = "file")
convolver_advance_quantum :: proc "contextless" (k: ^Convolver_Kernel, st: ^Convolver_State) {
	// Tier 0 (B=64): synchronous every 64-frame quantum.
	if k.tiers[0].parts > 0 {
		spec := convolver_tier_spec(0)
		kt := &k.tiers[0]
		ts := &st.tiers[0]
		ts.pos = 0
		convolver_tier_fwd_fft(spec, kt, ts, 0)
		convolver_tier_mac_slice(spec, kt, ts, kt.parts)
		convolver_tier_inv_fft(spec, kt, ts, ts.tail_out[0], ts.tail_out[1])
		ts.tail_valid = true
	}

	// Tiers 1..3 (B=256, 1024, 4096): deadline-spread across Q_t quanta with staggered FFT/IFFT.
	for t in 1 ..< CONVOLVER_TIERS {
		if k.tiers[t].parts == 0 {continue}
		spec := convolver_tier_spec(t)
		kt := &k.tiers[t]
		ts := &st.tiers[t]
		sub := st.tick % spec.quanta
		if sub == 0 {
			ts.pos = 0
			if ts.next_ready {
				ts.tail_out[0], ts.next_tail_out[0] = ts.next_tail_out[0], ts.tail_out[0]
				ts.tail_out[1], ts.next_tail_out[1] = ts.next_tail_out[1], ts.tail_out[1]
				ts.tail_valid = true
				ts.next_ready = false
			}
			ts.work_bank = ts.in_bank
			ts.in_bank = 1 - ts.in_bank
			ts.work_active = true
		}
		if !ts.work_active {continue}
		if sub == spec.fft_sub {
			convolver_tier_fwd_fft(spec, kt, ts, ts.work_bank)
		}
		if sub >= spec.mac_start && sub < spec.ifft_sub {
			convolver_tier_mac_slice(spec, kt, ts, spec.mac_per_sub)
		}
		if sub == spec.ifft_sub {
			convolver_tier_mac_slice(spec, kt, ts, kt.parts)
			convolver_tier_inv_fft(spec, kt, ts, ts.next_tail_out[0], ts.next_tail_out[1])
			ts.next_ready = true
			ts.work_active = false
		}
	}
}

@(private = "file")
convolver_state_matches :: proc "contextless" (
	k: ^Convolver_Kernel,
	st: ^Convolver_State,
) -> bool {
	if st.tail_parts != k.tail_parts {return false}
	for t in 0 ..< CONVOLVER_TIERS {
		if st.tiers[t].parts != k.tiers[t].parts {return false}
	}
	return true
}

// Zero-latency in-place stereo partitioned convolution for arbitrary block sizes.
// Contextless: zero allocations, locks, I/O, logging, or math library calls.
convolver_process :: proc "contextless" (
	kernel: ^Convolver_Kernel,
	state: ^Convolver_State,
	audio: [][2]f32,
	params: Convolver_Params,
) {
	if len(audio) == 0 {return}
	if kernel == nil || state == nil || !convolver_state_matches(kernel, state) {
		for &s in audio {s = {}}
		return
	}

	target_wet := clamp(params.wet, 0, 1) if convolver_is_finite(params.wet) else 0
	target_dry :=
		clamp(params.dry, 0, 1) if (params.has_dry && convolver_is_finite(params.dry)) else (1 - target_wet)
	target_gain :=
		clamp(params.gain, 0, CONVOLVER_MAX_GAIN) if convolver_is_finite(params.gain) else 0

	if !state.params_ready {
		state.params_ready = true
		state.dry_start = target_dry
		state.dry_target = target_dry
		state.dry_cur = target_dry
		state.wet_start = target_wet
		state.wet_target = target_wet
		state.wet_cur = target_wet
		state.gain_start = target_gain
		state.gain_target = target_gain
		state.gain_cur = target_gain
		state.smooth_pos = CONVOLVER_SMOOTH_SAMPLES
	} else if target_dry != state.dry_target ||
	   target_wet != state.wet_target ||
	   target_gain != state.gain_target {
		state.dry_start = state.dry_cur
		state.dry_target = target_dry
		state.wet_start = state.wet_cur
		state.wet_target = target_wet
		state.gain_start = state.gain_cur
		state.gain_target = target_gain
		state.smooth_pos = 0
	}

	head_vecs := kernel.head_vecs
	head_end := kernel.head_skip + kernel.head_len
	has_tail := kernel.tail_parts > 0
	h0_l := kernel.head_rev[0][:head_vecs]
	h0_r := kernel.head_rev[1][:head_vecs]

	for &sample in audio {
		xl := convolver_flush(sample.x) if convolver_is_finite(sample.x) else 0
		xr := convolver_flush(sample.y) if convolver_is_finite(sample.y) else 0

		w := state.head_pos
		state.head_hist[0][w] = xl
		state.head_hist[0][w + CONVOLVER_BLOCK] = xl
		state.head_hist[1][w] = xr
		state.head_hist[1][w + CONVOLVER_BLOCK] = xr

		wl, wr: f32
		if head_vecs > 0 {
			base := w + CONVOLVER_BLOCK - head_end + 1
			hl := state.head_hist[0][base:]
			hr := state.head_hist[1][base:]
			acc_l, acc_r: Convolver_Vec
			for v in 0 ..< head_vecs {
				off := v * 4
				xv_l := Convolver_Vec{hl[off], hl[off + 1], hl[off + 2], hl[off + 3]}
				xv_r := Convolver_Vec{hr[off], hr[off + 1], hr[off + 2], hr[off + 3]}
				acc_l += h0_l[v] * xv_l
				acc_r += h0_r[v] * xv_r
			}
			al := transmute([4]f32)acc_l
			ar := transmute([4]f32)acc_r
			wl = (al[0] + al[1]) + (al[2] + al[3])
			wr = (ar[0] + ar[1]) + (ar[2] + ar[3])
		}
		w += 1
		if w >= CONVOLVER_BLOCK {w = 0}
		state.head_pos = w

		if has_tail {
			for t in 0 ..< CONVOLVER_TIERS {
				if kernel.tiers[t].parts == 0 {continue}
				ts := &state.tiers[t]
				pos := ts.pos
				if ts.tail_valid {
					wl += ts.tail_out[0][pos]
					wr += ts.tail_out[1][pos]
				}
				bank := ts.in_bank
				ts.in_buf[bank][0][pos] = xl
				ts.in_buf[bank][1][pos] = xr
				ts.pos = pos + 1
			}
			state.q_pos += 1
			if state.q_pos == CONVOLVER_BLOCK {
				state.q_pos = 0
				state.tick += 1
				convolver_advance_quantum(kernel, state)
			}
		}

		dry, wet, gain: f32
		if state.smooth_pos < CONVOLVER_SMOOTH_SAMPLES {
			state.smooth_pos += 1
			u := f32(state.smooth_pos) / f32(CONVOLVER_SMOOTH_SAMPLES)
			dry = state.dry_start + (state.dry_target - state.dry_start) * u
			wet = state.wet_start + (state.wet_target - state.wet_start) * u
			gain = state.gain_start + (state.gain_target - state.gain_start) * u
			state.dry_cur = dry
			state.wet_cur = wet
			state.gain_cur = gain
		} else {
			dry = state.dry_target
			wet = state.wet_target
			gain = state.gain_target
		}
		sample.x = convolver_flush((dry * xl + wet * wl) * gain)
		sample.y = convolver_flush((dry * xr + wet * wr) * gain)
	}
}
