// Bounded, explicit, offline stereo WAV FX bounce using Apple's AUv2 path.
// Reuses src/audio WAV validation and src/files descriptor-relative atomic
// publication (never overwrites an existing destination file).
package audiounit

import "../audio"
import "../files"
import le "core:encoding/endian"
import "core:fmt"
import "core:math"

BOUNCE_BLOCK_FRAMES :: 1024
BOUNCE_MAX_INPUT_BYTES :: audio.MAX_FILE_BYTES
BOUNCE_MAX_SECONDS :: 600
BOUNCE_MAX_TAIL_SECONDS :: 10.0
BOUNCE_MAX_LATENCY_SECONDS :: 10.0

Setting :: struct {
	id:    u32,
	value: f32,
}

Report :: struct {
	manufacturer:    u32,
	subtype:         u32,
	rate:            int,
	latency_frames:  int,
	latency_seconds: f64,
	input_frames:    int,
	tail_frames:     int,
	rendered_frames: int,
	peak:            f64,
	clipped_frames:  int,
	tail_cap_sec:    f64,
	tail_capped:     bool,
}

// Offline stereo WAV FX bounce through an explicit AUv2 effect descriptor.
// Input mono or stereo integer PCM WAV (<= 16 MiB, 8..192 kHz) is streamed in
// 1024-frame blocks to a new stereo 16-bit PCM WAV at dest without overwriting.
// Tail is capped at BOUNCE_MAX_TAIL_SECONDS (10 s); leading AU latency frames
// are compensated when reported within bounds.
bounce :: proc(
	wav, dest: string,
	manufacturer, subtype: u32,
	parameters: []Setting,
) -> (
	Report,
	string,
) {
	if wav == "" || dest == "" {return {}, "source and destination paths are required"}
	if len(parameters) > MAX_PARAMS {return {}, "too many parameter settings"}
	for p in parameters {
		if math.is_nan(p.value) || math.is_inf(p.value) {return {}, "invalid parameter value"}
	}

	raw, read_err := files.read(wav, BOUNCE_MAX_INPUT_BYTES)
	if read_err != "" {return {}, read_err}
	defer delete(raw)

	src, wav_err := audio.parse_wave(raw)
	if wav_err != "" {return {}, wav_err}
	if src.frames <= 0 || src.frames > src.rate * BOUNCE_MAX_SECONDS {
		return {}, "input WAV duration outside 1..600s bound"
	}

	desc := Descriptor {
		type         = TYPE_EFFECT,
		subtype      = subtype,
		manufacturer = manufacturer,
	}
	u, open_st := open(desc, f64(src.rate), BOUNCE_BLOCK_FRAMES, offline = true)
	if open_st != 0 || u == nil {
		return {}, fmt.tprintf("cannot open AudioUnit effect (status %d)", open_st)
	}
	defer close(u)

	for p in parameters {
		if pst := set_param(u, p.id, p.value); pst != 0 {
			return {}, fmt.tprintf("cannot set AudioUnit parameter %d (status %d)", p.id, pst)
		}
	}
	if rst := reset(u); rst != 0 {
		return {}, fmt.tprintf("cannot reset AudioUnit (status %d)", rst)
	}

	lat_sec, has_lat := latency_seconds(u)
	if !has_lat {lat_sec = 0}
	if lat_sec > BOUNCE_MAX_LATENCY_SECONDS {
		return {}, "AudioUnit reported excessive latency"
	}
	lat_fr := int(math.round(lat_sec * f64(src.rate)))

	raw_tail, has_tail := tail_seconds(u)
	tail_sec := raw_tail if has_tail else 0.0
	tail_capped := false
	if tail_sec > BOUNCE_MAX_TAIL_SECONDS {
		tail_sec = BOUNCE_MAX_TAIL_SECONDS
		tail_capped = true
	}
	tail_fr := int(math.round(tail_sec * f64(src.rate)))

	rendered := src.frames + tail_fr
	if rendered > src.rate * BOUNCE_MAX_SECONDS || rendered > (1 << 28) {
		return {}, "rendered WAV exceeds 10-minute offline bound"
	}

	writer, w_err := files.begin(dest)
	if w_err != "" {return {}, w_err}
	defer files.discard(&writer)

	hdr := audio.header(src.rate, 2, rendered)
	if !files.write(&writer, hdr[:]) {return {}, "cannot write WAV header"}

	report := Report {
		manufacturer    = manufacturer,
		subtype         = subtype,
		rate            = src.rate,
		latency_frames  = lat_fr,
		latency_seconds = lat_sec,
		input_frames    = src.frames,
		tail_frames     = tail_fr,
		rendered_frames = rendered,
		tail_cap_sec    = BOUNCE_MAX_TAIL_SECONDS,
		tail_capped     = tail_capped,
	}

	in_l, in_r, out_l, out_r: [BOUNCE_BLOCK_FRAMES]f32
	pcm_out: [BOUNCE_BLOCK_FRAMES * 4]byte
	stride := src.channels * src.width
	r_offset := (src.channels - 1) * src.width
	total_run := lat_fr + rendered

	for pos := 0; pos < total_run; {
		n := min(BOUNCE_BLOCK_FRAMES, total_run - pos)
		for i in 0 ..< n {
			f := pos + i
			if f < src.frames {
				base := src.data[f * stride:]
				in_l[i] = audio.decode_channel(base, src.width)
				in_r[i] = audio.decode_channel(base[r_offset:], src.width)
			} else {
				in_l[i] = 0
				in_r[i] = 0
			}
		}
		if st := render_audio(
			u,
			raw_data(in_l[:]),
			raw_data(in_r[:]),
			raw_data(out_l[:]),
			raw_data(out_r[:]),
			n,
		); st != 0 {
			return {}, fmt.tprintf("AudioUnit render failed (status %d)", st)
		}

		skip := max(0, lat_fr - pos)
		if skip < n {
			emit := n - skip
			for j in 0 ..< emit {
				l := f64(out_l[skip + j])
				r := f64(out_r[skip + j])
				if math.is_nan(l) || math.is_inf(l) || math.is_nan(r) || math.is_inf(r) {
					return {}, "AudioUnit produced non-finite samples"
				}
				report.peak = max(report.peak, abs(l), abs(r))
				if abs(l) > 1.0 || abs(r) > 1.0 {report.clipped_frames += 1}
				ql := i16(clamp(math.round(l * 32768.0), -32768.0, 32767.0))
				qr := i16(clamp(math.round(r * 32768.0), -32768.0, 32767.0))
				le.unchecked_put_u16le(pcm_out[j * 4:], u16(ql))
				le.unchecked_put_u16le(pcm_out[j * 4 + 2:], u16(qr))
			}
			if !files.write(&writer, pcm_out[:emit * 4]) {
				return {}, "cannot write WAV samples"
			}
		}
		pos += n
	}

	if commit_err := files.commit(&writer, replace = false); commit_err != "" {
		return {}, commit_err
	}
	return report, ""
}
