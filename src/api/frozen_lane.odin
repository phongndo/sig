package api

import "../audio"
import "../files"
import "../model"
import "../session"
import "core:encoding/json"

LANE_RATE :: model.FREEZE_RATE
LANE_MAX_FRAMES :: model.MAX_FREEZE_FRAMES

// Check before running third-party code, then run the same check while
// holding the writer lock after an arbitrarily long print.
lane_source :: proc(p: ^model.Project, track, sample, preset: string) -> (string, string) {
	i := model.index(p.samples, sample)
	if i < 0 || preset == "" || p.samples[i].preset != preset {
		return "", "freeze requires the preset linked to this MIDI sound"
	}
	if len(p.freezes) >= model.MAX_FREEZES && model.freeze_index(p, track, sample) < 0 {
		return "", "too many frozen lanes"
	}
	return model.freeze_hash(p, track, sample)
}

// The caller holds the project lock and has compared manifest bytes as
// well as revision. Only the host can supply a stamp for the completed
// pre-fader print. No project or wire field names an executable.
@(private)
import_print :: proc(
	channel: ^model.Channel_Print,
	s: ^session.State,
	b: session.Batch,
	obj: json.Object,
	assets: files.Directory,
	grants: Grants,
) -> (
	model.Frozen_Lane,
	string,
	string,
) {
	f: model.Frozen_Lane
	f.track, _ = obj["track"].(string)
	f.sample, _ = obj["sample"].(string)
	preset, _ := obj["preset"].(string)
	why: string
	if channel == nil {
		f.source_sha256, why = lane_source(&s.project, f.track, f.sample, preset)
	} else {
		channel^, why = prepare_channel(assets, &s.project, f.track, preset)
		expected, _ := obj["media_sha256"].(string)
		if why == "" && expected != channel.media_sha256 {
			return {}, "", PRINT_CHANGED
		}
	}
	if why != "" {return {}, "", why}

	// The CLI borrows its private staging handle. The desktop worker
	// publishes a stem first and pins that exact file across handoff.
	path, _ := obj["path"].(string)
	r := grants.staged_lane
	file: files.Reader
	if r == nil {
		if path == "" {return {}, "", "missing plug-in print"}
		file, why = files.open_reader(path, 44 + LANE_MAX_FRAMES * 4)
		if why != "" {return {}, "", why}
		r = &file
	} else if path != "" {return {}, "", "expected a single plug-in print"}
	defer if grants.staged_lane == nil {files.close_reader(&file)}
	if actual, valid := files.reader_stamp(r); !valid || actual != grants.take_stamp^ {
		if channel == nil {return {}, "", "instrument print changed before freeze"}
		return {}, "", "plug-in print changed before commit"
	}
	f.frames = (r.size - 44) / 4
	f.wav_sha256, why = audio.frozen_wave_digest(r, f.frames)
	if why != "" {return {}, "", why}
	if actual, valid := files.reader_stamp(r); !valid || actual != grants.take_stamp^ {
		if channel == nil {return {}, "", "instrument print changed during freeze"}
		return {}, "", "plug-in print changed during commit"
	}
	work := b
	if channel == nil {
		work.commands = []session.Command{session.Lane_Freeze{f}}
	} else {
		channel.frames, channel.wav_sha256 = f.frames, f.wav_sha256
		work.commands = []session.Command{session.Track_Print{channel^}}
	}
	if issue := session.apply(s, work); issue != "" {return {}, "", issue}
	// The replacement has displaced the previous print in this private
	// draft. Include the new PCM once in the total working set.
	if _, issue := recording_budget(&s.project, assets); issue != "" {return {}, "", issue}
	leaf := audio.freeze_leaf(&f)
	created := ""
	dst, err := files.open_leaf_reader(assets, leaf, r.size)
	if err != "" {
		if _, failure := audio.copy_project_wave(
			r,
			assets,
			leaf,
			audio.MAX_WAVE_BYTES,
			grants.take_stamp,
		); failure != "" {
			return {}, "", failure
		}
		created = leaf
		dst, err = files.open_leaf_reader(assets, leaf, r.size)
	}
	// Verify even previously published assets, including those only
	// reachable via redo. Never overwrite a corrupt file by name.
	if err == "" {
		err = audio.verify_frozen_wave(&dst, &f)
		files.close_reader(&dst)
	}
	if err != "" {
		if created != "" {files.remove_leaf(assets, created)}
		return {}, "", err
	}
	return f, created, ""
}

@(private)
freeze_state :: proc(p: ^model.Project, f: ^model.Frozen_Lane, current: bool) -> string {
	if f.bypassed {return "bypassed"}
	if current {return "ready"}
	if model.freeze_presence(p, f) == .Muted {return "muted"}
	return "stale"
}

Freeze_Info :: struct {
	track, sample, state:       string,
	frames:                     int,
	bypassed, current, missing: bool,
}

// Inspect sizes and links only. Playback verifies the complete WAV digest.
@(private)
freeze_overview :: proc(root: string, p: ^model.Project) -> []Freeze_Info {
	if len(p.freezes) == 0 {return nil}
	out := make([]Freeze_Info, len(p.freezes))
	dir, _ := files.open_dir(root)
	defer files.close(dir)
	assets := files.INVALID
	if dir != files.INVALID {assets = files.directory_child(dir, "assets")}
	defer files.close(assets)
	for &f, i in p.freezes {
		current := model.freeze_current(p, &f)
		n := 44 + f.frames * 4
		missing := true
		if assets != files.INVALID {
			if r, why := files.open_leaf_reader(assets, audio.freeze_leaf(&f), n); why == "" {
				missing = r.size != n
				files.close_reader(&r)
			}
		}
		out[i] = {
			f.track,
			f.sample,
			freeze_state(p, &f, current),
			f.frames,
			f.bypassed,
			current,
			missing,
		}
	}
	return out
}

// An edit can also bring a print back by unmuting its placements or
// restoring the original notes. Check the final draft, allowing repairs
// and unrelated edits when some other lane's file is offline.
@(private)
validate_enabled_lanes :: proc(root: files.Directory, before, after: ^model.Project) -> string {
	dir := files.INVALID
	defer files.close(dir)
	for &f in after.freezes {
		if f.bypassed {continue}
		i := model.freeze_index(before, f.track, f.sample)
		if i < 0 {continue}
		old := &before.freezes[i]
		if !old.bypassed && model.freeze_current(before, old) {continue}
		if !model.freeze_current(after, &f) {continue}
		if dir == files.INVALID {
			dir = files.directory_child(root, "assets")
			if dir == files.INVALID {return "missing or symlinked freeze assets"}
			if _, why := recording_budget(after, dir); why != "" {return why}
		}
		reader, err := files.open_leaf_reader(dir, audio.freeze_leaf(&f), 44 + f.frames * 4)
		if err != "" {return "missing or inaccessible frozen WAV"}
		why := audio.verify_frozen_wave(&reader, &f)
		files.close_reader(&reader)
		if why != "" {return why}
	}
	return ""
}
