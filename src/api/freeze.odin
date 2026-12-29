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

// Build a single transaction under the project writer lock. Cloning keeps
// all other references to the original pattern intact. The first replaced
// note ID is free to reuse in the new pattern even if other lanes are dense.
@(private)
freeze_commands :: proc(
	s: ^session.State,
	obj: json.Object,
	id, name: string,
) -> (
	[]session.Command,
	model.Clip_Score,
	string,
) {
	clip, _ := obj["clip"].(string)
	sample, _ := obj["sample"].(string)
	whole, _ := obj["whole_pattern"].(bool)
	p := &s.project
	score, why := model.clip_score(p, s.revision, clip, sample, whole)
	if why != "" {return nil, {}, why}
	c := p.clips[model.index(p.clips, clip)]
	pattern := p.patterns[model.index(p.patterns, c.pattern)]
	ops := make([dynamic]session.Command, 0, len(score.notes) + 5)
	append(&ops, session.Import{id, name})
	note_id := ""
	if whole {
		append(
			&ops,
			session.Pattern_Create{id, name, 1},
			session.Pattern_Resize{id, pattern.length},
		)
		note_id = "freeze"
	} else {
		append(&ops, session.Pattern_Clone{id, name, pattern.id})
		for n in pattern.notes {
			if n.sample != sample {continue}
			if note_id == "" {note_id = n.id}
			append(&ops, session.Note_Remove{id, n.id})
		}
	}
	append(
		&ops,
		session.Note_Insert{pattern = id, id = note_id, sample = id, key = 60, velocity = 127},
		session.Clip_Assign{clip, id},
	)
	return ops[:], score, ""
}

@(private)
validate_freeze :: proc(score: ^model.Clip_Score, data: []byte) -> string {
	pcm, why := audio.parse_wave(data)
	if why != "" {return why}
	first := model.frame(score.start_tick, score.tempo_milli, pcm.rate)
	last := model.frame(score.start_tick + score.length, score.tempo_milli, pcm.rate)
	if pcm.channels != 2 || pcm.width != 2 {return "expected a stereo 16-bit PCM bounce"}
	if pcm.frames < last - first ||
	   pcm.frames >
		   last -
			   first +
			   10 *
				   pcm.rate {return "bounce length must match the clip plus up to 10 seconds of tail"}
	return ""
}
