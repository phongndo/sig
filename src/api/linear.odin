package api

import "../audio"
import "../files"
import "../model"
import "../session"
import "core:fmt"

// Pin each touched leaf once per batch. A short header scan suffices even
// for a large reference, and unrelated offline samples stay editable.
@(private)
Recording_Cache :: struct {
	root:      files.Directory,
	remaining: int,
	sources:   map[string]audio.PCM,
}

@(private)
recording_info :: proc(data: rawptr, id: string) -> (rate, frames: int, err: string) {
	cache := (^Recording_Cache)(data)
	if pcm, ok := cache.sources[id]; ok {return pcm.rate, pcm.frames, ""}
	if !model.valid_id(id) || len(cache.sources) >= model.MAX_ITEMS {
		return 0, 0, "invalid recording source"
	}
	dir := files.directory_child(cache.root, "assets")
	if dir == files.INVALID {return 0, 0, "missing assets directory"}
	defer files.close(dir)
	file, why := files.open_leaf_reader(dir, fmt.aprintf("%s.wav", id), audio.MAX_PROJECT_WAVE)
	if why != "" {return 0, 0, "cannot open recording"}
	defer files.close_reader(&file)
	pcm, _, problem := audio.project_wave(&file, cache.remaining)
	if problem != "" {return 0, 0, problem}
	cache.remaining -= audio.wave_charge(&file, pcm)
	cache.sources[id] = pcm
	return pcm.rate, pcm.frames, ""
}

@(private)
apply_edits :: proc(
	root: files.Directory,
	s: ^session.State,
	b: session.Batch,
	imported: []session.Note_Insert = nil,
) -> string {
	cache := Recording_Cache {
		root      = root,
		remaining = audio.MAX_PROJECT_WAVE,
	}
	before := s.project
	if err := session.apply(s, b, {recording_info, &cache}, imported); err != "" {return err}
	// A linked duplicate, repeat or move can introduce a new placement
	// without issuing a new source edit. Check only changed recordings.
	for a in s.project.audio_clips {
		if prev, ok := model.audio_clip(&before, a.id); ok && prev == a {continue}
		rate, frames, why := recording_info(&cache, a.sample)
		if why != "" {return why}
		if rate != a.rate || frames != a.frames {return "recording rate or frame count changed"}
	}
	if err := validate_enabled_lanes(root, &before, &s.project); err != "" {return err}
	if err := validate_enabled_prints(root, &before, &s.project); err != "" {return err}
	return validate_loops(root, &s.project, b.commands)
}
