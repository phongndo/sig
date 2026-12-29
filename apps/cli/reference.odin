package main

import "../../src/api"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

// Parse a decimal tempo exactly in the project's thousandths of a BPM.
parse_tempo_milli :: proc(s: string) -> int {
	if len(s) < 1 || len(s) > 7 {return 0}
	whole, fraction, scale := 0, 0, 0
	for c, i in s {
		if c == '.' && scale == 0 && i > 0 && i + 1 < len(s) {
			scale = 1000
			continue
		}
		if c < '0' || c > '9' {return 0}
		digit := int(c - '0')
		if scale == 0 {
			whole = whole * 10 + digit
		} else {
			scale /= 10
			if scale == 0 {return 0}
			fraction += digit * scale
		}
	}
	return whole * 1000 + fraction
}

reference_command :: proc(args: []string, options: json.Object, machine: bool) -> int {
	syntax :: "use sig reference SOURCE DEST [--bpm BPM] [--linear] with a local WAV, MP3 or FLAC file"
	if len(args) != 2 || args[0] == "" || args[1] == "" {return usage(machine, syntax)}
	tempo := 120_000
	for key, value in options {
		if key == "linear" {continue}
		if key != "bpm" {return usage(machine, syntax)}
		tempo = parse_tempo_milli(value.(string) or_else "")
		if tempo < 20_000 ||
		   tempo >
			   400_000 {return usage(machine, "expected 20 to 400 BPM with up to three decimal places")}
	}
	path := args[1]
	if !strings.has_suffix(path, ".sigproj") {path = fmt.aprintf("%s.sigproj", path)}
	info: api.Reference_Info
	if err := api.reference(args[0], path, tempo, &info, linear = "linear" in options); err != "" {
		if machine {
			data, _ := api.failure("project", err)
			fmt.println(string(data))
		} else {fmt.eprintf("sig: %s\n", err)}
		return 1
	}
	if machine {
		data, _ := api.reply(info)
		fmt.println(string(data))
	} else {
		fmt.printf(
			"Created %s   %d frames at %d Hz   %.3f BPM\n",
			path,
			info.frames,
			info.rate,
			f64(tempo) / 1000,
		)
	}
	return 0
}
