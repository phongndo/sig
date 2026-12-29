#+feature dynamic-literals
package main

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

@(private = "file")
AUTOMATION_USAGE :: "use sig automation set TRACK gain_db|pan TICK:VALUE[:linear|step] ... | splice TRACK PARAMETER --start-tick N --end-tick N [POINT ...] | bypass TRACK PARAMETER on|off | remove TRACK PARAMETER"

// Map the short terminal form onto the same strict batch shape as sig_apply.
automation_command :: proc(
	args: []string,
	options: json.Object,
	root: string,
	machine: bool,
) -> int {
	if len(args) < 3 {return usage(machine, AUTOMATION_USAGE)}
	opts := options
	batch := edit_batch(&opts)
	cmd := json.Object {
		"track"     = args[1],
		"parameter" = args[2],
	}
	switch args[0] {
	case "set", "splice":
		if args[0] == "splice" {
			if "start_tick" not_in opts ||
			   "end_tick" not_in opts {return usage(machine, AUTOMATION_USAGE)}
			cmd["op"] = "automation.splice"
			for field in ([2]string{"start_tick", "end_tick"}) {
				cmd[field] = opts[field]
				delete_key(&opts, field)
			}
		} else {
			if len(args) < 4 {return usage(machine, AUTOMATION_USAGE)}
			cmd["op"] = "automation.set"
		}
		points := make(json.Array, 0, len(args) - 3)
		for arg, i in args[3:] {
			msg := "expected TICK:VALUE[:linear|step]"
			if len(arg) > 60 {return usage(machine, msg)}
			fields := strings.split(arg, ":")
			if len(fields) < 2 || len(fields) > 3 || len(fields[0]) > 16 || len(fields[1]) > 32 {
				return usage(machine, msg)
			}
			tick, tick_ok := strconv.parse_int(fields[0], 10)
			value, number_ok := strconv.parse_f64(fields[1])
			if !tick_ok || !number_ok || math.is_nan(value) || math.is_inf(value, 0) {
				return usage(
					machine,
					fmt.aprintf("point %d needs an integer tick and finite value", i + 1),
				)
			}
			shape := fields[2] if len(fields) == 3 else "linear"
			append(&points, json.Object{"tick" = i64(tick), "value" = value, "shape" = shape})
		}
		cmd["points"] = points
	case "bypass":
		if len(args) != 4 ||
		   (args[3] != "on" && args[3] != "off") {return usage(machine, AUTOMATION_USAGE)}
		cmd["op"] = "automation.bypass"
		cmd["value"] = args[3] == "on"
	case "remove":
		if len(args) != 3 {return usage(machine, AUTOMATION_USAGE)}
		cmd["op"] = "automation.remove"
	case:
		return usage(machine, AUTOMATION_USAGE)
	}
	if len(opts) > 0 {return usage(machine, "unexpected option for automation")}
	batch["commands"] = json.Array{cmd}
	return execute_options(root, "apply", batch, machine)
}
