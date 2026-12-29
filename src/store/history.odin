// The head is always self-contained. Each stack, newest to oldest, can
// reuse unchanged runs of notes from the preceding reconstructed version.
// Everything belongs to the request arena. The encoder borrows immutable
// values from the session only until the bytes have been written.
package store

import "../model"
import "../session"
import "core:slice"

REUSE_MIN_SAVED :: 32

Disk_State :: struct {
	schema, revision:   int,
	project:            model.Project,
	undo, redo:         []Disk_Snapshot,
	origin, request_id: string,
}

Disk_Snapshot :: struct {
	project:            model.Project,
	origin, request_id: string,
	reuse:              []Reuse,
}

Reuse :: struct {
	pattern:        string,
	prefix, suffix: int,
}

compress :: proc(s: ^session.State) -> Disk_State {
	project := s.project
	project.meter = model.resolved_meter(project.meter)
	return {
		s.schema,
		s.revision,
		project,
		compact(s.undo, &s.project),
		compact(s.redo, &s.project),
		s.origin,
		s.request_id,
	}
}

@(private)
compact :: proc(stack: []session.Snapshot, head: ^model.Project) -> []Disk_Snapshot {
	out := make([]Disk_Snapshot, len(stack))
	ref := head
	for i := len(stack) - 1; i >= 0; i -= 1 {
		snap := &stack[i]
		project := snap.project
		project.meter = model.resolved_meter(project.meter)
		project.patterns = slice.clone(project.patterns)
		reuse: [dynamic]Reuse
		for &pat in project.patterns {
			if len(pat.notes) < REUSE_MIN_SAVED {continue}
			j := model.index(ref.patterns, pat.id)
			if j < 0 {continue}
			a, b := pat.notes, ref.patterns[j].notes
			limit := min(len(a), len(b))
			prefix, suffix := 0, 0
			for prefix < limit && a[prefix] == b[prefix] {prefix += 1}
			for suffix < limit - prefix &&
			    a[len(a) - 1 - suffix] == b[len(b) - 1 - suffix] {suffix += 1}
			if prefix + suffix >= REUSE_MIN_SAVED {
				pat.notes = a[prefix:len(a) - suffix]
				append(&reuse, Reuse{pat.id, prefix, suffix})
			}
		}
		out[i] = {project, snap.origin, snap.request_id, reuse[:]}
		ref = &snap.project
	}
	return out
}

// Check all references and expanded sizes before allocating a single note.
// The per-version and stack limits together bound total amplification.
@(private)
Lengths :: [model.MAX_ITEMS]int

@(private)
automation_fits :: proc(lanes: []model.Automation_Lane) -> bool {
	if len(lanes) > model.MAX_AUTOMATION_LANES {return false}
	total := 0
	for &lane in lanes {
		if len(lane.points) > model.MAX_LANE_POINTS {return false}
		total += len(lane.points)
	}
	return total <= model.MAX_AUTOMATION_POINTS
}

@(private)
check_lengths :: proc(
	p: ^model.Project,
	runs: []Reuse,
	ref: []model.Pattern,
	prev: Lengths,
) -> (
	Lengths,
	string,
) {
	if max(len(p.tracks), len(p.samples), len(p.patterns)) > model.MAX_ITEMS ||
	   len(p.clips) > model.MAX_CLIPS ||
	   len(p.audio_clips) > len(p.clips) ||
	   len(p.routes) > model.MAX_ROUTES ||
	   len(p.effects) > model.MAX_EFFECTS ||
	   len(p.plugin_presets) > model.MAX_PLUGIN_PRESETS ||
	   len(p.freezes) > model.MAX_FREEZES ||
	   len(p.blends) > model.MAX_BLENDS ||
	   len(p.prints) > model.MAX_PRINTS ||
	   len(p.track_delays) > model.MAX_ITEMS ||
	   len(p.articulations) > model.MAX_ARTICULATIONS ||
	   len(p.cc_fanout) > model.MAX_CC_FANOUT ||
	   len(p.macros) > model.MAX_MACROS ||
	   len(p.plugin_slots) > model.MAX_PLUGIN_SLOTS ||
	   len(p.track_colors) > model.MAX_ITEMS ||
	   len(p.track_groups) > model.MAX_TRACK_GROUPS ||
	   len(p.note_details) > model.MAX_NOTE_DETAILS ||
	   !automation_fits(p.automation) {
		return {}, "project entity limit exceeded"
	}
	for fx in p.effects {
		if len(fx.parameters) >
		   model.MAX_EFFECT_PARAMS {return {}, "project entity limit exceeded"}
	}
	lengths: Lengths
	total, events := 0, 0
	for pat, i in p.patterns {
		if len(pat.expression) >
		   model.MAX_EXPRESSION_EVENTS - events {return {}, "too many MIDI expression events"}
		events += len(pat.expression)
		if model.index(p.patterns[:i], pat.id) >= 0 {return {}, "duplicate pattern ID"}
		if len(pat.notes) > model.MAX_NOTES - total {return {}, "too many notes"}
		lengths[i] = len(pat.notes)
		total += len(pat.notes)
	}
	if len(runs) > len(p.patterns) {return {}, "too many history references"}
	seen: [model.MAX_ITEMS]bool
	for r in runs {
		i, j := model.index(p.patterns, r.pattern), model.index(ref, r.pattern)
		if i < 0 ||
		   j < 0 ||
		   seen[i] ||
		   r.pattern == "" {return {}, "invalid history pattern reference"}
		seen[i] = true
		if r.prefix < 0 ||
		   r.suffix < 0 ||
		   r.prefix > prev[j] ||
		   r.suffix > prev[j] - r.prefix ||
		   r.prefix + r.suffix == 0 {return {}, "history note range exceeds reference pattern"}
		saved := r.prefix + r.suffix
		if saved > model.MAX_NOTES - total {return {}, "expanded history exceeds note limit"}
		lengths[i] += saved
		total += saved
	}
	return lengths, ""
}

expand :: proc(disk: ^Disk_State) -> (^session.State, string) {
	if disk == nil ||
	   len(disk.undo) > session.MAX_HISTORY ||
	   len(disk.redo) > session.MAX_HISTORY - len(disk.undo) {
		return nil, "invalid history depth"
	}
	head, why := check_lengths(&disk.project, nil, nil, {})
	if why != "" {return nil, why}
	for stack in ([2][]Disk_Snapshot{disk.undo, disk.redo}) {
		ref, lengths := disk.project.patterns, head
		for i := len(stack) - 1; i >= 0; i -= 1 {
			snap := &stack[i]
			lengths, why = check_lengths(&snap.project, snap.reuse, ref, lengths)
			if why != "" {return nil, why}
			ref = snap.project.patterns
		}
	}
	s := new(session.State)
	s^ = {
		disk.schema,
		disk.revision,
		disk.project,
		restore(disk.undo, &disk.project),
		restore(disk.redo, &disk.project),
		disk.origin,
		disk.request_id,
	}
	return s, ""
}

// Uncompressed data already belongs to the loading arena and is immutable.
// Only the reconstructed middle spans require fresh arrays.
@(private)
restore :: proc(stack: []Disk_Snapshot, head: ^model.Project) -> []session.Snapshot {
	out := make([]session.Snapshot, len(stack))
	ref := head
	for i := len(stack) - 1; i >= 0; i -= 1 {
		snap := &stack[i]
		p := snap.project
		if len(snap.reuse) > 0 {p.patterns = slice.clone(p.patterns)}
		for r in snap.reuse {
			pat := &p.patterns[model.index(p.patterns, r.pattern)]
			base := ref.patterns[model.index(ref.patterns, r.pattern)].notes
			notes := make([]model.Note, r.prefix + len(pat.notes) + r.suffix)
			copy(notes[:r.prefix], base[:r.prefix])
			copy(notes[r.prefix:], pat.notes)
			copy(notes[len(notes) - r.suffix:], base[len(base) - r.suffix:])
			pat.notes = notes
		}
		out[i] = {p, snap.origin, snap.request_id}
		ref = &out[i].project
	}
	return out
}
