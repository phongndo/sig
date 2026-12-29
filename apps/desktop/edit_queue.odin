package main

import "../../src/model"
import "core:fmt"
import "core:strings"

// A gesture behind a pending save is an intent, never a command built
// against stale notes. Only operations with a stable target and unambiguous
// semantics can wait. Keep no pointers to the retiring snapshot.
Edit_Intent :: struct {
	action:                        Action,
	target, pattern, sample, note: Mixer_Id,
	page:                          int,
	meter:                         model.Meter,
	paint:                         [model.MAX_BAR_STEPS]int,
	stroke, erase, toggle:         bool,
	pitch:                         Phrase_Note,
}

@(private)
queue_edit :: proc(e: ^Editor, q: Edit_Intent) {
	w := &e.writes
	if w.import_file.path !=
	   "" {edit_refuse(e, "Edit not applied   ·   File import pending"); return}
	if w.count >= len(w.queue) {
		edit_refuse(e, "Edit not applied   ·   Save queue full")
		return
	}
	w.queue[w.count] = q
	w.count += 1
	if !w.refused.error {notice(e, fmt.tprintf("Saving   ·   %d edits queued", w.count))}
}

@(private)
step_intent :: proc(e: ^Editor, a: Action) -> Edit_Intent {
	g := &e.grid
	return {
		action = a,
		target = mix_id(g.clip.id),
		pattern = mix_id(g.pattern.id),
		sample = mix_id(e.current.project.samples[a.row].id),
		page = g.page,
		meter = g.meter,
	}
}

@(private)
defer_action :: proc(e: ^Editor, a: Action) -> bool {
	q := Edit_Intent {
		action = a,
	}
	g := &e.grid
	#partial switch a.op {
	case .Tempo:
		if a.row == 0 {q.action.row = active_tempo(e).tick + 1}
	case .Undo, .Redo:
	case .Mute, .Solo, .Fader, .Pan:
		q.target = mix_id(e.current.project.tracks[a.row].id)
	case .ClipMute:
		if g.clip == nil {return true}
		q.target = mix_id(g.clip.id)
	case .Gain:
		if g.track == nil {return true}
		q.target = mix_id(g.track.id)
	case .Toggle, .Velocity:
		if g.pattern == nil ||
		   a.row < 0 ||
		   a.row >= len(g.rows) ||
		   a.col < 0 ||
		   a.col >= page_steps(g) {return true}
		if g.row != a.row {reset_selection(e)}
		g.row, g.column = a.row, a.col
		q = step_intent(e, a)
	case:
		return false
	}
	queue_edit(e, q)
	return true
}

// Match IDs even across undo, where stable row indices are not guaranteed.
// A grid rebuilt in scratch can replay on the original bar after scrolling.
@(private)
resume_one :: proc(e: ^Editor, queued: Edit_Intent) -> bool {
	q := queued
	a := q.action
	p := e.current.project
	id := listen_id(&q.target)
	#partial switch a.op {
	case .Tempo:
		if a.row <= 0 || tempo_start(model.clock(p), a.row - 1) != a.row - 1 {return false}
	case .Undo, .Redo:
	case .Mute, .Solo, .Fader, .Pan:
		a.row = model.index(p.tracks, id)
		if a.row < 0 {return false}
	case .ClipMute:
		if e.grid.clip == nil || e.grid.clip.id != id {return false}
	case .Gain:
		if e.grid.track == nil || e.grid.track.id != id {return false}
	case .Toggle, .Velocity, .NoteLevel, .Pitch:
		i := model.index(p.clips, id)
		row := model.index(p.samples, listen_id(&q.sample))
		if i < 0 ||
		   row < 0 ||
		   p.clips[i].pattern != listen_id(&q.pattern) ||
		   clip_meter(p, i) != q.meter {return false}
		if a.op == .Pitch || a.op == .NoteLevel {
			return resume_note(e, &q, row)
		}
		g := Grid {
			clip_index = i,
			row        = row,
			column     = a.col,
			page       = q.page,
		}
		{
			context.allocator = context.temp_allocator
			reindex(&g, p)
		}
		if g.pattern == nil || g.page != q.page || g.column != a.col {return false}
		if !q.stroke {
			edit(e, note_edit(&g, e.current, a.delta, default_velocity(e)))
			return true
		}
		st := Stroke {
			row      = row,
			values   = q.paint,
			velocity = a.op == .Velocity,
		}
		st.erase = q.erase || (!st.velocity && g.rows[row][a.col].top != nil)
		if st.velocity {
			for &v, k in st.values {if g.rows[row][k].top == nil {v = 0}}
		}
		edit(e, stroke_commands(&g, e.current, st))
		return true
	case:
		return false
	}
	dispatch(e, a)
	return true
}

@(private)
resume_edits :: proc(e: ^Editor) {
	w := &e.writes
	for w.count > 0 && !edit_busy(e) {
		q := w.queue[0]
		w.count -= 1
		copy(w.queue[:w.count], w.queue[1:w.count + 1])
		if !resume_one(e, q) {
			notice(e, "Selection changed   ·   Pending edits cancelled", true)
			w.count = 0
			return
		}
		if e.error {w.count = 0; return}
	}
}

// Permit an immediate Undo after the very first edit. The committed
// history remains authoritative when an intent reaches the writer.
history_enabled :: proc(e: ^Editor, redo: bool) -> bool {
	undo_n, redo_n := e.current.undo_depth, e.current.redo_depth
	if j := e.writes.job; j != nil {
		for i in 0 ..= e.writes.count {
			op: Operation
			if i == 0 {
				if j.method == "undo" {op = .Undo}
				if j.method == "redo" {op = .Redo}
			} else {op = e.writes.queue[i - 1].action.op}
			if op == .Undo {
				if undo_n > 0 {undo_n -= 1; redo_n += 1}
			} else if op == .Redo {
				if redo_n > 0 {redo_n -= 1; undo_n += 1}
			} else {undo_n += 1; redo_n = 0}
		}
	}
	return redo_n > 0 if redo else undo_n > 0
}

// A drop owns its path after the SDL event expires. Place it only after
// all preceding edits and never into an externally replaced project.
@(private)
Deferred_File :: struct {
	path:   string,
	kind:   Dialog_Kind,
	tick:   int,
	sample: Mixer_Id,
	track:  Mixer_Id,
	muted:  bool,
}

@(private)
defer_file :: proc(
	e: ^Editor,
	path: string,
	kind: Dialog_Kind,
	tick := 0,
	track := Mixer_Id{},
	muted := false,
) {
	w := &e.writes
	if w.import_file.path != "" {
		edit_refuse(e, "Only one file can wait for a save   ·   Drop again after import")
		return
	}
	w.import_file = {
		path  = strings.clone(path),
		kind  = kind,
		tick  = tick,
		track = track,
		muted = muted,
	}
	if kind == .Midi {w.import_file.sample = mix_id(score_target(e))}
	notice(e, "Finishing edits before import…")
}

@(private)
finish_file :: proc(e: ^Editor, ok: bool) {
	pending := e.writes.import_file
	if pending.path == "" {return}
	e.writes.import_file = {}
	defer delete(pending.path)
	if !ok {
		notice(e, fmt.tprintf("%s   ·   File not imported", string(e.hint[:e.hint_size])), true)
		return
	}
	#partial switch pending.kind {
	case .AudioTrack:
		import_audio(e, pending.path, pending.tick, pending.track)
	case .MidiExpression:
		import_score(e, pending.path, pending.tick, pending.muted, expression = true)
	case .Midi:
		if score_target(e) != listen_id(&pending.sample) {
			notice(e, "Sound changed   ·   MIDI file not imported", true)
			return
		}
		import_score(e, pending.path, pending.tick, pending.muted)
	case .Sample:
		drop(e, pending.path)
	}
}

@(private)
resume_note :: proc(e: ^Editor, q: ^Edit_Intent, row: int) -> bool {
	p := e.current.project
	pattern := &p.patterns[model.index(p.patterns, listen_id(&q.pattern))]
	sample := p.samples[row].id
	if q.action.op == .NoteLevel {
		i := model.index(pattern.notes, listen_id(&q.note))
		if i < 0 || pattern.notes[i].sample != sample {return false}
		n := pattern.notes[i]
		if n.velocity != q.action.delta {
			value := phrase_note(n)
			value.velocity = q.action.delta
			edit_after(
				e,
				note_cmd("note.update", n.id, pattern.id, sample, value),
				Roll_Result{selection = e.roll.selection, focused = e.roll.focused},
				roll_done,
			)
		}
		return true
	}
	value := q.pitch
	result := Roll_Result{}
	if e.grid.pattern == pattern && e.grid.row == row {
		result.follow = {
			cursor      = true,
			tick        = value.tick,
			key         = value.key,
			fixed_pitch = true,
		}
	}
	for n in pattern.notes {
		if n.tick == value.tick && n.key == value.key && n.sample == sample {
			if !q.toggle {return false}
			edit_after(e, encode(struct {
					op, id, pattern: string,
				}{"note.remove", n.id, pattern.id}), result, roll_done)
			return true
		}
	}
	id := fresh_id(pattern.notes, "roll", e.current.revision)
	if !q.toggle && result.follow.cursor {
		mark_note(&result.selection, len(pattern.notes))
		result.follow.length = value.duration
	}
	edit_after(e, note_cmd("note.insert", id, pattern.id, sample, value), result, roll_done)
	return true
}
