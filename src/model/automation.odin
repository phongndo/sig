package model

MAX_LANE_POINTS :: 2048
MAX_AUTOMATION_POINTS :: 16384
MAX_AUTOMATION_LANES :: 4 * MAX_ITEMS

// A lane controls one track fader in arrangement time. Use the static mix
// before the first point and throughout bypass. Hold the last value.
Automation_Lane :: struct {
	track, parameter: string,
	bypassed:         bool,
	points:           []Automation_Point,
}

Automation_Point :: struct {
	tick:  int,
	value: f64, // Absolute dB or pan, including for linear interpolation.
	shape: string, // Segment from this point to the next.
}

valid_automation_parameter :: proc(parameter: string) -> bool {
	if parameter == "gain_db" || parameter == "pan" {return true}
	if len(parameter) > 6 && parameter[:6] == "macro:" {
		return valid_id(parameter[6:])
	}
	return false
}

@(private = "file")
precedes :: proc(lane: Automation_Lane, track, parameter: string) -> bool {
	return lane.track < track || lane.track == track && lane.parameter < parameter
}

// Lower bound in canonical (track, parameter) order, also used for insertion.
automation_index :: proc(lanes: []Automation_Lane, track, parameter: string) -> (int, bool) {
	lo, hi := 0, len(lanes)
	for lo < hi {
		mid := (lo + hi) / 2
		if precedes(lanes[mid], track, parameter) {lo = mid + 1} else {hi = mid}
	}
	return lo, lo < len(lanes) && lanes[lo].track == track && lanes[lo].parameter == parameter
}

automation_lane :: proc(p: ^Project, track, parameter: string) -> (Automation_Lane, bool) {
	i, ok := automation_index(p.automation, track, parameter)
	if !ok {return {}, false}
	return p.automation[i], true
}

// First point at or after tick. Also defines the half-open edges of a splice.
point_lower_bound :: proc(points: []Automation_Point, tick: int) -> int {
	lo, hi := 0, len(points)
	for lo < hi {
		mid := (lo + hi) / 2
		if points[mid].tick < tick {lo = mid + 1} else {hi = mid}
	}
	return lo
}

validate_automation_points :: proc(parameter: string, points: []Automation_Point) -> string {
	if !valid_automation_parameter(
		parameter,
	) {return "automation parameter must be gain_db, pan or macro:<id>"}
	if len(points) < 1 ||
	   len(points) > MAX_LANE_POINTS {return "expected 1..2048 automation points per lane"}
	previous := -1
	for point in points {
		if point.tick <= previous || point.tick > MAX_TICK {
			return "automation ticks must increase strictly within 0..1000000000"
		}
		previous = point.tick
		if point.shape != "linear" &&
		   point.shape != "step" {return "automation shape must be linear or step"}
		if parameter == "gain_db" {
			if !(point.value >= -120 &&
				   point.value <= 12) {return "automation gain must be -120..12 dB"}
		} else if parameter == "pan" {
			if !(point.value >= -1 && point.value <= 1) {
				return "automation pan must be -1..1"
			}
		} else if !(point.value >= 0 && point.value <= 1) {
			return "macro automation value must be 0..1"
		}
	}
	return ""
}

// Coherent path limits also cover the static setting, muted tracks and
// bypassed lanes. Neither linear nor step segments exceed their endpoints.
@(private)
automation_bounds :: proc(
	tracks: []Track,
	lanes: []Automation_Lane,
	gains: ^[MAX_ITEMS]f64 = nil,
) -> string {
	if len(tracks) > MAX_ITEMS ||
	   len(lanes) > MAX_AUTOMATION_LANES {return "too many automation lanes"}
	total := 0
	for &lane, i in lanes {
		if i > 0 && !precedes(lanes[i - 1], lane.track, lane.parameter) {
			return "unsorted or duplicate automation lane"
		}
		idx := index(tracks, lane.track)
		if idx < 0 {return "automation refers to missing track"}
		if len(lane.points) > MAX_AUTOMATION_POINTS - total {return "too many automation points"}
		total += len(lane.points)
		if err := validate_automation_points(lane.parameter, lane.points); err != "" {return err}
		if gains != nil && lane.parameter == "gain_db" {
			for point in lane.points {gains[idx] = max(gains[idx], point.value)}
		}
	}
	return ""
}

validate_automation :: proc(p: ^Project) -> string {
	return automation_bounds(p.tracks, p.automation)
}
