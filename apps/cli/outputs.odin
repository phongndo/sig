#+feature dynamic-literals
package main

import "../../src/api"
import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"

@(private = "file")
Output_Target :: struct {
	output:  string,
	gain_db: f64,
	primary: bool,
}

// Lower the whole fan-out to a single ordinary edit batch. The level belongs
// to the destination, even when its role changes from main to send or back.
@(private = "file")
output_plan :: proc(h: ^api.Head, source, spec: string) -> ([]Output_Target, json.Array, string) {
	p := h.project
	names := make(map[string]bool, len(p.tracks))
	main := "@master"
	levels := make(map[string]f64, len(p.tracks))
	gain := 0.0
	for track in p.tracks {
		names[track.id] = true
		if track.id == source {gain = track.output_gain_db}
	}
	if source not_in names {return nil, nil, "unknown source track"}
	for r in p.routes {
		if r.source != source {continue}
		if r.send {levels[r.destination] = r.gain_db} else {main = r.destination}
	}
	levels[main] = gain

	// At most one output for each other track and one for the master.
	parts := strings.split_n(spec, ",", len(p.tracks) + 1)
	if len(parts) == 0 ||
	   len(parts) > len(p.tracks) {return nil, nil, "expected a list of distinct outputs"}
	requested := make(map[string]bool, len(parts))
	dest := make([]Output_Target, len(parts))
	primary := 0
	for part, i in parts {
		id := part
		colon := strings.index_byte(part, ':')
		if colon >= 0 {id = part[:colon]}
		if id ==
		   "@master" {primary = i} else if id not_in names {return nil, nil, "unknown output track"}
		if id == source {return nil, nil, "cannot route a track to itself"}
		if id in requested {return nil, nil, "duplicate output"}
		requested[id] = true
		db := levels[id]
		if colon >= 0 {
			raw := part[colon + 1:]
			if raw == "" ||
			   len(raw) > 32 ||
			   strings.trim_space(raw) != raw {return nil, nil, "invalid output gain"}
			value, ok := strconv.parse_f64(raw)
			if !ok ||
			   !(value >= -120 && value <= 0) {return nil, nil, "output gain must be -120..0 dB"}
			db = value if value != 0 else 0.0
		}
		dest[i] = {id, db, false}
	}
	for i := primary; i > 0; i -= 1 {dest[i], dest[i - 1] = dest[i - 1], dest[i]}
	dest[0].primary = true

	cmds: json.Array
	for r in p.routes {
		if r.source == source &&
		   r.send &&
		   (r.destination not_in requested || r.destination == dest[0].output) {
			append(
				&cmds,
				json.Object {
					"op" = "mixer.remove_send",
					"track" = source,
					"output" = r.destination,
				},
			)
		}
	}
	if dest[0].output != main {
		append(
			&cmds,
			json.Object {
				"op" = "mixer.route",
				"track" = source,
				"output" = "" if dest[0].output == "@master" else dest[0].output,
			},
		)
	}
	if dest[0].gain_db != gain {
		append(
			&cmds,
			json.Object{"op" = "mixer.output_gain", "track" = source, "gain_db" = dest[0].gain_db},
		)
	}
	for target in dest[1:] {
		if old, exists := levels[target.output];
		   exists && target.output != main && old == target.gain_db {continue}
		append(
			&cmds,
			json.Object {
				"op" = "mixer.send",
				"track" = source,
				"output" = target.output,
				"gain_db" = target.gain_db,
			},
		)
	}
	return dest, cmds, ""
}

@(private = "file")
outputs_error :: proc(machine: bool, code, msg: string, revision: int) -> int {
	if machine {
		data, _ := api.failure(code, msg, revision)
		fmt.println(string(data))
	} else {fmt.eprintf("sig: %s\n", msg)}
	switch code {
	case "invalid":
		return 2
	case "conflict", "busy":
		return 3
	}
	return 1
}

mixer_outputs :: proc(args: []string, opts: json.Object, root: string, machine: bool) -> int {
	if len(args) !=
	   3 {return usage(machine, "use sig mixer outputs TRACK DEST[:DB],... [--dry-run] [--expected-revision N]")}
	for k in opts {
		if k != "dry-run" &&
		   k != "expected-revision" {return usage(machine, "unexpected option for mixer outputs")}
	}
	h, why := api.head(root)
	if why != "" {return outputs_error(machine, "project", why, -1)}
	if rev, provided := opts["expected-revision"].(i64); provided && rev != i64(h.revision) {
		return outputs_error(
			machine,
			"conflict",
			fmt.aprintf("expected revision %d, found %d", rev, h.revision),
			h.revision,
		)
	}
	track := args[1]
	dest, cmds, problem := output_plan(&h, track, args[2])
	if problem != "" {return outputs_error(machine, "invalid", problem, h.revision)}
	dry, _ := opts["dry-run"].(bool)
	rev := h.revision
	// Repeating the same assignment leaves the revision and undo stack untouched.
	if len(cmds) > 0 {
		batch := json.Object {
			"version"           = i64(1),
			"expected_revision" = i64(h.revision),
			"dry_run"           = dry,
			"commands"          = cmds,
		}
		encoded, encode_err := json.unparse(batch)
		if encode_err != nil {return usage(machine, "cannot encode mixer outputs")}
		data, ok := api.call(root, "apply", transmute([]byte)encoded, "cli")
		result, parse_err := json.parse(data, .JSON, true)
		if parse_err !=
		   nil {return outputs_error(machine, "internal", "invalid mixer response", -1)}
		obj := result.(json.Object)
		rev = int(obj["revision"].(i64))
		if !ok {
			failure := obj["error"].(json.Object)
			return outputs_error(
				machine,
				failure["code"].(string),
				failure["message"].(string),
				rev,
			)
		}
	}
	if machine {
		data, _ := api.reply(struct {
				ok:                        bool,
				revision, commands:        int,
				dry_run:                   bool,
				origin, request_id, track: string,
				outputs:                   []Output_Target,
			}{true, rev, len(cmds), dry, "cli", "", track, dest})
		fmt.println(string(data))
	} else {
		status := "Validated only" if dry else "Unchanged" if len(cmds) == 0 else "Saved"
		fmt.printf("%s · %s · revision %d\n", status, track, rev)
		for target in dest {
			fmt.printf(
				"  %s  %s  %g dB\n",
				"Main" if target.primary else "Send",
				target.output,
				target.gain_db,
			)
		}
	}
	return 0
}
