// A diff lists every changed entity once. Preserve original array positions
// for reconstructing the exact order, but avoid a move for every row shifted
// by an insertion. Only the requested page retains before/after values.
package api

import "../model"
import "core:fmt"
import "core:slice"

@(private)
Diff_Project :: struct {
	name:        string,
	tempo_milli: int,
	meter:       model.Meter,
}

@(private)
Diff_Pattern :: struct {
	id, name: string,
	length:   int,
}

@(private)
Diff_Value :: union {
	Diff_Project,
	Diff_Pattern,
	model.Note,
	model.Track,
	model.Sample,
	model.Route,
	model.Effect,
	model.Clip,
	model.Audio_Clip,
}

@(private)
Diff_Item :: struct {
	kind, change:              string,
	id:                        string `json:",omitempty"`,
	pattern:                   string `json:",omitempty"`,
	before_index, after_index: int,
	before, after:             Diff_Value,
}

@(private)
Diff_Counts :: struct {
	added, removed, updated, moved: int,
}

@(private)
Diff :: struct {
	offset, limit, total: int,
	summary:              map[string]Diff_Counts,
	items:                [dynamic]Diff_Item,
}

@(private)
diff_record :: proc(d: ^Diff, kind, change: string) -> bool {
	counts := d.summary[kind]
	switch change {
	case "added":
		counts.added += 1
	case "removed":
		counts.removed += 1
	case "updated":
		counts.updated += 1
	case "moved":
		counts.moved += 1
	case:
		unreachable()
	}
	d.summary[kind] = counts
	d.total += 1
	return d.total > d.offset && len(d.items) < d.limit
}

@(private)
diff_key :: proc(row: $T) -> string {
	when T == model.Route {
		// Endpoints uniquely identify a route. '>' is not legal in an ID.
		return fmt.aprintf("%s>%s", row.source, row.destination)
	} else {
		return row.id
	}
}

@(private)
diff_value :: proc(row: $T) -> Diff_Value {
	when T == model.Pattern {
		// Notes are separate entries, including on pattern create/delete.
		return Diff_Pattern{row.id, row.name, row.length}
	} else {
		return row
	}
}

@(private)
diff_equal :: proc(a, b: $T) -> bool {
	when T == model.Pattern {
		return a.name == b.name && a.length == b.length
	} else when T == model.Effect {
		return(
			a.track == b.track &&
			a.kind == b.kind &&
			a.asset == b.asset &&
			a.bypassed == b.bypassed &&
			slice.equal(a.parameters, b.parameters) \
		)
	} else {
		return a == b
	}
}

// Match by identity, never by time or display name. Keep a longest
// increasing subsequence of unchanged rows in their original order. All
// other rows have explicit destination indices, so even a rotation needs
// just one move. Common append-only and in-place edits take a linear pass.
@(private)
diff_rows :: proc(d: ^Diff, kind: string, before, after: []$T, pattern := "") {
	if len(before) == 0 && len(after) == 0 {return}
	index := make(map[string]int, len(before))
	for row, i in before {index[diff_key(row)] = i}
	seen := make([]bool, len(before))
	source := make([]int, len(after))
	prev := make([]int, len(after))
	tails := make([]int, min(len(before), len(after)))
	length := 0
	for row, j in after {
		i, found := index[diff_key(row)]
		if !found {source[j] = -1; continue}
		source[j], seen[i] = i, true
		if !diff_equal(before[i], row) {continue}
		at := length
		if at != 0 && source[tails[at - 1]] > i {
			lo := 0
			for lo < at {
				mid := (lo + at) / 2
				if source[tails[mid]] < i {lo = mid + 1} else {at = mid}
			}
		}
		prev[j] = tails[at - 1] if at > 0 else -1
		tails[at] = j
		if at == length {length += 1}
	}
	if length > 0 {
		for j := tails[length - 1]; j >= 0; j = prev[j] {source[j] = -2}
	}
	for row, i in before {
		if seen[i] || !diff_record(d, kind, "removed") {continue}
		append(
			&d.items,
			Diff_Item{kind, "removed", diff_key(row), pattern, i, -1, diff_value(row), nil},
		)
	}
	for i, j in source {
		if i == -2 {continue}
		change := "added"
		if i >= 0 {change = "moved" if diff_equal(before[i], after[j]) else "updated"}
		if !diff_record(d, kind, change) {continue}
		old: Diff_Value
		if i >= 0 {old = diff_value(before[i])}
		append(
			&d.items,
			Diff_Item{kind, change, diff_key(after[j]), pattern, i, j, old, diff_value(after[j])},
		)
	}
}

@(private)
project_diff :: proc(p, q: ^model.Project, offset, limit: int) -> Diff {
	d := Diff {
		offset  = offset,
		limit   = limit,
		summary = make(map[string]Diff_Counts),
		items   = make([dynamic]Diff_Item, 0, limit),
	}
	a := Diff_Project{p.name, p.tempo_milli, model.resolved_meter(p.meter)}
	b := Diff_Project{q.name, q.tempo_milli, model.resolved_meter(q.meter)}
	if a != b && diff_record(&d, "project", "updated") {
		append(&d.items, Diff_Item{"project", "updated", "", "", 0, 0, a, b})
	}
	diff_rows(&d, "track", p.tracks, q.tracks)
	diff_rows(&d, "sample", p.samples, q.samples)
	diff_rows(&d, "route", p.routes, q.routes)
	diff_rows(&d, "effect", p.effects, q.effects)
	diff_rows(&d, "pattern", p.patterns, q.patterns)
	diff_rows(&d, "clip", p.clips, q.clips)
	diff_rows(&d, "audio_clip", p.audio_clips, q.audio_clips)
	for pat in p.patterns {
		if model.index(q.patterns, pat.id) < 0 {diff_rows(&d, "note", pat.notes, nil, pat.id)}
	}
	for pat in q.patterns {
		old: []model.Note
		if i := model.index(p.patterns, pat.id); i >= 0 {old = p.patterns[i].notes}
		diff_rows(&d, "note", old, pat.notes, pat.id)
	}
	return d
}
