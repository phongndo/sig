package api

import "../model"
import "../session"
import "core:encoding/json"
import "core:fmt"

@(private)
Automation_Schema :: struct {
	parameters:                                            map[string][2]f64,
	point:                                                 map[string]string,
	shapes:                                                []string,
	timing:                                                string,
	max_lane_points, max_project_points, max_batch_points: int,
}

@(private)
automation_schema :: proc() -> Automation_Schema {
	fields := make(map[string]string)
	fields["tick"], fields["value"], fields["shape"] = "integer", "number", "string"
	params := make(map[string][2]f64)
	params["gain_db"], params["pan"] = {-120, 12}, {-1, 1}
	shapes := make([]string, 2)
	shapes[0], shapes[1] = "step", "linear"
	return {
		params,
		fields,
		shapes,
		"Absolute arrangement ticks, strictly increasing. Shape applies to the next point. Static before first, hold after last. Set replaces one lane. Splice replaces points in [start_tick,end_tick). An empty splice deletes those points.",
		model.MAX_LANE_POINTS,
		model.MAX_AUTOMATION_POINTS,
		session.MAX_AUTOMATION_BATCH_POINTS,
	}
}

// Only wire types are checked here. The session owns tick order, range,
// lane identity and the routing gain bound for every client.
@(private)
decode_points :: proc(op: string, value: json.Value) -> ([]model.Automation_Point, string) {
	arr, ok := value.(json.Array)
	lower := 0 if op == "automation.splice" else 1
	if !ok || len(arr) < lower || len(arr) > model.MAX_LANE_POINTS {
		return nil, fmt.aprintf("%s: expected %d..%d points", op, lower, model.MAX_LANE_POINTS)
	}
	points := make([]model.Automation_Point, len(arr))
	for raw, i in arr {
		item, _ := raw.(json.Object)
		tick, is_tick := item["tick"].(i64)
		shape, is_shape := item["shape"].(string)
		level, is_number := item["value"].(f64)
		if n, is_int := item["value"].(i64); is_int {level, is_number = f64(n), true}
		if len(item) != 3 || !is_tick || !is_number || !is_shape {
			return nil, fmt.aprintf(
				"%s: points[%d] needs integer tick, numeric value and string shape",
				op,
				i,
			)
		}
		points[i] = {
			tick  = int(tick),
			value = level,
			shape = shape,
		}
	}
	return points, ""
}

@(private)
Lane_Info :: struct {
	track, parameter:              string,
	bypassed:                      bool,
	points, first_tick, last_tick: int,
}

@(private)
lane_info :: proc(p: ^model.Project) -> []Lane_Info {
	out := make([]Lane_Info, len(p.automation))
	for lane, i in p.automation {
		points := lane.points
		out[i] = {
			lane.track,
			lane.parameter,
			lane.bypassed,
			len(points),
			points[0].tick,
			points[len(points) - 1].tick,
		}
	}
	return out
}
