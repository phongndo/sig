// A freeze is the exact Sig stereo print, including its canonical header.
// One pinned sequential read verifies bytes and (for playback) decodes the
// same blocks. Nothing is exposed to a caller or a lease until verified.
package audio

import "../files"
import "../model"
import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"

freeze_leaf :: proc(f: ^model.Frozen_Lane) -> string {
	if !model.valid_preset_sha256(f.wav_sha256) {return ""}
	return fmt.aprintf("%s.freeze.wav", f.wav_sha256)
}

frozen_wave_digest :: proc(r: ^files.Reader, frames: int) -> (string, string) {
	digest, why := read_frozen_wave(r, frames, nil)
	if why != "" {return "", why}
	return string(hex.encode(digest[:])), ""
}

verify_frozen_wave :: proc(r: ^files.Reader, f: ^model.Frozen_Lane) -> string {
	if f == nil || !model.valid_preset_sha256(f.wav_sha256) {return "invalid frozen WAV digest"}
	digest, why := read_frozen_wave(r, f.frames, nil)
	if why != "" {return why}
	expected: [sha2.DIGEST_SIZE_256]byte
	hex.decode_into_buffer(transmute([]byte)f.wav_sha256, expected[:])
	if expected != digest {return "frozen WAV digest mismatch"}
	return ""
}

@(private)
read_frozen_wave :: proc(
	r: ^files.Reader,
	frames: int,
	out: [][2]f32,
) -> (
	[sha2.DIGEST_SIZE_256]byte,
	string,
) {
	if r == nil || frames < 1 || frames > model.MAX_FREEZE_FRAMES || r.size != 44 + frames * 4 {
		return {}, "invalid frozen WAV length"
	}
	before, ok := files.reader_stamp(r)
	if !ok {return {}, "cannot inspect frozen WAV"}
	h: [44]byte
	if !files.read_exact(r, 0, h[:]) || h != header(model.FREEZE_RATE, 2, frames) {
		return {}, "expected a Sig 48 kHz stereo 16-bit WAV"
	}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, h[:])
	block: [64 * 1024]byte
	for at := 0; at < frames; {
		n := min(frames - at, len(block) / 4)
		data := block[:n * 4]
		if !files.read_exact(r, 44 + at * 4, data) {return {}, "short frozen WAV read"}
		sha2.update(&ctx, data)
		if out != nil {
			decode_into({data = data, channels = 2, width = 2}, out[at:at + n])
		}
		at += n
	}
	if after, valid := files.reader_stamp(r); !valid || after != before {
		return {}, "frozen WAV changed during read"
	}
	digest: [sha2.DIGEST_SIZE_256]byte
	sha2.final(&ctx, digest[:])
	return digest, ""
}

// Charge each current print once, even if some tracks are muted while
// importing. Count the whole canonical file or decoded PCM with its guard
// frame, whichever is larger. No WAV or linked plug-in state is opened.
frozen_budget :: proc(p: ^model.Project) -> int {
	if len(p.freezes) > model.MAX_FREEZES || len(p.prints) > model.MAX_PRINTS {
		return MAX_PROJECT_WAVE + 1
	}
	seen: [model.MAX_FREEZES + model.MAX_PRINTS]string
	count, total := 0, 0
	charge :: proc(seen: []string, count, total: ^int, digest: string, frames: int) {
		for sha in seen[:count^] {if sha == digest {return}}
		seen[count^] = digest
		count^ += 1
		total^ += max(44 + 4 * frames, (frames + 1) * size_of([2]f32))
	}
	for &f in p.freezes {
		if f.bypassed || !model.freeze_current(p, &f) {continue}
		charge(seen[:], &count, &total, f.wav_sha256, f.frames)
	}
	for &c in p.prints {
		if !c.bypassed {charge(seen[:], &count, &total, c.wav_sha256, c.frames)}
	}
	return total
}
