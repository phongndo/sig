// History is an immutable read of one manifest. Stored snapshots have
// provenance but no revision numbers. Distances count from the current head.
package api

import "../model"
import "../session"
import "../store"
import "core:encoding/json"

@(private)
History_Entry :: struct {
	steps:                                                                                   int,
	origin, request_id, name:                                                                string,
	tempo_milli, tempo_changes, meter_changes:                                               int,
	meter:                                                                                   model.Meter,
	tracks, samples, patterns, clips, notes, routes, effects, audio_clips, automation_lanes: int,
	plugin_presets, freezes, blends, prints:                                                 int,
}

@(private)
describe_snapshot :: proc(
	p: ^model.Project,
	origin, request_id: string,
	steps := 0,
) -> History_Entry {
	count := 0
	for pattern in p.patterns {count += len(pattern.notes)}
	return {
		steps,
		origin,
		request_id,
		p.name,
		p.tempo_milli,
		len(p.tempo_points),
		len(p.meter_points),
		model.resolved_meter(p.meter),
		len(p.tracks),
		len(p.samples),
		len(p.patterns),
		len(p.clips),
		count,
		len(p.routes),
		len(p.effects),
		len(p.audio_clips),
		len(p.automation),
		len(p.plugin_presets),
		len(p.freezes),
		len(p.blends),
		len(p.prints),
	}
}

@(private)
describe_stack :: proc(stack: []session.Snapshot) -> []History_Entry {
	items := make([]History_Entry, len(stack))
	for &s, i in stack {
		steps := len(stack) - i
		items[steps - 1] = describe_snapshot(&s.project, s.origin, s.request_id, steps)
	}
	return items
}

@(private)
read_history :: proc(root, method, origin: string, obj: json.Object) -> ([]byte, bool) {
	edits, proposal := obj["edits"].(json.Object)
	request_id, _ := edits["request_id"].(string)
	if !model.valid_name(request_id) {request_id = ""}
	s, err := store.load(root)
	if err != "" {return failure("project", err, -1, request_id)}
	r := s.revision
	if number(obj, "expected_revision", r) != r {
		return failure("conflict", "project changed before reading history", r, request_id)
	}
	current := describe_snapshot(&s.project, s.origin, s.request_id)
	if method == "history_list" {
		return reply(struct {
			ok:         bool,
			revision:   int,
			current:    History_Entry,
			undo, redo: []History_Entry,
		}{true, r, current, describe_stack(s.undo), describe_stack(s.redo)})
	}
	offset, limit := number(obj, "offset", 0), number(obj, "limit", 32)
	if limit < 1 || limit > 128 {return failure("invalid", "limit must be 1..128", r, request_id)}
	if int("undo" in obj) + int("redo" in obj) + int(proposal) != 1 {
		return failure("invalid", "specify exactly one of undo, redo or edits", r, request_id)
	}
	target := "edits"
	next: ^model.Project
	after: History_Entry
	if proposal {
		code, why: string
		next, code, why = audition(root, &s.project, r, edits, origin)
		if why != "" {return failure(code, why, r, request_id)}
		after = describe_snapshot(next, origin, request_id)
	} else {
		target = "undo" if "undo" in obj else "redo"
		stack := s.undo if target == "undo" else s.redo
		steps := number(obj, target, 0)
		if steps < 1 || steps > len(stack) {
			return failure("invalid", "no snapshot at that distance, check history_list", r)
		}
		item := &stack[len(stack) - steps]
		next = &item.project
		after = describe_snapshot(next, item.origin, item.request_id, steps)
	}
	d := project_diff(&s.project, next, offset, limit)
	return reply(struct {
		ok:                             bool,
		revision, ppq:                  int,
		target:                         string,
		before, after:                  History_Entry,
		summary:                        map[string]Diff_Counts,
		offset, limit, total, returned: int,
		has_more:                       bool,
		items:                          []Diff_Item,
	} {
		true,
		r,
		model.PPQ,
		target,
		current,
		after,
		d.summary,
		offset,
		limit,
		d.total,
		len(d.items),
		d.total - offset > len(d.items),
		d.items[:],
	})
}
