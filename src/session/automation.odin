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
