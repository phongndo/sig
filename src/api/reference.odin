// Explicit local creation only. The original path is never a playback dependency.
package api

import "../audio"
import "../files"
import "../model"
import "../recording"
import "../session"
import "../store"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

Reference_Info :: struct {
	ok:                                                      bool,
	path:                                                    string,
	revision, tempo_milli, rate, frames, bits, length_ticks: int,
}

// Publish the validated manifest last. Every created name is exclusive and all
// writes and rollback below the destination use pinned directory descriptors.
reference :: proc(
	source, destination: string,
	tempo_milli: int,
	info: ^Reference_Info = nil,
	origin := "cli",
	linear := false,
) -> string {
	if origin != "cli" && origin != "desktop" {return "local operation only"}
	parent, leaf, valid := audio.split_stem_dir(destination)
	if !valid || !strings.has_suffix(destination, ".sigproj") || !utf8.valid_string(destination) {
		return "destination must end with .sigproj"
	}
	name := strings.trim_suffix(leaf, ".sigproj")
	if !model.valid_name(name) {return "invalid project name"}
	if tempo_milli < 20_000 || tempo_milli > 400_000 {return "expected 20 to 400 BPM"}
	if source == "" || !utf8.valid_string(source) {return "expected a local WAV, MP3 or FLAC file"}
	r, open_err := files.open_reader(source, audio.MAX_WAVE_BYTES)
	if open_err != "" {return open_err}
	defer files.close_reader(&r)
	pcm, encoded, err := inspect_recording(&r, source, audio.MAX_PROJECT_WAVE)
	if err != "" {return err}
	// Never round a fractional final tick up into trailing silence. A zero
	// duration one-shot continues to the exact source end without a gate taper.
	ticks := model.tick_at_frame(pcm.frames, tempo_milli, pcm.rate)
	if ticks < 1 {return "reference is shorter than one tick"}
	_, label := os.split_path(source)
	if !model.valid_name(label) {label = name}
	ID :: "reference"
	ASSET :: "reference.wav"
	ops := [?]session.Command {
		session.Tempo{tempo_milli},
		session.Import{ID, label},
		session.Track_Create{ID, name},
		session.Pattern_Create{ID, name, 1},
		session.Pattern_Resize{ID, ticks},
		session.Note_Insert{pattern = ID, id = ID, sample = ID, key = 60, velocity = 127},
		session.Clip_Insert{ID, ID, ID, 0, nil},
		session.Clip_Trim{ID, 0, pcm.frames},
	}
	// Explicitly identify a whole recording, including before its first
	// trim. Older sampler references remain ordinary one-shot notes.
	edits := ops[:len(ops) - 1]
	cache: Recording_Cache
	if linear {
		cache.sources[ID] = pcm
		edits = ops[:]
	}
	s := session.create(name)
	if why := session.apply(&s, {commands = edits, origin = origin}, {recording_info, &cache});
	   why != "" {return why}
	s.undo, s.redo = nil, nil
	dir, why := files.open_dir(parent)
	if why != "" {return why}
	defer files.close(dir)
	if why = files.create_child(dir, leaf); why != "" {return why}
	complete := false
	defer if !complete {files.remove_empty_child(dir, leaf)}
	root := files.directory_child(dir, leaf)
	if root == files.INVALID {return "cannot open new project"}
	defer files.close(root)
	if why = files.create_child(root, "assets"); why != "" {return why}
	defer if !complete {files.remove_empty_child(root, "assets")}
	if why = files.create_child(root, "renders"); why != "" {return why}
	defer if !complete {files.remove_empty_child(root, "renders")}
	assets := files.directory_child(root, "assets")
	if assets == files.INVALID {return "cannot open new assets directory"}
	defer files.close(assets)
	if err = publish_recording(&r, pcm, encoded, assets, ASSET, audio.MAX_PROJECT_WAVE);
	   err != "" {return err}
	defer if !complete {files.remove_leaf(assets, ASSET)}
	if !files.matches(root, destination) {return "project directory changed during import"}
	if why = store.save(destination, &s, true, root); why != "" {return why}
	complete = true
	files.sync_dir(dir)
	if info != nil {
		info^ = {
			true,
			destination,
			s.revision,
			tempo_milli,
			pcm.rate,
			pcm.frames,
			pcm.width * 8,
			ticks,
		}
	}
	return ""
}


// Inspect and publish through the same open reader for both project
// creation and adding a new track. Only the resulting WAV is needed later.
@(private)
inspect_recording :: proc(
	r: ^files.Reader,
	source: string,
	budget: int,
) -> (
	pcm: audio.PCM,
	encoded: recording.Info,
	err: string,
) {
	kind := recording.format(source)
	if kind == .Wave {
		pcm, _, err = audio.project_wave(r, budget)
	} else {
		encoded, err = recording.inspect(r, kind, min(budget, audio.MAX_WAVE_BYTES))
		pcm = {
			rate     = encoded.rate,
			channels = 2,
			frames   = encoded.frames,
			width    = encoded.width,
		}
	}
	if err == "" && pcm.frames > pcm.rate * 600 {err = "recording exceeds 10 minutes"}
	return
}

@(private)
publish_recording :: proc(
	r: ^files.Reader,
	pcm: audio.PCM,
	encoded: recording.Info,
	dir: files.Directory,
	leaf: string,
	budget: int,
	expected: ^files.Reader_Stamp = nil,
) -> string {
	copied: audio.PCM
	err: string
	if encoded.kind == .Wave {
		copied, err = audio.copy_project_wave(r, dir, leaf, budget, expected)
	} else {
		if expected != nil {return "expected a recorded WAV"}
		err = recording.publish(r, encoded, dir, leaf)
	}
	if err != "" {return err}
	complete := false
	defer if !complete {files.remove_leaf(dir, leaf)}
	if encoded.kind != .Wave {
		asset, read_err := files.open_leaf_reader(dir, leaf, budget)
		if read_err != "" {return read_err}
		defer files.close_reader(&asset)
		copied, _, err = audio.project_wave(&asset, budget)
		if err != "" {return err}
	}
	if copied.rate != pcm.rate ||
	   copied.channels != pcm.channels ||
	   copied.width != pcm.width ||
	   copied.frames != pcm.frames {
		return "source audio changed during import"
	}
	complete = true
	return ""
}
