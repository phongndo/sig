package main

import "../../src/model"
import "core:fmt"
import "core:strings"

sound_command :: proc(id, name, kind: string) -> string {
	return encode(struct {
		op, id, name, kind: string,
	}{"sound.create", id, name, kind})
}

// Reuse the ordinary project commands so creating an instrument and its
// first editable region has one revision, one undo step and no orphan track.
@(private)
first_pattern :: proc(p: ^model.Project, revision: int, name, pattern: string) -> string {
	track := fresh_id(p.tracks, "track", revision)
	clip := fresh_id(p.clips, "clip", revision)
	return fmt.tprint(encode(struct {
			op, id, name: string,
		}{"track.create", track, name}), encode(struct {
			op, id, name: string,
			bars:         int,
		}{"pattern.create", pattern, "Pattern 1", 1}), encode(struct {
			op, id, track, pattern: string,
			tick:                   int,
		}{"clip.insert", clip, track, pattern, 0}), sep = ",")
}

@(private)
Added_Instrument :: struct {
	id:   Mixer_Id,
	clip: int,
	seed: Action,
}

// The first note can be written on a blank score without a mode change.
// Create only the missing entities. All objects remain in the same undo step.
start_phrase :: proc(e: ^Editor, a: Action) {
	if record_busy(e) || edit_busy(e) {
		notice(e, "Finish the current edit before adding a sound", true)
		return
	}
	p, revision := e.current.project, e.current.revision
	seed := a.op == .SeedStep || a.op == .SeedPitch
	if seed && e.grid.pattern != nil && len(p.samples) > 0 {return}
	if a.op == .First {
		edit(e, first_pattern(p, revision, "Main", fresh_id(p.patterns, "pattern", revision)))
		return
	}

	commands: [3]string
	n := 0
	id, name: string
	if seed && len(p.samples) > 0 {
		if a.row < 0 || a.row >= len(p.samples) {return}
		id, name = p.samples[a.row].id, p.samples[a.row].name
	} else {
		keys := a.op != .AddMidi
		kind := model.SOUND_KEYS if keys else model.SOUND_MIDI
		name = "Electric keys" if keys else "MIDI only"
		id = fresh_id(p.samples, "keys" if keys else "midi", revision)
		commands[n] = sound_command(id, name, kind)
		n += 1
	}
	// Leave a recording's backing trigger untouched. The new instrument
	// gets a note region of its own, even when a recording is selected.
	clip := e.grid.clip_index
	linear := false
	if e.grid.clip != nil {_, linear = model.audio_clip(p, e.grid.clip.id)}
	pattern: string
	if e.grid.clip == nil || linear {
		clip = len(p.clips)
		pattern = fresh_id(p.patterns, "pattern", revision)
		commands[n] = first_pattern(p, revision, name, pattern)
		n += 1
	} else {
		pattern = e.grid.clip.pattern
	}
	if seed {
		note := Phrase_Note {
			tick     = a.col,
			key      = a.delta,
			velocity = default_velocity(e),
		}
		length := bar_ticks(e)
		if e.grid.pattern != nil && !linear {length = e.grid.pattern.length}
		if note.tick < 0 || note.tick >= length {return}
		if a.op == .SeedPitch {note.duration = min(length_ticks(e, note.tick), length - note.tick)}
		commands[n] = note_cmd("note.insert", "first", pattern, id, note)
		n += 1
	}
	batch := strings.join(commands[:n], ",", context.temp_allocator)
	edit_after(e, batch, Added_Instrument{mix_id(id), clip, a}, instrument_added)
}

@(private)
instrument_added :: proc(e: ^Editor, result: Added_Instrument) {
	seed := result.seed
	written := seed.op == .SeedStep || seed.op == .SeedPitch
	if !written {e.view = .Roll}
	if result.clip != e.grid.clip_index || e.grid.clip == nil {
		select_and_reveal_clip(e, result.clip)
	}
	reset_selection(e)
	sample_added(e, result.id)
	kind := e.current.project.samples[e.grid.row].kind
	if written {
		e.grid.column = (seed.col % bar_ticks(e)) / STEP
		if seed.op == .SeedPitch {e.roll.cursor, e.roll.pitch = seed.col, seed.delta}
		if e.device && kind != model.SOUND_MIDI {preview(e, seed.delta)}
		return
	}
	focus_pitch(e)
	reveal_panel(e, .Roll)
	if kind == model.SOUND_MIDI {
		notice(e, "MIDI only   ·   Silent until assigned to a sound or instrument")
	} else {
		notice(e, "Electric keys   ·   Draw notes or play with a MIDI keyboard")
	}
}
