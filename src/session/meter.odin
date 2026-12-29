package session

import "../model"
import "core:slice"

Meter_Set :: struct {
	tick, numerator, denominator: int,
}

Meter_Remove :: struct {
	tick: int,
}

// An import replaces the conductor in a single operation, independently
// of the edit batch size. Never publish the file parser's backing memory.
Meter_Import :: struct {
	base:   model.Meter,
	points: []model.Meter_Point,
}

@(private)
replace_meters :: proc(d: ^Draft, m: Meter_Import) -> string {
	if !model.valid_meter(m.base) {return "invalid time signature"}
	if len(m.points) > model.MAX_METER_POINTS {return "too many meter changes"}
	d.meters.base = m.base
	clear(&d.meter_edit)
	append(&d.meter_edit, ..m.points)
	return reindex_meter(d)
}

@(private)
change_meter :: proc(d: ^Draft, tick: int, signature: model.Meter, remove: bool) -> string {
	if tick < 0 || tick >= model.MAX_TICK || (remove && tick == 0) {
		return "meter changes need tick 1..999999999"
	}
	if !remove && !model.valid_meter(signature) {
		return "meter needs 1..16 beats of 1/2, 1/4, 1/8 or 1/16, up to 64 sixteenth notes per bar"
	}
	// Changing the base can renumber every bar. Never reindex the borrowed
	// history snapshot, including when a later command rejects this batch.
	if len(d.meters.points) != 0 && cap(d.meter_edit) == 0 {
		d.meter_edit = slice.clone_to_dynamic(d.meters.points)
	}
	if tick == 0 {
		d.meters.base = signature
	} else {
		i := model.meter_index(d.meters, tick)
		found := i >= 0 && d.meter_edit[i].tick == tick
		point := model.Meter_Point{tick, signature.numerator, signature.denominator, 0}
		if remove {
			if !found {return "no meter change at this tick"}
			ordered_remove(&d.meter_edit, i)
		} else if found {
			d.meter_edit[i] = point
		} else {
			if len(d.meter_edit) >= model.MAX_METER_POINTS {return "too many meter changes"}
			inject_at(&d.meter_edit, i + 1, point)
		}
	}
	return reindex_meter(d)
}

@(private)
reindex_meter :: proc(d: ^Draft) -> string {
	d.meters.points = d.meter_edit[:]
	if !model.index_meters(d.meters) {return "invalid meter map"}
	return ""
}
