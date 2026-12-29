package pluginhost

import "../audio"
import "../files"
import "../model"

// Use the same real-time processor mode, 128-frame packets and scheduled
// transport as Rehearse. Pull as fast as possible, without a device or ring.
// The caller fences the completed private writer against the source revision.
@(private)
stage_lane :: proc(req: Request, writer: ^files.Writer) -> (Report, string) {
	if req.project == nil || req.track == "" {return {}, "a MIDI lane needs a project track"}
	if req.source != "" || len(req.notes) != 0 || req.score != "" {
		return {}, "choose a MIDI lane, WAV, score or note source"
	}
	rate := req.rate if req.rate != 0 else 48000
	if req.freeze && (rate != model.FREEZE_RATE || req.in_mix || len(req.settings) > 0) {
		return {}, "freeze requires an unmodified 48 kHz pre-fader print"
	}
	s, why := plan_rehearsal(
		req.project,
		req.root,
		req.track,
		req.lane,
		rate,
		with_mix = req.in_mix,
	)
	if why != "" {return {}, why}
	inst, issue := open(req.format, req.path, req.id, req.state, live = true)
	if issue != "" {return {}, issue}
	defer close(inst)
	if err := prepare_listener(s, inst, 128, req.settings, 1000); err != "" {return {}, err}
	if s.frames <= 0 {return {}, "empty MIDI print"}
	if req.freeze &&
	   s.frames >
		   model.MAX_FREEZE_FRAMES {return {}, "instrument print exceeds the freeze duration limit"}
	if s.frames > ((1 << 32) - 44) / 4 {return {}, "MIDI print exceeds 4 GiB WAV limit"}
	report := s.timing
	report.ok, report.format, report.id = true, req.format, inst.info.id
	report.output, report.revision = req.output, req.revision
	report.track, report.lane, report.tap = req.track, req.lane, "pre-fader"
	report.rendered_frames = s.frames
	if s.mix != nil {
		report.in_mix = true
		report.mix_latency_frames, report.mix_tail_frames = s.mix.latency, s.mix.tail
	}
	writer^, why = files.begin(req.output, readable = req.freeze)
	if why != "" {return {}, why}
	header := audio.header(rate, 2, s.frames)
	if !files.write(writer, header[:]) {return {}, "cannot write WAV header"}
	for written := 0; written < s.frames; {
		before := s.pos
		output, err := listen_block(s, nil, 1000)
		if err != "" {return {}, err}
		n := len(output[0])
		if s.pos <= before || n > s.frames - written {return {}, "invalid MIDI print length"}
		if n == 0 {continue}
		// Both the native and mixer delays have already been removed.
		if problem := write_block(writer, &report, nil, output, written);
		   problem != "" {return {}, problem}
		written += n
	}
	if err := release_rehearsal(s); err != "" {return {}, err}
	return report, ""
}
