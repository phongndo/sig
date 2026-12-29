// File-only transcode for explicit local reference creation. Project playback
// never calls a compressed decoder and needs only the finished PCM asset.
package recording

import "../files"
import "base:runtime"
import "core:c"
import "core:c/libc"
import le "core:encoding/endian"
import "core:math"
import "core:strings"
import ma "vendor:miniaudio"

Format :: enum {
	Wave,
	MP3,
	FLAC,
}

format :: proc(path: string) -> Format {
	if len(path) >= 4 && strings.equal_fold(path[len(path) - 4:], ".mp3") {return .MP3}
	if len(path) >= 5 && strings.equal_fold(path[len(path) - 5:], ".flac") {return .FLAC}
	return .Wave
}

Info :: struct {
	kind:                          Format,
	rate, channels, width, frames: int,
	start, end:                    int,
}

@(private)
Stream :: struct {
	reader:                     ^files.Reader,
	ctx:                        runtime.Context,
	start, end, pos, remaining: int,
	allocation:                 c.size_t,
	failed:                     bool,
}

// Charge cumulative allocator requests, including reallocations. The codec
// may inspect metadata but it cannot allocate a file-sized temporary buffer.
@(private)
resize :: proc "c" (p: rawptr, n: c.size_t, data: rawptr) -> rawptr {
	s := (^Stream)(data)
	if n == 0 {libc.free(p); return nil}
	if n > s.allocation {s.failed = true; return nil}
	s.allocation -= n
	ptr := libc.realloc(p, n)
	if ptr == nil {s.failed = true}
	return ptr
}

@(private)
allocate :: proc "c" (n: c.size_t, data: rawptr) -> rawptr {return resize(nil, n, data)}

@(private)
release :: proc "c" (p, data: rawptr) {libc.free(p)}

@(private)
read :: proc "c" (d: ^ma.decoder, dst: rawptr, requested: c.size_t, got: ^c.size_t) -> ma.result {
	s := (^Stream)(d.pUserData)
	context = s.ctx
	if got != nil {got^ = 0}
	n := int(min(requested, c.size_t(s.end - s.pos)))
	if n == 0 {return .AT_END}
	if s.failed ||
	   n > s.remaining ||
	   dst == nil ||
	   !files.read_exact(s.reader, s.pos, ([^]byte)(dst)[:n]) {
		s.failed = true
		return .IO_ERROR
	}
	s.remaining -= n
	s.pos += n
	if got != nil {got^ = c.size_t(n)}
	return .SUCCESS
}

@(private)
seek :: proc "c" (d: ^ma.decoder, offset: i64, origin: ma.seek_origin) -> ma.result {
	s := (^Stream)(d.pUserData)
	base := s.start
	switch origin {
	case .start:
	case .current:
		base = s.pos
	case .end:
		base = s.end
	}
	if offset < i64(s.start - base) || offset > i64(s.end - base) {return .BAD_SEEK}
	s.pos = base + int(offset)
	return .SUCCESS
}

// FLAC is decoded in signed 32-bit lanes, left aligned to preserve source
// precision. MP3 uses float lanes and one rounded, saturated conversion.
// Mono is duplicated without attenuation. Never fold down a multichannel mix.
@(private)
pack :: proc(info: Info, data: []i32, pcm: []byte) -> bool {
	stride := 2 * info.width
	for i in 0 ..< len(data) / info.channels {
		for ch in 0 ..< 2 {
			value := data[i * info.channels + min(ch, info.channels - 1)]
			if info.kind == .MP3 {
				f := transmute(f32)value
				if math.is_nan(f) || math.is_inf(f) {return false}
				value = i32(clamp(math.round(f * 8388608), -8388608, 8388607)) << 8
			}
			at := i * stride + ch * info.width
			pcm[at + info.width - 1] = u8(u32(value) >> 24)
			pcm[at + info.width - 2] = u8(u32(value) >> 16)
			if info.width == 3 {pcm[at] = u8(u32(value) >> 8)}
		}
	}
	return true
}

// First pass counts actual frames instead of trusting a container length.
// The second pass writes at most that count through a fresh decoder.
@(private)
decode :: proc(
	r: ^files.Reader,
	info: Info,
	limit: int,
	out: ^files.Writer = nil,
) -> (
	int,
	string,
) {
	s := Stream {
		reader     = r,
		ctx        = context,
		start      = info.start,
		end        = info.end,
		pos        = info.start,
		remaining  = 2 * (info.end - info.start) + 65536,
		allocation = 8 << 20,
	}
	d: ma.decoder
	requested := ma.format.f32 if info.kind == .MP3 else ma.format.s32
	config := ma.decoder_config_init(requested, 0, 0)
	config.encodingFormat = .mp3 if info.kind == .MP3 else .flac
	config.allocationCallbacks = {&s, allocate, resize, release}
	if ma.decoder_init(read, seek, &s, &config, &d) !=
	   .SUCCESS {return 0, "invalid MP3 or FLAC stream"}
	defer ma.decoder_uninit(&d)
	if d.outputFormat != requested ||
	   int(d.outputChannels) != info.channels ||
	   int(d.outputSampleRate) != info.rate {
		return 0, "inconsistent source format"
	}
	BLOCK :: 4096
	data: [BLOCK * 2]i32
	pcm: [BLOCK * 6]byte
	total := 0
	for {
		count: u64
		status := ma.decoder_read_pcm_frames(&d, &data[0], BLOCK, &count)
		if s.failed ||
		   count > BLOCK ||
		   status != .SUCCESS && status != .AT_END {return 0, "error decoding audio"}
		if count == 0 {break}
		if int(count) > limit - total {return 0, "decoded audio exceeds the frame budget"}
		if out != nil {
			if !pack(
				info,
				data[:int(count) * info.channels],
				pcm[:],
			) {return 0, "invalid decoded samples"}
			if !files.write(
				out,
				pcm[:int(count) * info.width * 2],
			) {return 0, "cannot write decoded WAV"}
		}
		total += int(count)
		if status == .AT_END {break}
	}
	if total == 0 || info.frames != 0 && total != info.frames {return 0, "incomplete audio stream"}
	return total, ""
}

inspect :: proc(r: ^files.Reader, kind: Format, budget: int) -> (Info, string) {
	if r.size <= 0 || r.size > budget {return {}, "recording exceeds file budget"}
	info, err := metadata(r, kind, budget)
	if err != "" {return {}, err}
	if info.rate < 8000 || info.rate > 192000 || info.channels < 1 || info.channels > 2 {
		return {}, "expected mono or stereo audio at 8000 to 192000 Hz"
	}
	limit := min(budget / 8 - 1, info.rate * 600)
	if info.frames > limit {return {}, "recording exceeds 10 minutes or sample budget"}
	frames, why := decode(r, info, limit)
	if why != "" {return {}, why}
	info.frames = frames
	return info, ""
}

// Write the same standard PCM header as ordinary project WAVs, with the
// correct byte width for lossless 24-bit sources and decoded MP3.
publish :: proc(r: ^files.Reader, info: Info, dir: files.Directory, leaf: string) -> string {
	if dir == files.INVALID ||
	   info.kind == .Wave ||
	   info.start < 0 ||
	   info.end <= info.start ||
	   info.end > r.size ||
	   info.frames <= 0 ||
	   info.width < 2 ||
	   info.width > 3 ||
	   info.channels < 1 ||
	   info.channels > 2 {
		return "invalid recording output"
	}
	w, err := files.begin(leaf, dir)
	if err != "" {return err}
	defer files.discard(&w)
	stride := info.width * 2
	h: [44]byte
	copy(h[:], "RIFF")
	le.unchecked_put_u32le(h[4:], u32(36 + info.frames * stride))
	copy(h[8:], "WAVEfmt ")
	le.unchecked_put_u32le(h[16:], 16)
	le.unchecked_put_u16le(h[20:], 1)
	le.unchecked_put_u16le(h[22:], 2)
	le.unchecked_put_u32le(h[24:], u32(info.rate))
	le.unchecked_put_u32le(h[28:], u32(info.rate * stride))
	le.unchecked_put_u16le(h[32:], u16(stride))
	le.unchecked_put_u16le(h[34:], u16(info.width * 8))
	copy(h[36:], "data")
	le.unchecked_put_u32le(h[40:], u32(info.frames * stride))
	if !files.write(&w, h[:]) {return "cannot write WAV header"}
	if _, why := decode(r, info, info.frames, &w); why != "" {return why}
	return files.commit(&w)
}
