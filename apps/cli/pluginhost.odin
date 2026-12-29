// Local-only adapter. Each explicit command owns one trusted native instance
// in this CLI process, separate from the DAW and its audio callback.
package main

import "../../src/api"
import "../../src/files"
import host "../../src/pluginhost"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

plugin_command :: proc(
	format: string,
	args: []string,
	options: json.Object,
	root: string,
	machine: bool,
) -> int {
	if len(args) < 2 ||
	   len(args) > 3 ||
	   args[1] == "" ||
	   (args[0] != "inspect" && args[0] != "bounce" && args[0] != "save-state") {
		return usage(
			machine,
			fmt.aprintf(
				"use sig %s inspect PLUGIN, save-state PLUGIN --output FILE or bounce PLUGIN [SOURCE.wav] --output FILE.wav",
				format,
			),
		)
	}
	inspect := args[0] == "inspect"
	save := args[0] == "save-state"
	preset, selected := options["preset"].(string)
	track, printing := options["track"].(string)
	lane, instrument := options["lane"].(string)
	freeze := "freeze" in options
	if freeze &&
	   (!printing ||
			   !instrument ||
			   !selected ||
			   "set" in options ||
			   "output" in options ||
			   "in-mix" in options ||
			   "rate" in options ||
			   "state" in options) {
		return usage(
			machine,
			"--freeze uses --track, --lane and the linked --preset at 48 kHz, without overrides or an output path",
		)
	}
	if instrument && lane == "" {return usage(machine, "expected --lane MIDI_SOUND_ID")}
	if printing {
		if inspect ||
		   save ||
		   track == "" ||
		   len(args) != 2 ||
		   "notes" in options ||
		   "score" in options {
			return usage(machine, "--track ID is a separate bounce input")
		}
		if root == "" || "expected-revision" not_in options {
			return usage(
				machine,
				"--track requires --project DIR.sigproj and --expected-revision N",
			)
		}
	} else if selected != (root != "") {
		return usage(machine, "use --preset ID with --project DIR.sigproj")
	}
	if selected && preset == "" {return usage(machine, "expected a preset ID")}
	if selected && "state" in options {return usage(machine, "choose either --preset or --state")}
	for key in options {
		if (selected || printing) && key == "expected-revision" {continue}
		if freeze && key == "freeze" {continue}
		if selected && key == "preset" ||
		   printing && (key == "track" || key == "lane" || key == "in-mix") {continue}
		if key == "plugin-id" || key == "state" {continue}
		if !inspect && (key == "set" || key == "output") {continue}
		if !inspect && !save && (key == "notes" || key == "score" || key == "rate") {continue}
		return usage(machine, fmt.aprintf("unexpected --%s for %s %s", key, format, args[0]))
	}
	req := host.Request {
		format = format,
		path   = args[1],
		track  = track,
		lane   = lane,
		in_mix = "in-mix" in options,
	}
	req.id, _ = options["plugin-id"].(string)
	keep: api.Validated
	if selected || printing {
		expected: Maybe(int)
		if rev, guarded := options["expected-revision"].(i64); guarded {
			if rev < 0 {return usage(machine, "expected a nonnegative revision")}
			expected = int(rev)
		}
		if code := plugin_project(&req, root, preset, expected, machine, &keep);
		   code != 0 {return code}
	}
	if state, ok := options["state"].(string); ok {
		req.state = state
	}
	if inspect {
		if len(args) != 2 {return usage(machine, "inspect accepts one trusted plug-in path")}
		inst, err := host.open(format, req.path, req.id, req.state)
		if err != "" {return plugin_failure(machine, err)}
		defer host.close(inst)
		info := &inst.info
		if machine {return plugin_json(info^)}
		fmt.printf("%s · %s (%s) · %s\n", info.format, info.name, info.id, info.vendor)
		if info.state_kind !=
		   "" {fmt.printf("  Restored %s state · %d saved controls\n", info.state_kind, info.state_controls)}
		if len(info.classes) > 1 {
			fmt.println("  Choose with --plugin-id")
			for c in info.classes {fmt.printf("    %s  %s\n", c.id, c.name)}
		}
		fmt.printf(
			"  Stereo input %t · Note input %t · %d parameters\n",
			info.has_audio_input,
			info.has_note_input,
			info.parameter_count,
		)
		for p in info.parameters {
			fmt.printf(
				"    [%d] %-24s %g  [%g..%g]  default %g%s\n",
				p.id,
				p.name,
				p.value,
				p.min,
				p.max,
				p.default_value,
				"" if p.writable else "  read-only",
			)
		}
		return 0
	}
	req.output, _ = options["output"].(string)
	if freeze {
		if _, why := api.lane_source(req.project, track, lane, preset); why != "" {
			return plugin_failure(machine, why, "invalid", req.revision)
		}
		// Only the temporary writer in this project directory is used.
		// Its placeholder leaf is never committed or opened by path.
		req.output = fmt.aprintf("%s/print.wav", root)
		req.rate, req.freeze = api.LANE_RATE, true
	} else if req.output == "" {return usage(machine, "--output FILE is required")}
	if save {
		if len(args) != 2 {return usage(machine, "save-state accepts one trusted plug-in path")}
	} else if len(args) == 3 {
		req.source = args[2]
		if req.source == "" || "notes" in options || "score" in options || "rate" in options {
			return usage(machine, "choose a source WAV, --score or --notes")
		}
	} else if "score" in options {
		if "notes" in options {return usage(machine, "choose --score or --notes")}
		req.score, _ = options["score"].(string)
	} else if !printing {
		raw, _ := options["notes"].(string)
		parts := strings.split_n(raw, ",", host.MAX_NOTES + 1)
		if len(parts) == 0 ||
		   len(parts) > host.MAX_NOTES {return usage(machine, "expected 1 to 32768 notes")}
		req.notes = make([]host.Note, len(parts))
		for part, i in parts {
			fields := strings.split_n(part, ":", 5)
			if len(fields) !=
			   4 {return usage(machine, "expected --notes KEY:VELOCITY:START_MS:DURATION_MS,...")}
			values: [4]int
			for field, j in fields {
				n, ok := plugin_uint(field)
				if !ok {return usage(machine, "expected unsigned decimal note fields")}
				values[j] = int(n)
			}
			req.notes[i] = {values[0], values[1], values[2], values[3]}
		}
	}
	if hz, ok := options["rate"].(i64); ok {
		if hz < 8000 || hz > 192000 {return usage(machine, "expected --rate 8000..192000")}
		req.rate = int(hz)
	}
	if raw, ok := options["set"].(string); ok {
		parts := strings.split_n(raw, ",", host.MAX_SETTINGS + 1)
		if len(parts) == 0 ||
		   len(parts) > host.MAX_SETTINGS {return usage(machine, "expected 1 to 512 settings")}
		req.settings = make([]host.Setting, len(parts))
		seen := make(map[u32]bool)
		for part, i in parts {
			eq := strings.index_byte(part, '=')
			if eq <= 0 ||
			   eq == len(part) - 1 {return usage(machine, "expected --set ID=VALUE,...")}
			id, valid := plugin_uint(part[:eq])
			if !valid || id in seen {return usage(machine, "invalid or duplicate parameter ID")}
			seen[id] = true
			value, parsed := strconv.parse_f64(part[eq + 1:])
			if !parsed ||
			   math.is_nan(value) ||
			   math.is_inf(value) {return usage(machine, "invalid parameter value")}
			req.settings[i] = {id, value}
		}
	}
	if save {
		inst, err := host.open(format, req.path, req.id, req.state)
		if err != "" {return plugin_failure(machine, err)}
		defer host.close(inst)
		report, why := host.save_state(inst, req.settings, req.output)
		if why != "" {return plugin_failure(machine, why)}
		if machine {return plugin_json(report)}
		fmt.printf(
			"Saved %s · %s state · %d controls · %s\n",
			report.output,
			report.state_kind,
			report.state_controls,
			report.id,
		)
		return 0
	}
	writer: files.Writer
	defer files.discard(&writer)
	rep, err := host.stage_bounce(req, &writer)
	if err != "" {return plugin_failure(machine, err, "audio", req.revision if printing else -1)}
	if freeze {
		if rep.sample_rate != api.LANE_RATE ||
		   rep.tap != "pre-fader" ||
		   rep.rendered_frames < 1 ||
		   rep.rendered_frames > api.LANE_MAX_FRAMES {
			return plugin_failure(
				machine,
				"freeze requires a 48 kHz print up to ten minutes",
				"audio",
				req.revision,
			)
		}
		if rep.clipped_frames > 0 {
			return plugin_failure(
				machine,
				fmt.aprintf("%d clipped frames. Reduce instrument gain.", rep.clipped_frames),
				"audio",
				req.revision,
			)
		}
		r, stamp, ok := files.borrow_staged(&writer, 44 + rep.rendered_frames * 4)
		if !ok {return plugin_failure(machine, "cannot inspect staged print", "io", req.revision)}
		args := make(json.Object)
		args["track"], args["sample"], args["preset"], args["expected_revision"] =
			track, lane, preset, i64(req.revision)
		result, success := api.call_object(
			root,
			"lane_freeze",
			args,
			"cli",
			{take_stamp = &stamp, staged_lane = &r},
			previous = &keep,
		)
		return show_response("lane_freeze", result, success, machine)
	}
	if code := publish_bounce(&writer, root, keep.manifest, machine); code != 0 {return code}
	if machine {return plugin_json(rep)}
	if instrument {
		fmt.printf(
			"Track %s · lane %s · %s · revision %d\n",
			rep.track,
			rep.lane,
			rep.tap,
			rep.revision,
		)
	} else if printing {
		fmt.printf("Track %s · post-fader · revision %d\n", rep.track, rep.revision)
	}
	if req.in_mix {
		fmt.printf(
			"Full mix · compensated %d frames · added tail %d frames\n",
			rep.mix_latency_frames.(int),
			rep.mix_tail_frames.(int),
		)
	}
	fmt.printf(
		"Bounced %s via %s · %d Hz · %d frames · latency %d · tail %d%s · peak %.4f · %d clipped\n",
		rep.output,
		rep.id,
		rep.sample_rate,
		rep.rendered_frames,
		rep.latency_frames,
		rep.tail_frames,
		" (capped)" if rep.tail_capped else "",
		rep.peak,
		rep.clipped_frames,
	)
	return 0
}

// The render never holds the project lock. At publication compare the
// captured manifest bytes as well as the revision, including manual edits.
@(private = "file")
publish_bounce :: proc(
	writer: ^files.Writer,
	root: string,
	manifest: []byte,
	machine: bool,
) -> int {
	fd := files.INVALID
	defer files.close(fd)
	if len(manifest) != 0 {
		why: string
		fd, why = files.acquire(root)
		if why ==
		   "busy" {return plugin_failure(machine, "another writer holds the project lock, retry", "busy")}
		if why != "" {return plugin_failure(machine, why, "project")}
		current, issue := files.read_leaf(fd, "project.json", len(manifest))
		if issue != "" || string(current) != string(manifest) {
			return plugin_failure(machine, "project changed during track bounce", "conflict")
		}
	}
	if why := files.commit(writer); why != "" {return plugin_failure(machine, why, "io")}
	return 0
}

// Capture one immutable record at the requested revision. Only the local
// user supplies a binary path. The host checks the requested class and
// format against the captured bytes before entering any native module.
@(private = "file")
plugin_project :: proc(
	req: ^host.Request,
	root, id: string,
	expected: Maybe(int),
	machine: bool,
	keep: ^api.Validated,
) -> int {
	head, err := api.head(root, keep if req.track != "" else nil)
	revision := head.revision
	if err != "" {return plugin_failure(machine, err, "project")}
	if wanted, guarded := expected.?; guarded && wanted != revision {
		msg := fmt.aprintf("expected revision %d, found %d", wanted, revision)
		return plugin_failure(machine, msg, "conflict", revision)
	}
	if req.track != "" {
		req.root, req.project, req.revision = root, head.project, revision
		if id == "" {return 0}
	}
	for preset in head.project.plugin_presets {
		if preset.id != id {continue}
		data, why := api.read_preset(root, preset)
		if why != "" {return plugin_failure(machine, why, "asset", revision)}
		req.state = data
		return 0
	}
	return plugin_failure(machine, "unknown plug-in preset", "invalid", revision)
}

@(private = "file")
plugin_uint :: proc(s: string) -> (u32, bool) {
	if len(s) == 0 || len(s) > 10 {return 0, false}
	for c in s {if c < '0' || c > '9' {return 0, false}}
	n, ok := strconv.parse_u64_of_base(s, 10)
	return u32(n), ok && n <= u64(max(u32))
}

@(private = "file")
plugin_json :: proc(v: any) -> int {
	data, err := json.marshal(v, {sort_maps_by_key = true})
	if err != nil {return plugin_failure(true, "cannot encode plug-in response")}
	fmt.println(string(data))
	return 0
}

@(private = "file")
plugin_failure :: proc(machine: bool, err: string, code := "audio", revision := -1) -> int {
	if machine {
		data, _ := api.failure(code, err, revision)
		fmt.println(string(data))
	} else {
		fmt.eprintf("sig: %s\n", err)
	}
	if code == "conflict" {return 3}
	if code == "invalid" {return 2}
	return 1
}
