package recording

import "../files"
import endian "core:encoding/endian"

@(private)
metadata :: proc(r: ^files.Reader, kind: Format, budget: int) -> (Info, string) {
	if kind == .MP3 {return mpeg_frames(r, budget)}
	if kind != .FLAC {return {}, "expected MP3 or FLAC"}
	// Native FLAC starts with a fixed-size STREAMINFO metadata block.
	h: [42]byte
	if !files.read_exact(r, 0, h[:]) ||
	   string(h[:4]) != "fLaC" ||
	   h[4] & 0x7f != 0 ||
	   string(h[5:8]) != "\x00\x00\x22" {
		return {}, "invalid FLAC stream header"
	}
	fields := endian.unchecked_get_u64be(h[18:])
	bits := 1 + int((fields >> 36) & 31)
	if bits < 4 || bits > 24 {return {}, "expected FLAC with up to 24 bits per channel"}
	return Info {
			kind = .FLAC,
			end = r.size,
			rate = int(fields >> 44),
			channels = 1 + int((fields >> 41) & 7),
			width = 2 if bits <= 16 else 3,
			frames = int(fields & 0xfffffffff),
		},
		""
}

// The native MP3 decoder treats a short final packet as end-of-stream.
// Check every Layer III packet boundary, including variable bitrates, so
// a partial download cannot silently replace the intended recording.
@(private)
mpeg_frames :: proc(r: ^files.Reader, budget: int) -> (Info, string) {
	head: [10]byte
	if !files.read_exact(r, 0, head[:]) {return {}, "short MP3 header"}
	start, end := 0, r.size
	if string(head[:3]) == "ID3" {
		for b in head[6:] {
			if b >= 128 {return {}, "invalid ID3 length"}
			start = (start << 7) | int(b)
		}
		start += 10
		if head[3] == 4 && head[5] & 0x10 != 0 {start += 10}
	}
	if end >= 128 &&
	   files.read_exact(r, end - 128, head[:3]) &&
	   string(head[:3]) == "TAG" {end -= 128}
	// Expose just the MPEG stream. The callback decoder has no tell
	// method and can otherwise skip the last audio frame before ID3v1.
	info := Info {
		kind  = .MP3,
		start = start,
		end   = end,
		width = 3,
	}
	frequencies := [3]int{44100, 48000, 32000}
	v1 := [15]int{0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320}
	v2 := [15]int{0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160}
	frames := 0
	for at := start; at < end; {
		if end - at < 4 || !files.read_exact(r, at, head[:4]) {return {}, "incomplete MP3 frame"}
		version := (head[1] >> 3) & 3
		bitrate := head[2] >> 4
		frequency := (head[2] >> 2) & 3
		if head[0] != 0xff ||
		   head[1] & 0xe6 != 0xe2 ||
		   version == 1 ||
		   bitrate == 0 ||
		   bitrate == 15 ||
		   frequency == 3 {
			return {}, "expected a complete MPEG Layer III stream"
		}
		rate := frequencies[frequency]
		scale := 144000 * v1[bitrate]
		if version != 3 {
			rate /= 2 if version == 2 else 4
			scale = 72000 * v2[bitrate]
		}
		channels := 1 if head[3] >> 6 == 3 else 2
		if at != start &&
		   (info.rate != rate ||
				   info.channels != channels) {return {}, "MP3 format changes midstream"}
		info.rate, info.channels = rate, channels
		frames += 1152 if version == 3 else 576
		// Allow one Xing frame and the two 12-bit delay/padding counts.
		if frames >
		   min(budget / 8 - 1, rate * 600) +
			   1152 +
			   2 * 4095 {return {}, "MP3 exceeds 10 minutes or sample budget"}
		at += scale / rate + int((head[2] >> 1) & 1)
		if at > end {return {}, "truncated MP3 frame"}
	}
	if info.rate == 0 {return {}, "no MP3 frames"}
	return info, ""
}
