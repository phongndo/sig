package audio

import "../dsp"
import "../files"
import "../model"
import "core:encoding/hex"
import "core:fmt"
import "core:math"
import "core:strings"

// Bound each recording independently of the aggregate plan charge.
MAX_WAVE_BYTES :: (model.MAX_AUDIO_FRAMES + 1) * size_of([2]f32)
MAX_PROJECT_WAVE :: 768 << 20

WAVE_BUDGET_ERROR :: "sample budget exceeds 256 MiB per asset or 768 MiB per plan"

// Include metadata as well as the interpolation sentinel in the budget.
wave_charge :: proc(r: ^files.Reader, pcm: PCM) -> int {
	return max(r.size, (pcm.frames + 1) * size_of([2]f32))
}

// Metadata only. The source stays pinned for decoding or copying.
project_wave :: proc(r: ^files.Reader, remaining: int) -> (pcm: PCM, offset: int, err: string) {
	if r.size <= 0 || r.size > min(remaining, MAX_WAVE_BYTES) {return {}, 0, WAVE_BUDGET_ERROR}
	window: [4096]byte
	w := Wave_Source {
		reader = r,
		size   = r.size,
		data   = window[:min(len(window), r.size)],
	}
	if !files.read_exact(r, 0, w.data) {return {}, 0, "short WAV read"}
	pcm, offset, err = scan_wave(&w)
	if err != "" {return {}, 0, err}
	if wave_charge(r, pcm) > min(remaining, MAX_WAVE_BYTES) {return {}, 0, WAVE_BUDGET_ERROR}
	if r.size > MAX_FILE_BYTES &&
	   pcm.frames > pcm.rate * 600 {return {}, 0, "large WAV exceeds 10 minutes"}
	return pcm, offset, ""
}

// Copy a validated project asset without a second full-sized scratch buffer.
// Re-inspect the exact copy before publishing a manifest, even if the source
// was edited in place between preflight and transfer.
copy_project_wave :: proc(
	r: ^files.Reader,
	dir: files.Directory,
	leaf: string,
	remaining: int,
	expected: ^files.Reader_Stamp = nil,
) -> (
	PCM,
	string,
) {
	pcm, offset, err := project_wave(r, remaining)
	if err != "" {return {}, err}
	if dir == files.INVALID {return {}, "invalid assets directory"}
	out, why := files.begin(leaf, dir)
	if why != "" {return {}, why}
	defer files.discard(&out)
	block: [64 * 1024]byte
	for at := 0; at < r.size; at += len(block) {
		data := block[:min(len(block), r.size - at)]
		if !files.read_exact(r, at, data) ||
		   !files.write(&out, data) {return {}, "cannot copy WAV"}
	}
	// Re-check the open source after its last read, while the destination
	// is still private. Never publish a replacement as a recorded take.
	if expected != nil {
		if actual, valid := files.reader_stamp(r); !valid || actual != expected^ {
			return {}, "recorded WAV changed during placement"
		}
	}
	if why = files.commit(&out); why != "" {return {}, why}
	ok := false
	defer if !ok {files.remove_leaf(dir, leaf)}
	copied, open_err := files.open_leaf_reader(dir, leaf, r.size)
	if open_err != "" {return {}, open_err}
	defer files.close_reader(&copied)
	got, at, check_err := project_wave(&copied, remaining)
	if check_err != "" ||
	   copied.size != r.size ||
	   at != offset ||
	   got.frames != pcm.frames ||
	   got.rate != pcm.rate ||
	   got.width != pcm.width ||
	   got.channels != pcm.channels {
		return {}, "WAV changed during copy"
	}
	ok = true
	return pcm, ""
}

// The caller chooses the project root. Both untrusted path components below
// it must be opened without following links. Only share immutable PCM.
@(private)
load_sample :: proc(
	root, id: string,
	budget: ^int,
	lease: ^Asset_Lease = nil,
	generation: ^u64 = nil,
	ir_rate := 0,
) -> (
	Sample,
	string,
) {
	if id == "" || strings.contains_any(id, "/\\\x00") {
		return {}, "invalid sample path"
	}
	return load_wave(root, fmt.aprintf("%s.wav", id), budget, lease, generation, ir_rate)
}

@(private)
load_wave :: proc(
	root, leaf: string,
	budget: ^int,
	lease: ^Asset_Lease,
	generation: ^u64,
	ir_rate: int,
	frozen: ^model.Frozen_Lane = nil,
) -> (
	Sample,
	string,
) {
	if strings.contains(root, "\x00") {return {}, "invalid sample path"}
	dir := files.subdir(root, "assets")
	if dir < 0 {return {}, "assets directory missing, inaccessible or symlinked"}
	defer files.close(dir)
	r, read_err := files.open_leaf_reader(dir, leaf, MAX_WAVE_BYTES)
	if read_err != "" {return {}, "missing, inaccessible, oversized or symlinked WAV asset"}
	defer files.close_reader(&r)
	stamp, valid := files.reader_stamp(&r)
	if !valid {return {}, "cannot inspect WAV asset"}
	key := Wave_Key {
		stamp = stamp,
	}
	if frozen != nil {
		if r.size != 44 + 4 * frozen.frames {return {}, "invalid frozen WAV length"}
		key.frozen = true
		hex.decode_into_buffer(transmute([]byte)frozen.wav_sha256, key.digest[:])
	}
	cacheable := lease != nil && lease.cache != nil && ir_rate == 0
	if cacheable {
		hit, issue := cache_lookup(lease, key, r.size, budget, generation)
		if hit.frames != nil || issue != "" {return hit, issue}
	}
	pcm: PCM
	offset: int
	if frozen != nil {
		// read_frozen_wave checks the complete canonical header and
		// digest during decoding. Bound allocation before reading.
		pcm = {
			rate     = model.FREEZE_RATE,
			frames   = frozen.frames,
			width    = 2,
			channels = 2,
		}
		if wave_charge(&r, pcm) > budget^ {return {}, WAVE_BUDGET_ERROR}
	} else {
		err: string
		pcm, offset, err = project_wave(&r, budget^)
		if err != "" {return {}, err}
	}
	budget^ -= wave_charge(&r, pcm)
	// Reject a long impulse before allocating a full recording for it.
	if ir_rate > 0 &&
	   math.round(f64(pcm.frames) * f64(ir_rate) / f64(pcm.rate)) > f64(dsp.CONVOLVER_MAX_IR) {
		return {}, "impulse response exceeds 10s limit at 48 kHz"
	}
	if cacheable {
		return cache_decode(lease, &r, key, pcm, offset, generation)
	}
	out, why := decode_reader(&r, pcm, offset, key)
	if why != "" {return {}, why}
	if after, ok := files.reader_stamp(&r); !ok || after != stamp {
		delete(out.frames)
		return {}, "WAV changed during read"
	}
	return out, ""
}

@(private)
decode_reader :: proc(
	r: ^files.Reader,
	info: PCM,
	offset: int,
	key: Wave_Key,
) -> (
	Sample,
	string,
) {
	pcm := info
	out, alloc_err := make([][2]f32, pcm.frames + 1)
	if alloc_err != nil {return {}, "cannot allocate sample frames"}
	if key.frozen {
		digest, why := read_frozen_wave(r, pcm.frames, out[:pcm.frames])
		if why != "" {delete(out); return {}, why}
		if digest != key.digest {delete(out); return {}, "frozen WAV digest mismatch"}
		return Sample{out, pcm.rate}, ""
	}
	stride := pcm.width * pcm.channels
	block: [64 * 1024]byte
	for at := 0; at < pcm.frames; {
		n := min(len(block) / stride, pcm.frames - at)
		pcm.data = block[:n * stride]
		if !files.read_exact(
			r,
			offset + at * stride,
			pcm.data,
		) {delete(out); return {}, "short WAV read"}
		decode_into(pcm, out[at:at + n])
		at += n
	}
	return Sample{out, pcm.rate}, ""
}
