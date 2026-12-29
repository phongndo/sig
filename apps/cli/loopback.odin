package main

import "../../src/api"
import pref "../../src/preferences"
import "core:encoding/json"
import "core:fmt"

@(private)
loopback_error :: proc(machine: bool, message: string) -> int {
	if machine {
		data, _ := api.failure("loopback", message)
		fmt.println(string(data))
	} else {fmt.eprintf("sig: %s\n", message)}
	return 1
}

loopback_command :: proc(args: []string, options: json.Object, machine: bool) -> int {
	syntax :: "use sig loopback reference FILE.wav or sig loopback measure TAKE.wav [--channel 1|2] [--offset N]"
	if len(args) != 2 || args[1] == "" {return usage(machine, syntax)}
	if args[0] == "reference" {
		if len(options) != 0 {return usage(machine, syntax)}
		info, why := api.loopback_reference(args[1])
		if why != "" {return loopback_error(machine, why)}
		if machine {
			data, _ := api.reply(info)
			fmt.println(string(data))
		} else {
			fmt.printf("Wrote %s · 7 s stereo at 48 kHz · peak −30 dBFS\n", info.path)
			fmt.println(
				"Feedback risk. Disconnect headphones and speakers. Turn off direct and software input monitoring. Start with low line levels.",
			)
			fmt.println(
				"Use a fresh project at frame zero with one bar of count-in. Measure the original Take WAV.",
			)
		}
		return 0
	}
	if args[0] != "measure" {return usage(machine, syntax)}
	channel := 0
	offset: Maybe(int)
	for key, value in options {
		switch key {
		case "offset":
			n := value.(i64)
			if n < -pref.MAX_RECORDING_OFFSET || n > pref.MAX_RECORDING_OFFSET {
				return usage(machine, "expected --offset -48000..48000")
			}
			offset = int(n)
		case "channel":
			channel = int(value.(i64))
			if channel != 1 && channel != 2 {return usage(machine, "expected --channel 1 or 2")}
		case:
			return usage(machine, syntax)
		}
	}
	report, why := api.measure_loopback(args[1], channel, offset)
	if why != "" {return loopback_error(machine, why)}
	if machine {
		data, _ := api.reply(report)
		fmt.println(string(data))
		return 0
	}
	for row in report.channels {
		fmt.printf(
			"Output %d → WAV %d   %d frames (%.3f ms)   spread %d   minimum correlation %.3f%s\n",
			row.output_channel,
			row.input_channel,
			row.delay_frames,
			f64(row.delay_frames) / 48,
			row.spread_frames,
			row.min_correlation,
			"   INVERTED POLARITY" if row.inverted else "",
		)
	}
	if residual, ok := report.placed_error_frames.?; ok {
		fmt.printf("Placement error at supplied offset   %d frames (positive is late)\n", residual)
	}
	fmt.printf(
		"Recommended recording_offset_frames   %d   ·   settings unchanged\n",
		report.recommended_offset_frames,
	)
	return 0
}
