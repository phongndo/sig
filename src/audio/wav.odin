package audio

import "../files"
import le "core:encoding/endian"

MAX_FILE_BYTES :: 16 << 20
MIN_RATE :: 8000
MAX_RATE :: 192000

PCM :: struct {
	data:                          []byte,
	rate, channels, width, frames: int,
}

validate :: proc(data: []byte) -> string {
	_, err := parse_wave(data)
	return err
}

// Inspect source units without allocating a decoded buffer.
source_frames :: proc(data: []byte) -> (int, string) {
	pcm, err := parse_wave(data)
	return pcm.frames, err
}

// Slices are borrowed. Validate full chunk extents before reading any fields.
parse_wave :: proc(data: []byte) -> (PCM, string) {
	if len(data) > MAX_FILE_BYTES {
		return {}, "WAV exceeds 16 MiB"
	}
	w := Wave_Source {
		data = data,
		size = len(data),
	}
	pcm, offset, err := scan_wave(&w)
	if err != "" {return {}, err}
	pcm.data = data[offset:offset + pcm.frames * pcm.width * pcm.channels]
	return pcm, ""
}

// The same parser inspects borrowed byte slices and pinned project files.
// A small read-ahead window amortizes tiny chunk headers without materializing
// potentially large unknown chunks. Returned views expire on the next read.
@(private)
Wave_Source :: struct {
	data:        []byte,
	size, start: int,
	reader:      ^files.Reader,
}

@(private)
wave_view :: proc(w: ^Wave_Source, at, n: int) -> []byte {
	if at < 0 || n < 0 || at > w.size - n {return nil}
	if at < w.start || at + n > w.start + len(w.data) {
		if w.reader == nil {return nil}
		w.data = w.data[:min(len(w.data), w.size - at)]
		if len(w.data) < n || !files.read_exact(w.reader, at, w.data) {return nil}
		w.start = at
	}
	return w.data[at - w.start:at - w.start + n]
}

@(private)
scan_wave :: proc(w: ^Wave_Source) -> (pcm: PCM, offset: int, err: string) {
	header_bytes := wave_view(w, 0, 12)
	if header_bytes == nil ||
	   string(header_bytes[:4]) != "RIFF" ||
	   string(header_bytes[8:12]) != "WAVE" ||
	   int(le.unchecked_get_u32le(header_bytes[4:])) != w.size - 8 {
		return {}, 0, "invalid RIFF/WAVE header or size"
	}
	fmt_bytes: [40]byte
	format: []byte
	payload := 0
	for at := 12; at < w.size; {
		chunk := wave_view(w, at, 8)
		if chunk == nil {return {}, 0, "truncated WAV chunk header"}
		id := string(chunk[:4])
		n := int(le.unchecked_get_u32le(chunk[4:]))
		at += 8
		if n > w.size - at {return {}, 0, "truncated WAV chunk"}
		if id == "fmt " {
			if format != nil || n < 16 {return {}, 0, "invalid or duplicate WAV format"}
			format = fmt_bytes[:min(n, len(fmt_bytes))]
			fields := wave_view(w, at, len(format))
			if fields == nil {return {}, 0, "truncated WAV format"}
			copy(format, fields)
		} else if id == "data" {
			if payload != 0 || n == 0 {return {}, 0, "empty or duplicate WAV data"}
			offset, payload = at, n
		}
		at += n + n % 2 // Word padding, optional at EOF.
	}
	if format == nil || payload == 0 {return {}, 0, "missing WAV format or data"}
	code := le.unchecked_get_u16le(format)
	pcm.channels = int(le.unchecked_get_u16le(format[2:]))
	pcm.rate = int(le.unchecked_get_u32le(format[4:]))
	bits := int(le.unchecked_get_u16le(format[14:]))
	if code == 0xfffe {
		// WAVE_FORMAT_EXTENSIBLE, valid bits fill the container, PCM subtype.
		if len(format) < 40 ||
		   le.unchecked_get_u16le(format[16:]) != 22 ||
		   int(le.unchecked_get_u16le(format[18:])) != bits ||
		   string(format[24:40]) !=
			   "\x01\x00\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71" {
			return {}, 0, "unsupported extensible WAV format"
		}
	} else if code != 1 {
		return {}, 0, "expected integer PCM WAV"
	}
	if pcm.channels < 1 || pcm.channels > 2 || bits < 8 || bits > 32 || bits % 8 != 0 {
		return {}, 0, "expected mono or stereo 8/16/24/32-bit PCM"
	}
	if pcm.rate < MIN_RATE || pcm.rate > MAX_RATE {
		return {}, 0, "WAV sample rate outside 8000..192000 Hz"
	}
	pcm.width = bits / 8
	stride := pcm.width * pcm.channels
	if int(le.unchecked_get_u16le(format[12:])) != stride ||
	   int(le.unchecked_get_u32le(format[8:])) != stride * pcm.rate ||
	   payload % stride != 0 {
		return {}, 0, "inconsistent WAV block alignment, byte rate or data length"
	}
	pcm.frames = payload / stride
	return pcm, offset, ""
}

decode_channel :: proc(data: []byte, width: int) -> f32 {
	switch width {
	case 1:
		return (f32(data[0]) - 128) / 128
	case 2:
		return f32(i16(le.unchecked_get_u16le(data))) / 32768
	case 3:
		v := u32(data[0]) << 8 | u32(data[1]) << 16 | u32(data[2]) << 24
		return f32(i32(v)) / 2147483648
	case 4:
		return f32(i32(le.unchecked_get_u32le(data))) / 2147483648
	}
	unreachable()
}

@(private)
decode :: proc(pcm: PCM) -> [][2]f32 {
	// Include one zero sentinel for linear interpolation past the last sample.
	out := make([][2]f32, pcm.frames + 1)
	decode_into(pcm, out[:pcm.frames])
	return out
}

@(private)
decode_into :: proc(pcm: PCM, out: [][2]f32) {
	for i in 0 ..< len(out) {
		src := pcm.data[i * pcm.channels * pcm.width:]
		out[i][0] = decode_channel(src, pcm.width)
		out[i][1] = decode_channel(src[(pcm.channels - 1) * pcm.width:], pcm.width)
	}
}

header :: proc(rate, channels, frames: int) -> (h: [44]byte) {
	stride := channels * 2
	copy(h[:], "RIFF")
	le.unchecked_put_u32le(h[4:], u32(36 + frames * stride))
	copy(h[8:], "WAVEfmt ")
	le.unchecked_put_u32le(h[16:], 16)
	le.unchecked_put_u16le(h[20:], 1)
	le.unchecked_put_u16le(h[22:], u16(channels))
	le.unchecked_put_u32le(h[24:], u32(rate))
	le.unchecked_put_u32le(h[28:], u32(rate * stride))
	le.unchecked_put_u16le(h[32:], u16(stride))
	le.unchecked_put_u16le(h[34:], 16)
	copy(h[36:], "data")
	le.unchecked_put_u32le(h[40:], u32(frames * stride))
	return
}

// A half-scale, decaying 1 kHz triangle test burst (50 ms at 48 kHz).
fixture :: proc() -> []byte {
	N :: 2400
	out := make([]byte, 44 + N * 2)
	h := header(48000, 1, N)
	copy(out, h[:])
	for i in 0 ..< N {
		amp := 16384 * (N - i) / N
		v := amp * (abs(i % 48 - 24) - 12) / 12
		le.unchecked_put_u16le(out[44 + 2 * i:], u16(i16(v)))
	}
	return out
}
