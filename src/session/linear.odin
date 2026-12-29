package session

import "../model"

Clip_Split :: struct {
	id, right_id: string,
	frame:        int,
}
Clip_Trim :: struct {
	id:                     string,
	start_frame, end_frame: int,
}
// Absolute timeline position of the first visible sample, measured at
// the source rate. This does not trim the recording or change its fades.
Clip_Align :: struct {
	id:    string,
	frame: int,
}
Clip_Fade :: struct {
	id:                string,
	fade_in, fade_out: int,
}

// Only the host supplies a recording lookup. Neither paths nor untrusted
// duration claims enter a command. Look up assets lazily, in batch order.
Recording_Lookup :: struct {
	read: proc(data: rawptr, id: string) -> (rate, frames: int, err: string),
	data: rawptr,
}

@(private)
recording :: proc(d: ^Draft, c: model.Clip) -> (model.Audio_Clip, string) {
	l := d.lanes[c.pattern]
	if l == nil || len(l.by_id) != 1 {return {}, "expected a single recording note"}
	// Tombstones may outnumber active notes in a long batch.
	d.scanned_notes += len(l.notes)
	if d.scanned_notes > MAX_NOTE_SCANS {return {}, "note operation budget exceeded"}
	pat := d.patterns[model.index(d.patterns[:], c.pattern)]
	for _, i in l.by_id {pat.notes = l.notes[i:i + 1]}
	id := pat.notes[0].sample
	i := model.index(d.samples[:], id)
	if !model.valid_id(id) || i < 0 {return {}, "unknown sample"}
	if d.samples[i].kind != "" {return {}, "audio clips require a WAV"}
	if d.lookup.read == nil {return {}, "missing recording metadata"}
	rate, frames, err := d.lookup.read(d.lookup.data, id)
	if err != "" {return {}, err}
	if a, ok := d.audio[c.id]; ok {
		if a.rate != rate || a.frames != frames || !model.valid_audio_clip(a, c, pat, d.tempo) {
			return {}, "recording or clip changed"
		}
		return a, ""
	}
	a, ok := model.initial_audio_clip(c, pat, d.tempo, rate, frames)
	if !ok {return {}, "expected a full recording at its original pitch"}
	return a, ""
}

// A split partitions the same source clock and any ramp that crosses it.
// Callers assign identities after choosing which piece to retain.
@(private)
split_recording :: proc(a: model.Audio_Clip, frame: int) -> (left, right: model.Audio_Clip) {
	left, right = a, a
	left.end_frame, right.start_frame = frame, frame
	in_end, out_start := a.fade_start + a.fade_in, a.fade_end - a.fade_out
	if frame >= in_end {
		right.fade_in = 0
		right.fade_start = min(frame, out_start)
	}
	if frame <= out_start {
		left.fade_out = 0
		left.fade_end = max(frame, in_end)
	}
	return
}

@(private)
edit_recording :: proc(d: ^Draft, id: string, cmd: Command) -> string {
	i := model.index(d.clips[:], id)
	if i < 0 {return "unknown clip"}
	c := d.clips[i]
	a, err := recording(d, c)
	if err != "" {return err}
	#partial switch op in cmd {
	case Clip_Split:
		if !model.valid_id(op.right_id) || model.index(d.clips[:], op.right_id) >= 0 {
			return "invalid or duplicate right clip ID"
		}
		if len(d.clips) >= model.MAX_CLIPS {return "too many clips"}
		if op.frame <= a.start_frame || op.frame >= a.end_frame {
			return "split frame must be inside the clip"
		}
		right: model.Audio_Clip
		a, right = split_recording(a, op.frame)
		right.id = op.right_id
		c.id, c.tick = op.right_id, model.tick_at_source(a, d.tempo, op.frame)
		append(&d.clips, c)
		d.audio[right.id] = right
	case Clip_Trim:
		if op.start_frame < max(0, model.source_at_tick(a, d.tempo, 0)) ||
		   op.end_frame <= op.start_frame ||
		   op.end_frame > a.frames {
			return "trim outside recording bounds"
		}
		a.start_frame, a.end_frame = op.start_frame, op.end_frame
		d.clips[i].tick = model.tick_at_source(a, d.tempo, a.start_frame)
		a.fade_start, a.fade_end = a.start_frame, a.end_frame
		if a.fade_in + a.fade_out > a.end_frame - a.start_frame {
			return "shorten the fades before trimming"
		}
	case Clip_Align:
		if op.frame < 0 ||
		   op.frame >
			   model.frame(model.MAX_TICK, d.tempo, a.rate) - (a.end_frame - a.start_frame) {
			return "clip alignment outside timeline"
		}
		// The tick before the requested frame is the visible clip start.
		// Place the anchor on whichever adjacent tick maps into the WAV.
		tick := model.tick_at_frame(op.frame, d.tempo, a.rate)
		a.origin_tick = tick
		a.origin_frame = a.start_frame + model.frame(tick, d.tempo, a.rate) - op.frame
		if a.origin_frame < 0 {
			a.origin_tick += 1
			a.origin_frame = a.start_frame + model.frame(a.origin_tick, d.tempo, a.rate) - op.frame
		}
		if a.origin_frame >= a.frames {return "recording has no tick at this position"}
		d.clips[i].tick = tick
	case Clip_Fade:
		if op.fade_in < 0 ||
		   op.fade_out < 0 ||
		   op.fade_in > a.end_frame - a.start_frame - op.fade_out {
			return "fades must fit inside the clip"
		}
		a.fade_start, a.fade_end = a.start_frame, a.end_frame
		a.fade_in, a.fade_out = op.fade_in, op.fade_out
	}
	d.audio[id] = a
	return ""
}

@(private)
draft_length :: proc(d: ^Draft, c: model.Clip, length: int) -> int {
	if a, ok := d.audio[c.id]; ok {
		return max(1, model.tick_at_source(a, d.tempo, a.end_frame) - c.tick)
	}
	return length
}

@(private)
copy_recording :: proc(d: ^Draft, src, dest: model.Clip) {
	if a, ok := d.audio[src.id]; ok {
		a.id = dest.id
		if src.id == dest.id ||
		   src.tick != dest.tick {a.origin_tick, a.origin_frame = dest.tick, a.start_frame}
		d.audio[a.id] = a
	}
}
