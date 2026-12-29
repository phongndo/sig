// Project templates are self-contained snapshots in a personal directory.
// Keep this API local: no implicit permissions through MCP or project files.
package api

import "../audio"
import "../files"
import "../model"
import "../session"
import "../store"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"

TEMPLATE_SUFFIX :: ".sigtemplate"

valid_template_name :: proc(name: string) -> bool {
	return(
		model.valid_name(name) &&
		name[0] != '.' &&
		name[len(name) - 1] != '.' &&
		strings.trim_space(name) == name &&
		!strings.contains_any(name, `/\:"<>|*?`) \
	)
}

// Create missing config directories one level at a time. Never follow a
// symlink in place of the config root, templates directory or named bundle.
@(private = "file")
template_folder :: proc(config: string, create: bool) -> (files.Directory, string) {
	if config == "" ||
	   strings.contains(config, "\x00") {return files.INVALID, "invalid settings directory"}
	path := files.clean_dir(config)
	missing: [64]string
	n := 0
	for {
		fd, why := files.open_dir(path)
		if why == "" {
			for n > 0 {
				n -= 1
				made := files.create_child(fd, missing[n])
				next := files.directory_child(fd, missing[n])
				files.close(fd)
				if next ==
				   files.INVALID {return files.INVALID, "cannot open templates directory" if made == "" else made}
				fd = next
			}
			defer files.close(fd)
			child := files.directory_child(fd, "templates")
			if child != files.INVALID {return child, ""}
			if !create {
				_, stat_err := os.lstat(fmt.aprintf("%s/templates", config), context.allocator)
				if stat_err == .Not_Exist {return files.INVALID, ""}
				return files.INVALID, "invalid or symlinked templates directory"
			}
			if err := files.create_child(fd, "templates"); err != "" {return files.INVALID, err}
			child = files.directory_child(fd, "templates")
			if child == files.INVALID {return files.INVALID, "cannot open templates directory"}
			return child, ""
		}
		if why != "directory missing" {return files.INVALID, why}
		if !create {return files.INVALID, ""}
		if n == len(missing) {return files.INVALID, "settings path too deep"}
		parent, leaf := os.split_path(path)
		if leaf == "" ||
		   leaf == "." ||
		   leaf == ".." {return files.INVALID, "invalid settings directory"}
		missing[n] = leaf
		n += 1
		path = parent if parent != "" else "."
	}
}

template_list :: proc(config: string) -> ([]string, string) {
	caller := context.allocator
	work: vm.Arena
	defer vm.arena_destroy(&work)
	context.allocator = vm.arena_allocator(&work)
	dir, why := template_folder(config, false)
	if why != "" {return nil, strings.clone(why, caller)}
	if dir == files.INVALID {return nil, ""}
	defer files.close(dir)
	path := fmt.aprintf("%s/templates", files.clean_dir(config))
	limit :: 1024
	entries, err := os.read_directory_by_path(path, limit + 1, context.allocator)
	if err != nil || !files.matches(dir, path) {return nil, "cannot list templates"}
	if len(entries) > limit {return nil, "too many entries in templates directory"}
	names := make([dynamic]string, 0, len(entries))
	for entry in entries {
		if entry.type != .Directory || !strings.has_suffix(entry.name, TEMPLATE_SUFFIX) {continue}
		name := strings.trim_suffix(entry.name, TEMPLATE_SUFFIX)
		if !valid_template_name(name) {continue}
		bundle := files.directory_child(dir, entry.name)
		if bundle == files.INVALID {continue}
		defer files.close(bundle)
		// The manifest is always published last. Never present an incomplete
		// copy as a template. Full validation happens when using the bundle.
		info, stat_err := os.lstat(
			fmt.aprintf("%s/%s/project.json", path, entry.name),
			context.allocator,
		)
		if stat_err == nil && info.type == .Regular && info.size > 0 && info.size <= 16 << 20 {
			append(&names, strings.clone(name, caller))
		}
	}
	slice.sort(names[:])
	return slice.clone(names[:], caller), ""
}

// Reset only the musical material. Tracks with incoming routes and no
// clips are dedicated returns. Leave those empty for bus processing.
@(private = "file")
template_setup :: proc(p: ^model.Project) {
	p.automation = nil
	p.freezes = nil
	p.blends = nil
	p.prints = nil
	if len(p.tracks) == 0 {
		p.tracks = make([]model.Track, 1)
		p.tracks[0] = {
			id   = "track-1",
			name = "Track 1",
		}
	}
	patterns := make([dynamic]model.Pattern, 0, len(p.tracks))
	clips := make([dynamic]model.Clip, 0, len(p.tracks))
	for track, i in p.tracks {
		incoming, played := false, false
		for r in p.routes {if r.destination == track.id {incoming = true; break}}
		for c in p.clips {if c.track == track.id {played = true; break}}
		if incoming && !played {continue}
		id := fmt.aprintf("pattern-%d", i + 1)
		append(
			&patterns,
			model.Pattern {
				id = id,
				name = track.name,
				length = model.bar_number(model.meter_map(p), SKETCH_BARS + 1).start,
			},
		)
		append(
			&clips,
			model.Clip{id = fmt.aprintf("clip-%d", i + 1), track = track.id, pattern = id},
		)
	}
	p.patterns = patterns[:]
	p.clips = clips[:]
	p.audio_clips = nil
}

// One open source descriptor anchors manifest and asset reads. No traversal
// of arbitrary files in a project, plug-in loading or shared file links.
@(private = "file")
template_copy :: proc(
	src, parent: files.Directory,
	leaf, title: string,
	p: model.Project,
) -> string {
	state := session.create(title)
	state.project = p
	state.project.name = title
	if err := session.validate(&state); err != "" {return err}
	assets := files.INVALID
	if has_wav(p.samples) || len(p.plugin_presets) > 0 || len(p.freezes) > 0 || len(p.prints) > 0 {
		assets = files.directory_child(src, "assets")
		if assets == files.INVALID {return "missing or symlinked source assets"}
	}
	defer files.close(assets)
	if err := files.create_child(parent, leaf); err != "" {return err}
	complete := false
	defer if !complete {files.remove_empty_child(parent, leaf)}
	dst := files.directory_child(parent, leaf)
	if dst == files.INVALID {return "cannot open new bundle"}
	defer files.close(dst)
	if err := files.create_child(dst, "assets"); err != "" {return err}
	defer if !complete {files.remove_empty_child(dst, "assets")}
	if err := files.create_child(dst, "renders"); err != "" {return err}
	defer if !complete {files.remove_empty_child(dst, "renders")}
	output := files.directory_child(dst, "assets")
	if output == files.INVALID {return "cannot open new assets directory"}
	defer files.close(output)
	copied := make(
		map[string]bool,
		len(p.samples) + len(p.plugin_presets) + len(p.freezes) + len(p.prints),
	)
	remaining := audio.MAX_PROJECT_WAVE
	defer if !complete {
		for filename in copied {files.remove_leaf(output, filename)}
	}
	for sample in p.samples {
		if sample.kind != "" {continue}
		filename := fmt.aprintf("%s.wav", sample.id)
		r, err := files.open_leaf_reader(assets, filename, remaining)
		if err != "" {return err}
		defer files.close_reader(&r)
		pcm, wav_err := audio.copy_project_wave(&r, output, filename, remaining)
		if wav_err != "" {return wav_err}
		copied[filename] = true
		if sample.loop_end > pcm.frames {return "sample loop exceeds frame count"}
		for a in p.audio_clips {
			if a.sample == sample.id && (a.rate != pcm.rate || a.frames != pcm.frames) {
				return "recording rate or frame count changed"
			}
		}
		remaining -= audio.wave_charge(&r, pcm)
	}
	// Preserve every referenced print, including stale or bypassed lanes.
	// The model guarantees equal frame counts for a shared digest.
	for i in 0 ..< len(p.freezes) + len(p.prints) {
		f: model.Frozen_Lane
		if i < len(p.freezes) {
			f = p.freezes[i]
		} else {
			c := &p.prints[i - len(p.freezes)]
			f.wav_sha256, f.frames = c.wav_sha256, c.frames
		}
		filename := audio.freeze_leaf(&f)
		if filename in copied {continue}
		size := 44 + f.frames * 4
		r, err := files.open_leaf_reader(assets, filename, min(size, remaining))
		if err != "" {return err}
		defer files.close_reader(&r)
		if r.size != size {return "invalid frozen WAV length"}
		stamp, ok := files.reader_stamp(&r)
		if !ok {return "cannot inspect frozen WAV"}
		pcm, why := audio.copy_project_wave(&r, output, filename, remaining, &stamp)
		if why != "" {return why}
		copied[filename] = true
		// Check the bytes we actually copied before publishing the manifest.
		dst_wave, read_err := files.open_leaf_reader(output, filename, size)
		if read_err != "" {return read_err}
		defer files.close_reader(&dst_wave)
		if problem := audio.verify_frozen_wave(&dst_wave, &f); problem != "" {return problem}
		remaining -= audio.wave_charge(&r, pcm)
	}
	for preset in p.plugin_presets {
		filename := preset_leaf(preset)
		if filename in copied {continue}
		if why := copy_preset(assets, output, preset); why != "" {return why}
		copied[filename] = true
	}
	if err := store.save("", &state, true, dst); err != "" {return err}
	complete = true
	files.sync_dir(parent)
	return ""
}

template_save :: proc(
	config, source, name: string,
	include_notes := true,
	expected_revision := -1,
	source_revision: ^int = nil,
) -> (
	err: string,
) {
	if !valid_template_name(name) {return "invalid template name"}
	if expected_revision < -1 {return "invalid expected revision"}
	caller := context.allocator
	work: vm.Arena
	defer vm.arena_destroy(&work)
	context.allocator = vm.arena_allocator(&work)
	src, why := files.acquire(source)
	if why != "" {return strings.clone(why, caller)}
	defer files.close(src)
	state, load_err := store.load("", src)
	if load_err != "" {return strings.clone(load_err, caller)}
	if source_revision != nil {source_revision^ = state.revision}
	if expected_revision >= 0 && expected_revision != state.revision {
		return fmt.aprintf(
			"expected revision %d, found %d",
			expected_revision,
			state.revision,
			allocator = caller,
		)
	}
	if !include_notes {template_setup(&state.project)}
	parent, open_err := template_folder(config, true)
	if open_err != "" {return strings.clone(open_err, caller)}
	defer files.close(parent)
	return strings.clone(
		template_copy(
			src,
			parent,
			fmt.aprintf("%s%s", name, TEMPLATE_SUFFIX),
			name,
			state.project,
		),
		caller,
	)
}

@(private = "file")
template_source :: proc(config, name: string) -> (files.Directory, string) {
	if !valid_template_name(name) {return files.INVALID, "invalid template name"}
	root, why := template_folder(config, false)
	if why != "" {return files.INVALID, why}
	defer files.close(root)
	src := files.directory_child(root, fmt.aprintf("%s%s", name, TEMPLATE_SUFFIX))
	if src == files.INVALID {return files.INVALID, "missing or symlinked template"}
	return src, ""
}

Template_Info :: struct {
	name,
	path,
	error:                                                                                   string,
	tempo_milli,
	tempo_changes,
	meter_changes,
	tracks,
	patterns,
	clips,
	notes,
	samples,
	routes,
	effects: int,
	plugin_presets,
	freezes,
	prints:                                                                     int,
	meter:                                                                                               model.Meter,
}

// Each catalog item has its own temporary arena. A broken template is
// reported alongside its name and doesn't hide the other templates.
template_info :: proc(config, name: string) -> (info: Template_Info) {
	info.name = name
	if !valid_template_name(name) {info.error = "invalid template name"; return}
	info.path = fmt.aprintf("%s/templates/%s%s", config, name, TEMPLATE_SUFFIX)
	caller := context.allocator
	work: vm.Arena
	defer vm.arena_destroy(&work)
	context.allocator = vm.arena_allocator(&work)
	src, why := template_source(config, name)
	if why != "" {info.error = strings.clone(why, caller); return}
	defer files.close(src)
	state, load_err := store.load("", src)
	if load_err != "" {info.error = strings.clone(load_err, caller); return}
	p := &state.project
	info.tempo_milli = p.tempo_milli
	info.tempo_changes = len(p.tempo_points)
	info.meter_changes = len(p.meter_points)
	info.meter = model.resolved_meter(p.meter)
	info.tracks, info.patterns, info.clips = len(p.tracks), len(p.patterns), len(p.clips)
	info.samples, info.routes, info.effects = len(p.samples), len(p.routes), len(p.effects)
	info.plugin_presets = len(p.plugin_presets)
	info.freezes = len(p.freezes)
	info.prints = len(p.prints)
	for pattern in p.patterns {info.notes += len(pattern.notes)}
	return
}

template_new :: proc(config, name, destination: string) -> (err: string) {
	if !valid_template_name(name) {return "invalid template name"}
	dir, leaf := os.split_path(destination)
	title := strings.trim_suffix(leaf, ".sigproj")
	if title == leaf ||
	   !model.valid_name(title) {return "choose a project name ending in .sigproj"}
	caller := context.allocator
	work: vm.Arena
	defer vm.arena_destroy(&work)
	context.allocator = vm.arena_allocator(&work)
	src, why := template_source(config, name)
	if why != "" {return strings.clone(why, caller)}
	defer files.close(src)
	state, load_err := store.load("", src)
	if load_err != "" {return strings.clone(load_err, caller)}
	parent, open_err := files.open_dir(dir if dir != "" else ".")
	if open_err != "" {return strings.clone(open_err, caller)}
	defer files.close(parent)
	return strings.clone(template_copy(src, parent, leaf, title, state.project), caller)
}
