package api

import "../audio"
import "../files"
import "../model"
import "../session"
import "core:encoding/json"

// Encode the same immutable score for the desktop worker and CLI. Project
// paths, native modules and parameter settings are never part of the score.
score_bytes :: proc(
	p: ^model.Project,
	revision: int,
	clip, sample: string,
	whole_pattern: bool,
) -> (
	[]byte,
	string,
) {
	score, why := model.clip_score(p, revision, clip, sample, whole_pattern)
	if why != "" {return nil, why}
	data, err := json.marshal(score)
	if err != nil {return nil, "cannot encode clip score"}
	if len(data) > model.MAX_SCORE_BYTES {return nil, "clip score exceeds 8 MiB"}
	return data, ""
}

@(private)
write_score :: proc(p: ^model.Project, revision: int, obj: json.Object) -> ([]byte, bool) {
	clip, _ := obj["clip"].(string)
	sample, _ := obj["sample"].(string)
	whole, _ := obj["whole_pattern"].(bool)
	output, _ := obj["output"].(string)
	if output == "" {return failure("invalid", "score output path required", revision)}
	data, why := score_bytes(p, revision, clip, sample, whole)
	if why != "" {return failure("invalid", why, revision)}
	if err := files.publish(output, data); err != "" {return failure("io", err, revision)}
	return reply(struct {
		ok:                   bool,
		revision:             int,
		clip, sample, output: string,
		whole_pattern:        bool,
	}{true, revision, clip, sample, output, whole})
}

// Keep the source pattern for every other clip. Build the replacement
// with the bounded note suffix so a long lane needs no per-note commands.
@(private)
freeze_commands :: proc(
	s: ^session.State,
	obj: json.Object,
	id, name: string,
) -> (
	[]session.Command,
	[]session.Note_Insert,
	model.Clip_Score,
	string,
) {
	clip, _ := obj["clip"].(string)
	sample, _ := obj["sample"].(string)
	whole, _ := obj["whole_pattern"].(bool)
	p := &s.project
	score, why := model.clip_score(p, s.revision, clip, sample, whole)
	if why != "" {return nil, nil, {}, why}
	c := p.clips[model.index(p.clips, clip)]
	pattern := p.patterns[model.index(p.patterns, c.pattern)]
	retained := len(pattern.notes) - len(score.notes)
	room := model.MAX_NOTES
	for pat in p.patterns {room -= len(pat.notes)}
	if retained + 1 > room {
		return nil,
			nil,
			{},
			"freeze would exceed 32768 project notes including the original pattern"
	}
	ops := make([]session.Command, 4)
	ops[0] = session.Import{id, name}
	ops[1] = session.Pattern_Create{id, name, 1}
	ops[2] = session.Pattern_Resize{id, pattern.length}
	ops[3] = session.Clip_Assign{clip, id}
	notes := make([]session.Note_Insert, retained + 1)
	note_id := "freeze"
	if !whole {
		// Preserve lane order and reuse the first replaced ID. Even a
		// retained note called "freeze" cannot collide with this trigger.
		note_id = ""
		i := 0
		for n in pattern.notes {
			if n.sample == sample {
				if note_id == "" {note_id = n.id}
				continue
			}
			notes[i] = {id, n.id, n.sample, n.tick, n.key, n.velocity, n.duration}
			i += 1
		}
	}
	notes[retained] = {
		pattern  = id,
		id       = note_id,
		sample   = id,
		key      = 60,
		velocity = 127,
	}
	return ops, notes, score, ""
}

@(private)
validate_freeze :: proc(score: ^model.Clip_Score, data: []byte) -> string {
	pcm, why := audio.parse_wave(data)
	if why != "" {return why}
	clock := model.Clock{score.tempo_milli, score.tempo_points}
	first := model.frame(score.start_tick, clock, pcm.rate)
	last := model.frame(score.start_tick + score.length, clock, pcm.rate)
	if pcm.channels != 2 || pcm.width != 2 {return "expected a stereo 16-bit PCM bounce"}
	if pcm.frames < last - first ||
	   pcm.frames >
		   last -
			   first +
			   10 *
				   pcm.rate {return "bounce length must match the clip plus up to 10 seconds of tail"}
	return ""
}
