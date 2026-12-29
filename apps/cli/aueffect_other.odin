#+build linux, windows
// Non-macOS Audio Unit CLI stub reporting honest platform unavailability.
package main

import "../../src/api"
import "core:encoding/json"
import "core:fmt"

au_command :: proc(args: []string, options: json.Object, machine: bool) -> int {
	if len(args) == 0 {
		return usage(
			machine,
			"use sig au list | inspect MFR SUB | bounce MFR SUB SRC --output DST",
		)
	}
	switch args[0] {
	case "list":
		if len(args) != 1 || len(options) != 0 {
			return usage(machine, "use sig au list [--json]")
		}
	case "inspect":
		if len(args) != 3 || len(options) != 0 {
			return usage(machine, "use sig au inspect MANUFACTURER SUBTYPE [--json]")
		}
	case "bounce":
		if len(args) != 4 {
			return usage(
				machine,
				"use sig au bounce MANUFACTURER SUBTYPE SOURCE.wav --output DEST.wav [--set ID=VALUE,...]",
			)
		}
		for k in options {
			if k != "output" && k != "set" {
				return usage(machine, fmt.aprintf("unexpected option --%s for au bounce", k))
			}
		}
		if dest, ok := options["output"].(string); !ok || dest == "" || args[3] == "" {
			return usage(machine, "au bounce requires SOURCE.wav and --output DEST.wav")
		}
	case:
		return usage(machine, fmt.aprintf("unknown au subcommand %q", args[0]))
	}

	msg := "Audio Units are only available on macOS"
	if machine {
		data, _ := api.failure("unsupported", msg)
		fmt.println(string(data))
	} else {
		fmt.eprintf("sig: %s\n", msg)
	}
	return 1
}
