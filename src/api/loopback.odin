// Local, file-only operations. Neither the input nor the output device
// is opened here and no user preference is read or written.
package api

import "../analysis"
import "../audio"
import "../files"
import le "core:encoding/endian"
import "core:strings"

Loopback_Reference :: struct {
	ok:                                    bool,
	path:                                  string,
	sample_rate, frames, channels, probes: int,
	peak:                                  f64,
}

loopback_reference :: proc(path: string) -> (Loopback_Reference, string) {
	if !strings.has_suffix(path, ".wav") {return {}, "choose a new .wav file"}
	pcm := analysis.loopback_reference()
	defer delete(pcm)
	h := audio.header(analysis.LOOPBACK_RATE, 2, analysis.LOOPBACK_FRAMES)
	data := make([]byte, len(h) + 2 * len(pcm))
	defer delete(data)
	copy(data, h[:])
	peak: i32
	for v, i in pcm {
		le.unchecked_put_u16le(data[len(h) + 2 * i:], u16(v))
		peak = max(peak, abs(i32(v)))
	}
	if why := files.publish(path, data); why != "" {return {}, why}
	return {
			ok = true,
			path = path,
			sample_rate = analysis.LOOPBACK_RATE,
			frames = analysis.LOOPBACK_FRAMES,
			channels = 2,
			probes = analysis.LOOPBACK_PROBES,
			peak = f64(peak) / 32768,
		},
		""
}

Loopback_Measurement :: struct {
	ok:                                         bool,
	sample_rate, frames, probes:                int,
	delay_frames, recommended_offset_frames:    int,
	applied_offset_frames, placed_error_frames: Maybe(int) `json:",omitempty"`,
	channels:                                   []analysis.Loopback_Channel,
}

// Raw Take-*.wav starts at the take downbeat. Any recording offset in
// force at capture is added only when the recording becomes a clip.
// Report an absolute recommendation, never subtract that offset twice.
// Successful measurements return caller-owned channel rows.
measure_loopback :: proc(
	path: string,
	channel := 0,
	offset: Maybe(int) = nil,
) -> (
	Loopback_Measurement,
	string,
) {
	if n, ok := offset.?; ok && (n < -analysis.LOOPBACK_RATE || n > analysis.LOOPBACK_RATE) {
		return {}, "expected a recording offset within one second"
	}
	data, why := files.read(path, audio.MAX_FILE_BYTES)
	if why != "" {return {}, why}
	defer delete(data)
	source, problem := audio.parse_wave(data)
	if problem != "" {return {}, problem}
	if source.width != 2 || source.rate != analysis.LOOPBACK_RATE {
		return {}, "expected the original 48 kHz PCM16 loopback take"
	}
	if source.frames > analysis.LOOPBACK_LIMIT {return {}, "loopback take exceeds 20 seconds"}
	pcm := make([]i16, source.frames * source.channels)
	defer delete(pcm)
	for &v, i in pcm {v = i16(le.unchecked_get_u16le(source.data[2 * i:]))}
	rows, delay, err := analysis.measure_loopback(pcm, source.rate, source.channels, channel)
	if err != "" {return {}, err}
	result := Loopback_Measurement {
		ok                        = true,
		sample_rate               = source.rate,
		frames                    = source.frames,
		probes                    = analysis.LOOPBACK_PROBES,
		delay_frames              = delay,
		recommended_offset_frames = -delay,
		channels                  = rows,
	}
	if n, supplied := offset.?; supplied {
		result.applied_offset_frames = n
		result.placed_error_frames = delay + n
	}
	return result, ""
}
