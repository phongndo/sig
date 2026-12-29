package api

import "../files"
import "../midi"
import "../model"
import "../session"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

@(private)
read_midi :: proc(options: json.Object, origin: string, grants: Grants) -> (midi.Song, string) {
	path, _ := options["path"].(string)
	data: []byte
	err: string
	if origin == "mcp" {
		data, err = files.read_child(grants.midi_dir, path, midi.IMPORT_MAX_BYTES)
	} else {
		data, err = files.read(path, midi.IMPORT_MAX_BYTES)
	}
	if err != "" {return {}, err}
	return midi.decode(data)
}

// Convert a score to the same typed transaction as hand-entered notes.
// All tracks have a common start and duration, including leading rest.
@(private)
arrange_midi :: proc(
	s: ^session.State,
	song: midi.Song,
	options: json.Object,
) -> (
	[]session.Command,
	string,
) {
	if song.total_notes == 0 {return nil, "MIDI file has no notes"}
	sample, _ := options["sample"].(string)
	p := &s.project
	if model.index(p.samples, sample) <
	   0 {return nil, "select a project sample for the imported notes"}
	adopt_tempo, _ := options["adopt_tempo"].(bool)
	adopt_meter, _ := options["adopt_meter"].(bool)
	size := int(adopt_tempo) + int(adopt_meter) + 3 * len(song.tracks) + song.total_notes
	if size >
	   session.MAX_COMMANDS {return nil, "MIDI file exceeds 4096 commands including tracks and clips"}
	at := number(options, "tick", 0)
	end := song.end_tick
	for track in song.tracks {
		for n in track.notes {end = max(end, n.tick + max(1, n.duration))}
	}
	// Preserve PPQ positions and the source's trailing rest. Pattern_Create
	// uses the effective project meter at its position in the batch.
	bar := model.bar_ticks(song.meter if adopt_meter else p.meter)
	if bar <= 0 {return nil, "invalid time signature"}
	bars := (end + bar - 1) / bar
	if at > model.MAX_TICK - bars * bar {return nil, "imported MIDI exceeds project timeline"}
	commands := make([dynamic]session.Command, 0, size)
	if adopt_tempo {append(&commands, session.Tempo{song.tempo_milli})}
	if adopt_meter {append(&commands, session.Meter{song.meter.numerator, song.meter.denominator})}
	seq := 0
	for lane in song.tracks {
		id: string
		for {
			seq += 1
			id = fmt.aprintf("midi-%d-%d", s.revision + 1, seq)
			if model.index(p.tracks, id) < 0 &&
			   model.index(p.patterns, id) < 0 &&
			   model.index(p.clips, id) < 0 {break}
		}
		name := lane.name
		if !model.valid_name(
			name,
		) {name = fmt.aprintf("MIDI %d · Ch %d", lane.source_track + 1, lane.channel + 1)}
		append(
			&commands,
			session.Track_Create{id, name},
			session.Pattern_Create{id, name, bars},
			session.Clip_Insert{id, id, id, at, nil},
		)
		for note, i in lane.notes {
			append(
				&commands,
				session.Note_Insert {
					pattern = id,
					id = fmt.aprintf("m%d", i),
					sample = sample,
					tick = note.tick,
					key = note.key,
					velocity = note.velocity,
					duration = max(1, note.duration),
				},
			)
		}
	}
	return commands[:], ""
}

@(private)
write_midi :: proc(
	p: ^model.Project,
	revision: int,
	root: string,
	options: json.Object,
	origin: string,
) -> (
	[]byte,
	bool,
) {
	output, _ := options["output"].(string)
	dir := files.INVALID
	defer files.close(dir)
	if output == "" {return failure("invalid", "expected a .mid output", revision)}
	if origin == "mcp" || origin == "desktop" {
		dir = files.subdir(root, "renders")
		if !strings.has_suffix(output, ".mid") ||
		   !model.valid_id(strings.trim_suffix(output, ".mid")) ||
		   dir < 0 {
			return failure("denied", "expected a file ID plus .mid inside renders", revision)
		}
	}
	if len(p.audio_clips) > 0 {
		return failure("invalid", "MIDI cannot represent edited audio clips", revision)
	}
	bytes, overlaps, err := midi.encode(p, number(options, "one_shot_ticks", model.PPQ / 4))
	if err != "" {return failure("invalid", err, revision)}
	if dir >= 0 {
		if why := files.publish_leaf(dir, output, bytes);
		   why != "" {return failure("io", why, revision)}
		output = fmt.aprintf("renders/%s", output)
	} else if why := files.publish(output, bytes); why != "" {return failure("io", why, revision)}
	return reply(struct {
		ok:                   bool,
		revision:             int,
		output:               string,
		bytes, overlaps, ppq: int,
	}{true, revision, output, len(bytes), overlaps, midi.PPQ})
}
