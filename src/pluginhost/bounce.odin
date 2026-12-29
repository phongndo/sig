package pluginhost

import "../audio"
import "../files"
import "../model"
import le "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:slice"

Note :: struct {
	key, velocity, start_ms, duration_ms: int,
}

Request :: struct {
	state:             State_Source,
	format, path, id:  string,
	source, output:    string,
	score:             string,
	project:           ^model.Project,
	root, track, lane: string,
	in_mix:            bool,
	// Private readable prints. Freeze selects a MIDI lane. Preinsert
	// captures one channel's local voices through a stereo effect.
	freeze, preinsert: bool,
	revision:          int,
	rate:              int,
	settings:          []Setting,
	notes:             []Note,
}

Report :: struct {
	ok:                                         bool,
	format, id, source, output:                 string,
	sample_rate, input_frames, rendered_frames: int,
	latency_frames, tail_frames:                int,
	tail_capped:                                bool,
	track:                                      string `json:",omitempty"`,
	lane:                                       string `json:",omitempty"`,
	tap:                                        string `json:",omitempty"`,
	media_sha256:                               string `json:",omitempty"`,
	in_mix:                                     Maybe(bool) `json:",omitempty"`,
	mix_latency_frames:                         Maybe(int) `json:",omitempty"`,
	mix_tail_frames:                            Maybe(int) `json:",omitempty"`,
	clip, sample:                               string,
	revision:                                   int,
	whole_pattern:                              bool,
	peak:                                       f64,
	clipped_frames:                             int,
}

// Round each absolute boundary once. Release old notes before retriggering
// the same key on a shared boundary. Note IDs distinguish overlapping keys.
@(private)
schedule :: proc(notes: []Note, rate: int) -> (events: []Event, frames: int, err: string) {
	if len(notes) > MAX_NOTES {return nil, 0, "expected up to 65536 notes"}
	events = make([]Event, len(notes) * 2)
	for n, i in notes {
		if n.key < 0 ||
		   n.key > 127 ||
		   n.velocity < 1 ||
		   n.velocity > 127 ||
		   n.start_ms < 0 ||
		   n.start_ms >= MAX_MS ||
		   n.duration_ms < 1 ||
		   n.duration_ms > MAX_MS - n.start_ms {
			return nil, 0, "invalid note or duration"
		}
		start := (n.start_ms * rate + 500) / 1000
		end := ((n.start_ms + n.duration_ms) * rate + 500) / 1000
		frames = max(frames, end)
		events[2 * i] = {
			offset   = start,
			note_id  = i,
			key      = n.key,
			velocity = n.velocity,
		}
		events[2 * i + 1] = {
			offset  = end,
			note_id = i,
			key     = n.key,
		}
	}
	err = sort_events(events)
	return
}

@(private)
sort_events :: proc(events: []Event) -> string {
	slice.sort_by(events, proc(a, b: Event) -> bool {
		if a.offset != b.offset {return a.offset < b.offset}
		if (a.velocity == 0) != (b.velocity == 0) {return a.velocity == 0}
		return a.note_id < b.note_id
	})
	// Even the final releases may enter a latency or tail block. Reject
	// an indivisible group before loading native code or opening a writer.
	for i in MAX_BLOCK_EVENTS ..< len(events) {
		if events[i].offset == events[i - MAX_BLOCK_EVENTS].offset {
			return fmt.aprintf(
				"more than %d note events at frame %d",
				MAX_BLOCK_EVENTS,
				events[i].offset,
			)
		}
	}
	return ""
}

@(private)
track_position :: proc(project: ^model.Project, rate: int) -> Position {
	// A listener can outlive the source document.
	timeline := model.clock(project)
	if len(timeline.points) > 0 {timeline.points = slice.clone(timeline.points)}
	grid := model.meter_map(project)
	if len(grid.points) > 0 {grid.points = slice.clone(grid.points)}
	return {
		tempo_milli = project.tempo_milli,
		timeline = timeline,
		grid = grid,
		tempo = f64(project.tempo_milli) / 1000,
		meter = grid.base,
		rate = f64(rate),
	}
}

// The first real block sets timing for the whole pass. Both the file
// writer and the finite audition publish exactly this compensated length.
@(private)
check_timing :: proc(inst: ^Instance, report: ^Report, first: bool) -> string {
	latency, tail := processor_timing(inst)
	if first {
		rate := report.sample_rate
		if latency > rate * 10 {return "plug-in latency exceeds 10 seconds"}
		inst.latency, inst.tail = latency, tail
		report.latency_frames = latency
		report.tail_frames = min(tail, rate * 10)
		report.tail_capped = report.tail_frames < tail
		report.rendered_frames = report.input_frames + report.tail_frames
		if report.rendered_frames > rate * 600 {return "render with tail exceeds 10 minutes"}
	} else if latency != inst.latency {
		return "plug-in latency changed after the first block"
	} else if tail != inst.tail {
		return "plug-in tail changed after the first block"
	}
	return ""
}

// frame is the wet timeline, negative during the effect's initial delay.
// Feed only compensated samples and discard the mixer's own leading delay.
@(private)
mix_aligned :: proc(
	mix: ^audio.Track_Mix,
	wet: [2][]f32,
	master: ^[2][BLOCK_FRAMES]f32,
	frame: int,
) -> (
	[2][]f32,
	string,
) {
	skip := max(0, -frame)
	n := len(wet[0]) - skip
	if n <= 0 {return {}, ""}
	input := [2][]f32{wet[0][skip:], wet[1][skip:]}
	output := [2][]f32{master[0][:n], master[1][:n]}
	if !audio.process_track_mix(mix, input, output) {return {}, "track mix processing failed"}
	start := clamp(mix.latency - (frame + skip), 0, n)
	return {output[0][start:], output[1][start:]}, ""
}

// Validate input before entering native code. The caller supplies an empty
// writer and must discard it on every exit. Publication follows teardown and
// any project revision checks, outside the native module's lifetime.
// A successful private stage can still report clipping. Reject clipped
// prints before adopting them as a replacement for the original voices.
stage_bounce :: proc(req: Request, writer: ^files.Writer) -> (Report, string) {
	if writer == nil || req.output == "" {return {}, "an output WAV path is required"}
	if req.preinsert &&
	   (req.project == nil ||
			   req.track == "" ||
			   req.lane != "" ||
			   req.in_mix ||
			   req.freeze ||
			   len(req.settings) != 0 ||
			   req.rate != 0 && req.rate != model.FREEZE_RATE) {
		return {}, "a pre-insert print requires one 48 kHz project track without overrides"
	}
	if req.in_mix && req.track == "" {return {}, "--in-mix requires --track"}
	if req.lane != "" {return stage_lane(req, writer)}
	src: audio.PCM
	stream: ^audio.Track_Stream
	if req.project != nil || req.track != "" {
		if req.source != "" || len(req.notes) != 0 || req.score != "" {
			return {}, "choose one track, WAV, score or note source"
		}
		src.rate = req.rate if req.rate != 0 else 48000
		if src.rate < audio.MIN_RATE ||
		   src.rate > audio.MAX_RATE {return {}, "invalid track sample rate"}
		why: string
		if req.preinsert {
			stream, why = audio.open_preinsert_stream(req.project, req.root, req.track, src.rate)
		} else {
			stream, why = audio.open_track_stream(
				req.project,
				req.root,
				req.track,
				src.rate,
				req.in_mix,
			)
		}
		if why != "" {return {}, why}
		src.frames = stream.frames
	} else if req.source != "" {
		if req.rate != 0 ||
		   len(req.notes) != 0 ||
		   req.score != "" {return {}, "use WAV input or notes"}
		raw, read_err := files.read(req.source, audio.MAX_FILE_BYTES)
		if read_err != "" {return {}, read_err}
		why: string
		src, why = audio.parse_wave(raw)
		if why != "" {return {}, why}
	} else {
		if len(req.notes) == 0 && req.score == "" {return {}, "WAV input or notes are required"}
		src.rate = req.rate if req.rate != 0 else 48000
		if src.rate < audio.MIN_RATE ||
		   src.rate > audio.MAX_RATE {return {}, "invalid note sample rate"}
	}
	events: []Event
	note_frames: int
	schedule_err: string
	score: model.Clip_Score
	if req.score != "" {
		if len(req.notes) != 0 {return {}, "use a clip score or timed notes"}
		score, events, note_frames, schedule_err = read_score(req.score, src.rate)
	} else {
		events, note_frames, schedule_err = schedule(req.notes, src.rate)
	}
	if schedule_err != "" {return {}, schedule_err}
	frames := max(src.frames, note_frames)
	if frames <= 0 || frames > src.rate * 600 {return {}, "input exceeds 10 minutes"}
	inst, why := open(req.format, req.path, req.id, req.state)
	if why != "" {return {}, why}
	defer close(inst)
	if (req.source != "" || stream != nil) &&
	   !inst.info.has_audio_input {return {}, "plug-in has no stereo audio input"}
	if len(events) != 0 &&
	   !inst.info.has_note_input {return {}, "plug-in has no supported note input"}
	if err := prepare(inst, src.rate, req.settings); err != "" {return {}, err}
	if inst.latency > src.rate * 10 {return {}, "plug-in latency exceeds 10 seconds"}
	report := Report {
		clip          = score.clip,
		sample        = score.sample,
		revision      = score.revision,
		whole_pattern = score.whole_pattern,
		ok            = true,
		format        = req.format,
		id            = inst.info.id,
		source        = req.source,
		output        = req.output,
		sample_rate   = src.rate,
		input_frames  = frames,
	}
	begin_err: string
	writer^, begin_err = files.begin(req.output, readable = req.preinsert)
	if begin_err != "" {return {}, begin_err}

	in_buf, out_buf: [2][BLOCK_FRAMES]f32
	mix: ^audio.Track_Mix
	stride := src.width * src.channels
	origin := score_position(&score, src.rate)
	if stream != nil {
		report.track, report.revision = req.track, req.revision
		report.tap = "pre-insert" if req.preinsert else "post-fader"
		origin = track_position(req.project, src.rate)
	}
	// Some processors discover their timing on the first nonempty block.
	// Process the actual input once, with its controls, events and clock.
	// Only schedule padding and write the header once that block returns.
	total := frames
	for pos := 0; pos < total; {
		n := tempo_span(
			origin.timeline,
			int(origin.frame) + pos,
			src.rate,
			min(BLOCK_FRAMES, total - pos),
			origin.grid,
		)
		// Cut before the entire group containing the first excess event.
		// The preflight above guarantees forward progress even on a chord.
		if len(events) > MAX_BLOCK_EVENTS {
			n = min(n, events[MAX_BLOCK_EVENTS].offset - pos)
		}
		input: [2][]f32
		if stream != nil {
			input = {in_buf[0][:n], in_buf[1][:n]}
			if !audio.read_track_stream(
				stream,
				input,
			) {return {}, "track produced non-finite samples"}
		} else if inst.info.has_audio_input {
			for i in 0 ..< n {
				f := pos + i
				if f < src.frames {
					base := src.data[f * stride:]
					in_buf[0][i] = audio.decode_channel(base, src.width)
					in_buf[1][i] = audio.decode_channel(
						base[(src.channels - 1) * src.width:],
						src.width,
					)
				} else {
					in_buf[0][i], in_buf[1][i] = 0, 0
				}
			}
			input = {in_buf[0][:n], in_buf[1][:n]}
		}
		out_buf = {}
		output := [2][]f32{out_buf[0][:n], out_buf[1][:n]}
		count := 0
		for count < len(events) && events[count].offset < pos + n {
			events[count].offset -= pos
			count += 1
		}
		if !process(
			inst,
			input,
			output,
			events[:count],
			at_frame(origin, pos),
		) {return {}, "plug-in processing failed"}
		events = events[count:]
		if err := check_timing(inst, &report, pos == 0); err != "" {return {}, err}
		if pos == 0 {
			// Additional downstream drain stays in the mixer.
			total = report.rendered_frames + inst.latency
			if req.in_mix {
				mix, why = audio.open_track_mix(stream, report.tail_frames)
				if why != "" {return {}, why}
				report.in_mix = true
				report.mix_latency_frames, report.mix_tail_frames = mix.latency, mix.tail
				report.rendered_frames = mix.frames
			}
			header := audio.header(src.rate, 2, report.rendered_frames)
			if !files.write(writer, header[:]) {return {}, "cannot write WAV header"}
		}
		if err := write_block(writer, &report, mix, output, pos - inst.latency);
		   err != "" {return {}, err}
		pos += n
	}
	if mix != nil {
		out_buf = {}
		for frame := frames + report.tail_frames; frame < mix.frames + mix.latency; {
			n := min(BLOCK_FRAMES, mix.frames + mix.latency - frame)
			silence := [2][]f32{out_buf[0][:n], out_buf[1][:n]}
			if err := write_block(writer, &report, mix, silence, frame); err != "" {return {}, err}
			frame += n
		}
	}
	return report, ""
}

// The first frame of the effect output has a negative position when the
// effect needs lookahead. Only time-aligned wet frames enter the mixer.
// Both compensation stages validate even the discarded leading samples.
@(private)
write_block :: proc(
	writer: ^files.Writer,
	report: ^Report,
	mix: ^audio.Track_Mix,
	wet: [2][]f32,
	frame: int,
) -> string {
	n := len(wet[0])
	skip := clamp(-frame, 0, n)
	output := wet
	master: [2][BLOCK_FRAMES]f32
	if mix != nil {
		if !finite_audio(wet) {return "plug-in produced non-finite samples"}
		why: string
		output, why = mix_aligned(mix, wet, &master, frame)
		if why != "" {return why}
		n, skip = len(output[0]), 0
	}
	pcm: [BLOCK_FRAMES * 4]byte
	for i in 0 ..< n {
		clipped := false
		for ch in 0 ..< 2 {
			x := f64(output[ch][i])
			if math.is_nan(x) || math.is_inf(x) {
				if mix != nil {return "track mix produced non-finite samples"}
				return "plug-in produced non-finite samples"
			}
			if i < skip {continue}
			report.peak = max(report.peak, abs(x))
			clipped = clipped || abs(x) > 1
			q := i16(clamp(math.round(x * 32768), -32768.0, 32767.0))
			le.unchecked_put_u16le(pcm[(i - skip) * 4 + ch * 2:], u16(q))
		}
		if clipped {report.clipped_frames += 1}
	}
	if n > skip && !files.write(writer, pcm[:(n - skip) * 4]) {return "cannot write WAV samples"}
	return ""
}
