package api

import "../audio"
import "../files"
import "../model"
import "core:encoding/json"
import "core:fmt"

@(private)
write_stems :: proc(
	p: ^model.Project,
	revision: int,
	root: string,
	obj: json.Object,
	origin: string,
) -> (
	[]byte,
	bool,
) {
	output, _ := obj["output"].(string)
	if output == "" {return failure("invalid", "output is required", revision)}
	tap: audio.Stem_Tap
	switch obj["tap"].(string) or_else "source" {
	case "source":
		tap = .Source
	case "pre-master":
		tap = .Pre_Master
	case:
		return failure("invalid", "tap must be source or pre-master", revision)
	}
	rate := number(obj, "rate", 48000)
	if rate < 8000 || rate > 192000 {
		return failure("invalid", "rate must be 8000..192000 Hz", revision)
	}
	start, end := number(obj, "start_tick", 0), number(obj, "end_tick", 0)
	if "start_tick" in obj || "end_tick" in obj {
		if "start_tick" not_in obj || end <= start || end > model.MAX_TICK {
			return failure(
				"invalid",
				"supply start_tick and a later end_tick within the arrangement",
				revision,
			)
		}
	}

	dir := files.INVALID
	defer files.close(dir)
	display_output := output
	if origin == "desktop" {
		dir = files.subdir(root, "renders")
		if !model.valid_id(output) || dir < 0 {
			return failure(
				"denied",
				"expected a lowercase directory ID in the project's renders directory",
				revision,
			)
		}
		display_output = fmt.aprintf("renders/%s", output)
	} else if _, _, valid := audio.split_stem_dir(output); !valid {
		return failure("invalid", "output must be a new directory path", revision)
	}

	report, err := audio.stems(p, root, output, rate, start, end, dir, tap, revision)
	if err != "" {return failure("audio", err, revision)}
	if report.manifest != nil {
		return reply(struct {
			ok:               bool,
			output, manifest: string,
			using _:          audio.Stem_Manifest,
		}{true, display_output, audio.STEM_MANIFEST, report.manifest^})
	}

	names := make([]string, len(p.tracks))
	for track, i in p.tracks {
		names[i] = fmt.aprintf("%s.wav", track.id)
	}
	return reply(struct {
		ok:         bool,
		revision:   int,
		output:     string,
		tracks:     int,
		frames:     int,
		rate:       int,
		start_tick: int,
		end_tick:   int,
		files:      []string,
	} {
		true,
		revision,
		display_output,
		report.tracks,
		report.frames,
		report.rate,
		start,
		end,
		names,
	})
}
