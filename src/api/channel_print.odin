package api

import "../audio"
import "../files"
import "../model"
import "core:fmt"

PRINT_CHANGED :: "channel print inputs changed before commit"

// Run before launching the local processor and again inside the writer
// lock. Staged output is accepted only against this exact input media.
print_input :: proc(root: string, p: ^model.Project, track, preset: string) -> (string, string) {
	assets := files.subdir(root, "assets")
	if assets == files.INVALID {return "", "missing or symlinked assets directory"}
	defer files.close(assets)
	c, why := prepare_channel(assets, p, track, preset)
	if why != "" {return "", why}
	defer delete(c.source_sha256)
	return c.media_sha256, ""
}

@(private)
prepare_channel :: proc(
	assets: files.Directory,
	p: ^model.Project,
	track, preset: string,
) -> (
	model.Channel_Print,
	string,
) {
	if p == nil {return {}, "missing project"}
	if len(p.prints) >= model.MAX_PRINTS && model.print_index(p, track) < 0 {
		return {}, "too many channel prints"
	}
	source, why := model.print_source(p, track, preset)
	if why != "" {return {}, why}
	media: audio.Media_Check
	digest, problem := audio.print_media(assets, p, &source, &media)
	if problem != "" {
		delete(source.sha256)
		return {}, problem
	}
	return {track = track, preset = preset, source_sha256 = source.sha256, media_sha256 = digest},
		""
}

Print_Info :: struct {
	track, preset, state:       string,
	frames:                     int,
	bypassed, current, missing: bool,
}

// Pin one directory per inspector. Hash only WAVs backing the rows and
// fields requested. A presence check never pays for a source fingerprint.
@(private)
Print_Inspector :: struct {
	assets: files.Directory,
	media:  audio.Media_Check,
}

@(private)
inspect_print :: proc(
	view: ^Print_Inspector,
	p: ^model.Project,
	c: ^model.Channel_Print,
	check_source := true,
	check_file := true,
) -> Print_Info {
	current := false
	missing := true
	if view.assets != files.INVALID {
		if check_file {
			f := model.Frozen_Lane {
				wav_sha256 = c.wav_sha256,
				frames     = c.frames,
			}
			n := 44 + 4 * c.frames
			if r, err := files.open_leaf_reader(view.assets, audio.freeze_leaf(&f), n); err == "" {
				missing = r.size != n
				files.close_reader(&r)
			}
		}
		if check_source {
			source, why := model.print_source(p, c.track, c.preset)
			if why == "" && source.sha256 == c.source_sha256 {
				sha, err := audio.print_media(view.assets, p, &source, &view.media)
				current = err == "" && sha == c.media_sha256
			}
		}
	}
	state := "ready"
	if c.bypassed {state = "bypassed"} else if missing {state = "missing"} else if !current {state = "stale"}
	return {c.track, c.preset, state, c.frames, c.bypassed, current, missing}
}

@(private)
print_overview :: proc(root: string, p: ^model.Project) -> []Print_Info {
	if len(p.prints) == 0 {return nil}
	out := make([]Print_Info, len(p.prints))
	view := Print_Inspector {
		assets = files.subdir(root, "assets"),
	}
	defer files.close(view.assets)
	for &c, i in p.prints {out[i] = inspect_print(&view, p, &c)}
	return out
}

// Do not make unrelated changes contingent on repairing an old print.
// Re-enabling a bypassed effect or returning to its exact source must
// verify the restored audio before committing, including via history.
@(private)
validate_enabled_prints :: proc(root: files.Directory, before, after: ^model.Project) -> string {
	if len(after.prints) == 0 {return ""}
	dir := files.INVALID
	defer files.close(dir)
	media: audio.Media_Check
	for &c in after.prints {
		if c.bypassed {continue}
		i := model.print_index(before, c.track)
		if i >= 0 && before.prints[i] == c {
			old, why := model.print_source(before, c.track, c.preset)
			if why == "" && old.sha256 == c.source_sha256 {continue}
		}
		current, why := model.print_source(after, c.track, c.preset)
		if why != "" || current.sha256 != c.source_sha256 {continue}
		if dir == files.INVALID {
			dir = files.directory_child(root, "assets")
			if dir == files.INVALID {return "missing or symlinked channel print assets"}
			if _, problem := recording_budget(after, dir); problem != "" {return problem}
		}
		sha, issue := audio.print_media(dir, after, &current, &media)
		if issue != "" {return issue}
		if sha !=
		   c.media_sha256 {return fmt.aprintf("Channel print %s is stale. Source WAV changed.", c.track)}
		f := model.Frozen_Lane {
			wav_sha256 = c.wav_sha256,
			frames     = c.frames,
		}
		r, err := files.open_leaf_reader(dir, audio.freeze_leaf(&f), 44 + c.frames * 4)
		if err != "" {return "missing or inaccessible printed WAV"}
		problem := audio.verify_frozen_wave(&r, &f)
		files.close_reader(&r)
		if problem != "" {return problem}
	}
	return ""
}
