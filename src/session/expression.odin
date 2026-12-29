package session

import "../model"
import "core:slice"

Expression_Insert :: struct {
	pattern, id, kind, phase: string,
	tick, value:              int,
}
Expression_Update :: distinct Expression_Insert
Expression_Remove :: struct {
	pattern, id: string,
}

// Internal import operation for one freshly provisioned pattern. Keep a
// complete performance within the command limit even at the event cap.
Expression_Import :: struct {
	pattern: string,
	events:  []model.Expression_Event,
}

// Bound copies retained in the draft arena even across clone/delete cycles.
@(private)
EXPRESSION_BUDGET :: 2 * model.MAX_EXPRESSION_EVENTS + MAX_COMMANDS

@(private)
copy_expression :: proc(d: ^Draft, id: string, events: []model.Expression_Event) -> string {
	l := d.lanes[id]
	if l == nil || len(l.expression) != 0 {return "expected a new expression lane"}
	if len(events) == 0 {return ""}
	if len(events) > model.MAX_EXPRESSION_EVENTS ||
	   len(events) >
		   EXPRESSION_BUDGET - d.allocated_expression {return "expression budget exceeded"}
	d.allocated_expression += len(events)
	l.expression = slice.clone_to_dynamic(events)
	return ""
}

@(private)
set_expression :: proc(d: ^Draft, c: Expression_Insert, insert: bool) -> string {
	l := d.lanes[c.pattern]
	if l == nil {return "unknown pattern"}
	event := model.Expression_Event{c.id, c.kind, c.phase, c.tick, c.value}
	if !model.valid_id(c.id) || !model.valid_expression(event) {return "invalid expression event"}
	i := model.index(l.expression[:], c.id)
	if insert {
		if i >= 0 {return "duplicate expression event"}
		if d.allocated_expression >= EXPRESSION_BUDGET {return "expression budget exceeded"}
		d.allocated_expression += 1
		append(&l.expression, event)
	} else {
		if i < 0 {return "unknown expression event"}
		l.expression[i] = event
	}
	return ""
}
