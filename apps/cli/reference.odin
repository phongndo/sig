package main

import "../../src/api"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

reference_command :: proc(args: []string, options: json.Object, machine: bool) -> int {
	syntax :: "use sig reference SOURCE DEST [--bpm BPM] [--linear] with a local WAV, MP3 or FLAC file"
	if len(args) != 2 || args[0] == "" || args[1] == "" {return usage(machine, syntax)}
	tempo := 120_000
	for key, value in options {
		if key == "linear" {continue}
		if key != "bpm" {return usage(machine, syntax)}
		tempo = api.parse_tempo_milli(value.(string) or_else "")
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
