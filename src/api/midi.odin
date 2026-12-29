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
	if ("sample" in options) == ("instrument" in options) {
		return {}, "choose one existing sample or a new instrument"
	}
	if kind, ok := options["instrument"].(string); ok && !model.valid_sound(kind) {
		return {}, "expected instrument keys-v1 or midi"
	}
	path, _ := options["path"].(string)
	data: []byte
	err: string
	if origin == "mcp" {
		data, err = files.read_child(grants.midi_dir, path, midi.IMPORT_MAX_BYTES)
	} else {
		data, err = files.read(path, midi.IMPORT_MAX_BYTES)
	}
	if err != "" {return {}, err}
	expression, _ := options["expression"].(bool)
	return midi.decode(data, expression)
}

// Allocate one sound for the whole file, even when the decoder separates
// channels into multiple tracks. Revision and current IDs fix dry-run results.
@(private)
midi_sound :: proc(s: ^session.State, kind: string) -> session.Sound_Create {
	name, stem := "Keys", "keys"
	if kind == model.SOUND_MIDI {name, stem = "MIDI only", "midi"}
	for n in 1 ..= len(s.project.samples) + 1 {
		id := fmt.aprintf("%s-%d", stem, s.revision + n)
		if model.index(s.project.samples, id) < 0 {return {id, name, kind}}
	}
	unreachable()
}

@(private)
Expression_Schema :: struct {
	max_events: int,
	phases:     [3]string,
	max_value:  struct {
		sustain, mod, pressure, bend: int,
	},
}

@(private)
expression_schema :: proc() -> Expression_Schema {
	return {model.MAX_EXPRESSION_EVENTS, {"before", "attack", "after"}, {127, 127, 127, 16383}}
}

@(private)
MIDI_Part :: struct {
	expression_events:                  Maybe(int) `json:",omitempty"`,
	source_track, channel, notes:       int,
	export_channel:                     int,
	channel_mismatch:                   bool,
	name, track, pattern, clip, sample: string,
}

@(private)
MIDI_Import :: struct {
	ok:                                        bool,
	revision, commands:                        int,
	dry_run:                                   bool,
	request_id, origin:                        string,
	tracks, notes, source_tempo_milli:         int,
	source_tempo_changes:                      int,
	source_meter_changes:                      int,
	source_meter:                              model.Meter,
	sample:                                    string `json:",omitempty"`,
	source_ppq, source_end_tick, source_parts: int,
	parts:                                     []MIDI_Part,
	expression_events:                         Maybe(int) `json:",omitempty"`,
}

// Convert a score to the same typed transaction as hand-entered notes.
// All tracks have a common start and duration, including leading rest.
@(private)
arrange_midi :: proc(
	s: ^session.State,
	song: midi.Song,
	options: json.Object,
) -> (
	edits: []session.Command,
	imported: []session.Note_Insert,
	receipt: MIDI_Import,
	why: string,
) {
	if song.total_notes == 0 {return nil, nil, {}, "MIDI file has no notes"}
	sample, _ := options["sample"].(string)
	p := &s.project
	kind, provision := options["instrument"].(string)
	if !provision && model.index(p.samples, sample) < 0 {
		return nil, nil, {}, "select a project sample for the imported notes"
	}
	// One-based positions count all source chunks, even empty tracks
	// and the conductor. Filter only after validating the whole file.
	source := number(options, "source_track", -1)
	channel := number(options, "channel", -1)
	if source == 0 ||
	   source > midi.IMPORT_MAX_TRACKS {return nil, nil, {}, "source_track must be 1..129"}
	if channel == 0 || channel > 16 {return nil, nil, {}, "channel must be 1..16"}
	target, reuse := options["track"].(string)
	target_index := model.index(p.tracks, target)
	if reuse && target_index < 0 {return nil, nil, {}, "unknown destination track"}
	lanes := make([dynamic]midi.Track, 0, len(song.tracks))
	total, events, streams := 0, 0, 0
	for lane in song.tracks {
		if source > 0 && source != lane.source_track + 1 {continue}
		if channel > 0 && channel != lane.channel + 1 {continue}
		append(&lanes, lane)
		total += len(lane.notes)
		events += len(lane.expression)
		if len(lane.expression) > 0 {streams += 1}
	}
	if len(lanes) == 0 {return nil, nil, {}, "no notes match that MIDI track and channel"}
	if reuse && len(lanes) != 1 {
		return nil, nil, {}, "select one source track and channel for an existing track"
	}
	muted, _ := options["muted"].(bool)
	adopt_tempo, _ := options["adopt_tempo"].(bool)
	adopt_meter, _ := options["adopt_meter"].(bool)
	size := int(provision) + int(adopt_tempo) + int(adopt_meter) + 4 * len(lanes) - 2 * int(reuse)
	remaining := model.MAX_NOTES
	for pattern in p.patterns {remaining -= len(pattern.notes)}
	if total > remaining {return nil, nil, {}, "too many notes"}
	at := number(options, "tick", 0)
	if adopt_tempo && at != 0 && len(song.tempo_points) != 0 {
		return nil,
			nil,
			{},
			"Adopting a MIDI tempo map requires tick 0. Keep project tempo to import at an offset."
	}
	if adopt_meter && at != 0 && len(song.meter_points) != 0 {
		return nil,
			nil,
			{},
			"Adopting a MIDI meter map requires tick 0. Keep project meter to import at an offset."
	}
	end := song.end_tick
	for track in song.tracks {
		for n in track.notes {end = max(end, n.tick + max(1, n.duration))}
	}
	// Pad through the bar containing the last occupied tick, including
	// trailing rests. A change at the exact end does not add another bar.
	meters := model.meter_map(p)
	if adopt_meter {meters = {song.meter, song.meter_points}}
	bar := model.bar_ticks(meters.base)
	if bar <= 0 {return nil, nil, {}, "invalid time signature"}
	if at > model.MAX_TICK - end {return nil, nil, {}, "imported MIDI exceeds project timeline"}
	length := (end + bar - 1) / bar * bar
	if len(meters.points) > 0 {
		length = model.bar_at(meters, at + end - 1).end - at
	}
	if length < end || at > model.MAX_TICK - length {
		return nil, nil, {}, "imported MIDI exceeds project timeline"
	}
	// Pattern_Create takes whole base-meter bars. Use the existing
	// tick-exact resize command for a partial bar or mixed-meter span.
	bars := max(1, length / bar)
	resize := bars * bar != length
	if resize {size += len(lanes)}
	commands := make([dynamic]session.Command, 0, size + streams)
	notes := make([dynamic]session.Note_Insert, 0, total)
	receipt = {
		source_ppq           = song.source_ppq,
		source_end_tick      = song.end_tick,
		source_parts         = len(song.tracks),
		source_meter         = song.meter,
		source_meter_changes = len(song.meter_points),
		source_tempo_milli   = song.tempo_milli,
		source_tempo_changes = len(song.tempo_points),
		tracks               = len(lanes),
		notes                = total,
		parts                = make([]MIDI_Part, len(lanes)),
	}
	expression, _ := options["expression"].(bool)
	if expression {receipt.expression_events = events}
	if provision {
		sound := midi_sound(s, kind)
		append(&commands, sound)
		sample, receipt.sample = sound.id, sound.id
	}
	if adopt_tempo {append(&commands, session.Tempo_Import{song.tempo_milli, song.tempo_points})}
	if adopt_meter {append(&commands, session.Meter_Import{song.meter, song.meter_points})}
	seq := 0
	for lane, index in lanes {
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
		track := target
		source_channel := lane.channel + 1
		export_channel := source_channel
		if reuse {
			// A new clip must never retarget earlier material on the same track.
			export_channel = model.export_channel(p.tracks[target_index])
		} else {
			track = id
			append(
				&commands,
				session.Track_Create{id, name},
				session.Track_MIDI_Channel{id, source_channel},
			)
		}
		append(&commands, session.Pattern_Create{id, name, bars})
		if resize {append(&commands, session.Pattern_Resize{id, length})}
		append(&commands, session.Clip_Insert{id, track, id, at, muted})
		receipt.parts[index] = {
			source_track     = lane.source_track + 1,
			channel          = source_channel,
			export_channel   = export_channel,
			channel_mismatch = source_channel != export_channel,
			notes            = len(lane.notes),
			name             = name,
			track            = track,
			pattern          = id,
			clip             = id,
			sample           = sample,
		}
		if expression {
			receipt.parts[index].expression_events = len(lane.expression)
			if len(lane.expression) >
			   0 {append(&commands, session.Expression_Import{id, lane.expression})}
		}
		for note, i in lane.notes {
			append(
				&notes,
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
	return commands[:], notes[:], receipt, ""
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
	notes_only, _ := options["notes_only"].(bool)
	bytes, overlaps, err := midi.encode(
		p,
		number(options, "one_shot_ticks", model.PPQ / 4),
		notes_only,
	)
	if err != "" {return failure("invalid", err, revision)}
	if dir >= 0 {
		if why := files.publish_leaf(dir, output, bytes);
		   why != "" {return failure("io", why, revision)}
		output = fmt.aprintf("renders/%s", output)
	} else if why := files.publish(output, bytes); why != "" {return failure("io", why, revision)}
	skipped: Maybe(int)
	if notes_only {skipped = len(p.audio_clips)}
	return reply(struct {
		ok:                           bool,
		revision:                     int,
		output:                       string,
		bytes, overlaps, ppq:         int,
		tempo_changes, meter_changes: int,
		skipped_audio_clips:          Maybe(int) `json:",omitempty"`,
	} {
		true,
		revision,
		output,
		len(bytes),
		overlaps,
		midi.PPQ,
		len(p.tempo_points),
		len(p.meter_points),
		skipped,
	})
}
