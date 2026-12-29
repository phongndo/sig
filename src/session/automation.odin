package session

import "../model"
import "core:slice"

// Allow a full project rewrite and another pass in one transaction. Charge
// every replacement, including points subsequently removed in the batch.
MAX_AUTOMATION_BATCH_POINTS :: 2 * model.MAX_AUTOMATION_POINTS

Automation_Set :: struct {
	track, parameter: string,
	points:           []model.Automation_Point,
	bypassed:         Maybe(bool),
}
Automation_Splice :: struct {
	track, parameter:     string,
	start_tick, end_tick: int,
	points:               []model.Automation_Point,
}

@(private)
Curve_Key :: struct {
	track, parameter: string,
}

Automation_Remove :: struct {
	track, parameter: string,
}
Automation_Bypass :: struct {
	track, parameter: string,
	value:            bool,
}

@(private)
edit_automation_set :: proc(d: ^Draft, c: Automation_Set) -> string {
	if model.index(d.tracks[:], c.track) < 0 {return "unknown track"}
	if len(c.points) >
	   MAX_AUTOMATION_BATCH_POINTS - d.submitted_points {return "automation point budget exceeded"}
	if err := model.validate_automation_points(c.parameter, c.points); err != "" {return err}
	d.submitted_points += len(c.points)
	i, found := model.automation_index(d.automation[:], c.track, c.parameter)
	lane := model.Automation_Lane {
		track     = c.track,
		parameter = c.parameter,
		bypassed  = c.bypassed.? or_else (found && d.automation[i].bypassed),
		points    = slice.clone(c.points),
	}
	if found {d.automation[i] = lane} else {inject_at(&d.automation, i, lane)}
	return ""
}

// Replace the points in [start_tick, end_tick). Neighbouring segments now
// interpolate to the new endpoints. Empty input erases that interval.
@(private)
edit_automation_splice :: proc(d: ^Draft, c: Automation_Splice) -> string {
	if c.start_tick < 0 || c.start_tick >= c.end_tick || c.end_tick > model.MAX_TICK + 1 {
		return "expected an increasing automation range within the timeline"
	}
	i, found := model.automation_index(d.automation[:], c.track, c.parameter)
	if len(c.points) > 0 {
		if len(c.points) >
		   MAX_AUTOMATION_BATCH_POINTS -
			   d.submitted_points {return "automation point budget exceeded"}
		if err := model.validate_automation_points(c.parameter, c.points); err != "" {return err}
		if c.points[0].tick < c.start_tick || c.points[len(c.points) - 1].tick >= c.end_tick {
			return "replacement points must fall inside [start_tick, end_tick)"
		}
		if !found {
			if model.index(d.tracks[:], c.track) < 0 {return "unknown track"}
			inject_at(
				&d.automation,
				i,
				model.Automation_Lane{track = c.track, parameter = c.parameter},
			)
		}
	} else if !found {return "unknown automation lane"}
	d.submitted_points += len(c.points)
	lane := &d.automation[i]
	src := lane.points
	lo := model.point_lower_bound(src, c.start_tick)
	hi := model.point_lower_bound(src, c.end_tick)
	if lo == hi && len(c.points) == 0 {return "no points in automation range"}
	n := len(src) - (hi - lo) + len(c.points)
	if n > model.MAX_LANE_POINTS {return "too many automation points in lane"}
	if n == 0 {
		ordered_remove(&d.automation, i)
		return ""
	}

	// The first edit borrows history. Subsequent edits in this batch can
	// move suffixes in place. Grow geometrically per touched curve so a
	// long sequence of one-point edits stays bounded by the point budget.
	key := Curve_Key{c.track, c.parameter}
	buf := d.curve_buffers[key]
	if len(buf) < n {
		buf = make([]model.Automation_Point, min(model.MAX_LANE_POINTS, max(n, 2 * len(buf))))
		d.curve_buffers[key] = buf
	}
	if raw_data(src) != raw_data(buf) {copy(buf[:lo], src[:lo])}
	copy(buf[lo + len(c.points):n], src[hi:])
	copy(buf[lo:], c.points)
	lane.points = buf[:n]
	return ""
}
