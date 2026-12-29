package api

import "../audio"
import "../files"
import "../model"
import "../session"
import "core:encoding/json"
import "core:fmt"
import "core:os"

@(private)
Audio_Import :: struct {
	ok:                           bool,
	revision, commands:           int,
	sample, track, pattern, clip: string,
	start_tick, rate, frames:     int,
}

// An undo removes the project references but keeps the WAV for redo.
// Avoid reusing an occupied asset name even after a long history of takes.
@(private)
recording_id :: proc(
	s: ^session.State,
	assets: files.Directory,
	requested: string,
) -> (
	string,
	string,
) {
	p := &s.project
	if requested != "" && !model.valid_id(requested) {return "", "invalid recording ID"}
	for n in 1 ..= model.MAX_CLIPS + 3 * model.MAX_ITEMS + 1 {
		id := requested if requested != "" else fmt.aprintf("take-%d", s.revision + n)
		if model.index(p.samples, id) < 0 &&
		   model.index(p.tracks, id) < 0 &&
		   model.index(p.patterns, id) < 0 &&
		   model.index(p.clips, id) < 0 {
			// The eventual publication is exclusive even if this probe misses
			// an inaccessible leaf or another writer creates one concurrently.
			file, err := files.open_leaf_reader(assets, fmt.aprintf("%s.wav", id), max(int))
			if err != "" {return id, ""}
			files.close_reader(&file)
		}
		if requested != "" {return "", "recording ID already in use"}
	}
	return "", "no free recording ID"
}

// Charge each placed source once, including linked and split recordings.
// An offline asset must not prevent a new recording from being saved.
@(private)
recording_budget :: proc(p: ^model.Project, assets: files.Directory) -> (int, string) {
	used: [model.MAX_ITEMS]bool
	for clip in p.clips {
		if !clip.muted {used[model.index(p.patterns, clip.pattern)] = true}
	}
	needed := make(map[string]bool, len(p.samples))
	for pattern, i in p.patterns {
		if used[i] {for note in pattern.notes {needed[note.sample] = true}}
	}
	remaining := audio.MAX_PROJECT_WAVE
	for id in needed {
		r, err := files.open_leaf_reader(assets, fmt.aprintf("%s.wav", id), audio.MAX_PROJECT_WAVE)
		if err != "" {continue}
		defer files.close_reader(&r)
		pcm, _, why := audio.project_wave(&r, remaining)
		if why != "" {return 0, why}
		remaining -= audio.wave_charge(&r, pcm)
	}
	return remaining, ""
}

// The caller owns the project lock and removes a newly published asset
// if the manifest save fails. No source path is stored in the transaction.
@(private)
import_recording :: proc(
	s: ^session.State,
	batch: session.Batch,
	obj: json.Object,
	assets: files.Directory,
	grants: Grants,
) -> (
	Audio_Import,
	string,
) {
	source, _ := obj["path"].(string)
	name, _ := obj["name"].(string)
	requested, _ := obj["id"].(string)
	at := number(obj, "start_tick", 0)
	if source == "" {return {}, "recording path required"}
	if at >= model.MAX_TICK {return {}, "start_tick outside timeline"}
	if name != "" && !model.valid_name(name) {return {}, "invalid recording name"}
	id, why := recording_id(s, assets, requested)
	if why != "" {return {}, why}
	if name == "" {
		_, name = os.split_path(source)
		if !model.valid_name(name) {name = id}
	}
	budget, issue := recording_budget(&s.project, assets)
	if issue != "" {return {}, issue}
	r: files.Reader
	if batch.origin == "mcp" {
		dir, err := files.open_dir(grants.import_dir)
		if err != "" {return {}, err}
		defer files.close(dir)
		r, why = files.open_leaf_reader(dir, source, audio.MAX_PROJECT_WAVE)
	} else {
		r, why = files.open_reader(source, audio.MAX_PROJECT_WAVE)
	}
	if why != "" {return {}, why}
	defer files.close_reader(&r)
	pcm, encoded, err := inspect_recording(&r, source, budget)
	if err != "" {return {}, err}
	ticks := model.tick_at_frame(pcm.frames, s.project.tempo_milli, pcm.rate)
	if ticks < 1 {return {}, "recording is shorter than one tick"}
	b := batch
	b.commands = []session.Command {
		session.Import{id, name},
		session.Track_Create{id, name},
		session.Pattern_Create{id, name, 1},
		session.Pattern_Resize{id, ticks},
		session.Note_Insert{pattern = id, id = id, sample = id, key = 60, velocity = 127},
		session.Clip_Insert{id, id, id, at, nil},
		session.Clip_Trim{id, 0, pcm.frames},
	}
	// Validate the complete edit before publishing anything. Supply the
	// measured header in lieu of opening a file that does not yet exist.
	cache: Recording_Cache
	cache.sources[id] = pcm
	if why = session.apply(s, b, {recording_info, &cache}); why != "" {return {}, why}
	leaf := fmt.aprintf("%s.wav", id)
	if why = publish_recording(&r, pcm, encoded, assets, leaf, budget); why != "" {return {}, why}
	return {true, s.revision, len(b.commands), id, id, id, id, at, pcm.rate, pcm.frames}, ""
}
