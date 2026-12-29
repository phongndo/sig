// Create a fresh reusable kit project from an existing bundle: keep tempo,
// track setup (unmuted/unsoloed), and validated sample copies, with a blank
// two-bar pattern and clip per track and no prior music or history.
package api

import "../audio"
import "../files"
import "../model"
import "../session"
import "../store"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"

SKETCH_AUDIO_LIMIT :: 128 << 20
SKETCH_BARS :: 2

@(private)
has_wav :: proc(samples: []model.Sample) -> bool {
	for sample in samples {if sample.kind == "" {return true}}
	return false
}

@(private = "file")
copy_wav :: proc(
	media: ^vm.Arena,
	src_assets, filename, dst_path: string,
	remaining: int,
) -> (
	int,
	string,
) {
	vm.arena_free_all(media)
	context.allocator = vm.arena_allocator(media)
	data, err := files.read_child(src_assets, filename, audio.MAX_FILE_BYTES)
	if err != "" {return 0, err}
	if err = audio.validate(data); err != "" {return 0, err}
	if len(data) > remaining {return 0, "copied audio exceeds 128 MiB"}
	if err = files.publish(dst_path, data); err != "" {return 0, err}
	return len(data), ""
}

sketch :: proc(
	source, destination, name, origin: string,
	expected_revision := -1,
) -> (
	err: string,
) {
	if origin == "mcp" {return "local operation only"}
	if !session.metadata_ok(origin, "") {return "invalid origin"}
	if !model.valid_name(name) {return "invalid project name"}
	if source == "" || strings.contains(source, "\x00") {return "invalid source project path"}
	_, base := os.split_path(destination)
	if destination == "" ||
	   strings.contains(destination, "\x00") ||
	   !strings.has_suffix(destination, ".sigproj") ||
	   base == ".sigproj" {
		return "destination must end with .sigproj"
	}

	caller := context.allocator
	work, media: vm.Arena
	defer vm.arena_destroy(&work)
	defer vm.arena_destroy(&media)
	context.allocator = vm.arena_allocator(&work)

	// Copy dynamic errors before returning. A deferred reassignment of the
	// named result cannot change an already evaluated return expression.
	project, rev, snap_err := snapshot(source)
	if snap_err != "" {return strings.clone(snap_err, caller)}
	if expected_revision >= 0 && rev != expected_revision {
		return fmt.aprintf(
			"expected revision %d, found %d",
			expected_revision,
			rev,
			allocator = caller,
		)
	}

	src_assets := fmt.aprintf("%s/assets", source)
	if has_wav(project.samples) && !files.real_dir(src_assets) {
		return "missing or symlinked source assets directory"
	}

	fallback := [1]model.Track{{id = "track-1", name = "Track 1"}}
	tracks := project.tracks if len(project.tracks) > 0 else fallback[:]

	edits := make([dynamic]session.Command, 0, 2 + len(project.samples) + 4 * len(tracks))
	meter := model.resolved_meter(project.meter)
	append(
		&edits,
		session.Tempo{project.tempo_milli},
		session.Meter{meter.numerator, meter.denominator},
	)
	for sample in project.samples {
		if sample.kind != "" {
			append(&edits, session.Sound_Create{sample.id, sample.name, sample.kind})
			continue
		}
		append(&edits, session.Import{sample.id, sample.name})
		if sample.loop_end >
		   0 {append(&edits, session.Sample_Loop{sample.id, sample.loop_start, sample.loop_end})}
	}
	for track, i in tracks {
		pat_id := fmt.aprintf("pattern-%d", i + 1)
		pat_name := fmt.aprintf("Pattern %d", i + 1)
		clip_id := fmt.aprintf("clip-%d", i + 1)
		append(
			&edits,
			session.Track_Create{track.id, track.name},
			session.Mixer_Set{track.id, track.gain_db, track.pan},
			session.Pattern_Create{pat_id, pat_name, SKETCH_BARS},
			session.Clip_Insert{clip_id, track.id, pat_id, 0, nil},
		)
		if track.midi_channel != 0 {
			append(&edits, session.Track_MIDI_Channel{track.id, track.midi_channel})
		}
		if track.output_gain_db !=
		   0 {append(&edits, session.Mixer_Output_Gain{track.id, track.output_gain_db})}
	}

	s := session.create(name)
	if why := session.apply(&s, {commands = edits[:], origin = origin}); why != "" {
		return strings.clone(why, caller)
	}
	s.undo = nil
	s.redo = nil

	if os.mkdir(destination) != nil {
		return "cannot create project (destination exists or parent is missing)"
	}
	dst_assets := fmt.aprintf("%s/assets", destination)
	dst_renders := fmt.aprintf("%s/renders", destination)
	created := make([dynamic]string, 0, len(project.samples))
	created_assets, created_renders, ok: bool
	defer if !ok {
		for file in created {os.remove(file)}
		if created_assets {os.remove(dst_assets)}
		if created_renders {os.remove(dst_renders)}
		os.remove(destination)
	}
	if os.mkdir(dst_assets) != nil {return "cannot create project folders"}
	created_assets = true
	if os.mkdir(dst_renders) != nil {return "cannot create project folders"}
	created_renders = true

	copied := 0
	for sample in project.samples {
		if sample.kind != "" {continue}
		filename := fmt.aprintf("%s.wav", sample.id)
		dst_path := fmt.aprintf("%s/%s", dst_assets, filename)
		n, copy_err := copy_wav(
			&media,
			src_assets,
			filename,
			dst_path,
			SKETCH_AUDIO_LIMIT - copied,
		)
		if copy_err != "" {return strings.clone(copy_err, caller)}
		append(&created, dst_path)
		copied += n
	}

	if save_err := store.save(destination, &s, true); save_err != "" {
		return strings.clone(save_err, caller)
	}
	ok = true
	return ""
}
