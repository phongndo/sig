#+feature dynamic-literals
package main

import "../../src/api"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

@(private = "file")
MIXER_USAGE :: "use sig mixer list | mute|solo TRACK on|off | set TRACK [--gain DB] [--pan PAN] | bus TRACK --id ID [--name NAME] | output TRACK DEST|@master | send TRACK DEST [--gain DB] | remove-send TRACK DEST"

@(private = "file")
Mixer_Send_View :: struct {
	output:  string,
	gain_db: f64,
}

@(private = "file")
Mixer_Track_View :: struct {
	id, name:                     string,
	gain_db, pan, output_gain_db: f64,
	muted, solo:                  bool,
	output:                       string,
	sends:                        []Mixer_Send_View,
}

// Execute `sig mixer ...` subcommands. `args` is pos[1:] after `mixer`.
// `--gain` and `--pan` arrive as JSON strings in `options`; `--expected-revision` as i64.
mixer_command :: proc(args: []string, options: json.Object, root: string, machine: bool) -> int {
	if len(args) == 0 {return usage(machine, MIXER_USAGE)}
	opts := options

	expected: Maybe(int)
	if v, has_rev := opts["expected-revision"]; has_rev {
		n, ok := v.(i64)
		if !ok || n < 0 {return usage(machine, "expected-revision must be >= 0")}
		expected = int(n)
		delete_key(&opts, "expected-revision")
	}

	sub := args[0]
	switch sub {
	case "list":
		if len(args) != 1 || len(opts) > 0 || expected != nil {
			return usage(machine, "use sig mixer list")
		}
		return mixer_list(root, machine)

	case "mute", "solo":
		if len(args) != 3 || len(opts) > 0 || (args[2] != "on" && args[2] != "off") {
			return usage(machine, "use sig mixer mute|solo TRACK on|off")
		}
		cmd := json.Object {
			"op"    = "mixer.mute" if sub == "mute" else "mixer.solo",
			"track" = args[1],
			"value" = args[2] == "on",
		}
		return mixer_apply(root, cmd, expected, machine)

	case "set":
		if len(args) !=
		   2 {return usage(machine, "use sig mixer set TRACK [--gain DB] [--pan PAN]")}
		gain, has_gain, g_ok := mixer_take_float(&opts, "gain")
		if !g_ok {return usage(machine, "expected a finite number after --gain")}
		pan, has_pan, p_ok := mixer_take_float(&opts, "pan")
		if !p_ok {return usage(machine, "expected a finite number after --pan")}
		if len(opts) > 0 {return usage(machine, "unexpected option for mixer set")}
		if !has_gain && !has_pan {
			return usage(machine, "mixer set requires --gain, --pan or both")
		}
		if has_gain && !(gain >= -120 && gain <= 12) {
			return usage(machine, "gain must be -120..12 dB")
		}
		if has_pan && !(pan >= -1 && pan <= 1) {
			return usage(machine, "pan must be -1..1")
		}
		if !has_gain || !has_pan {
			h, err := api.head(root)
			if err != "" {return mixer_project_error(machine, err)}
			if rev, has_exp := expected.?; has_exp && rev != h.revision {
				return mixer_conflict_error(
					machine,
					fmt.aprintf("expected revision %d, found %d", rev, h.revision),
					h.revision,
				)
			}
			found := false
			for t in h.project.tracks {
				if t.id != args[1] {continue}
				if !has_gain {gain = t.gain_db}
				if !has_pan {pan = t.pan}
				found = true
				break
			}
			if !found {return mixer_invalid_error(machine, "unknown track", h.revision)}
			if expected == nil {expected = h.revision}
		}
		cmd := json.Object {
			"op"      = "mixer.set",
			"track"   = args[1],
			"gain_db" = 0.0 if gain == 0 else gain,
			"pan"     = 0.0 if pan == 0 else pan,
		}
		return mixer_apply(root, cmd, expected, machine)

	case "bus":
		id, has_id := opts["id"].(string)
		name := id
		if raw, has_name := opts["name"]; has_name {name, _ = raw.(string)}
		delete_key(&opts, "id")
		delete_key(&opts, "name")
		if len(args) != 2 || !has_id || len(opts) > 0 {
			return usage(machine, "use sig mixer bus TRACK --id ID [--name NAME]")
		}
		h, err := api.head(root)
		if err != "" {return mixer_project_error(machine, err)}
		if rev, ok := expected.?; ok && rev != h.revision {
			return mixer_conflict_error(
				machine,
				fmt.aprintf("expected revision %d, found %d", rev, h.revision),
				h.revision,
			)
		}
		data, why := api.bus_batch(h.project, h.revision, args[1], id, name)
		if why != "" {return mixer_invalid_error(machine, why, h.revision)}
		return execute(root, "apply", data, machine)

	case "output":
		if len(args) != 3 || len(opts) > 0 {
			return usage(machine, "use sig mixer output TRACK DEST|@master")
		}
		dest := args[2]
		if dest == "@master" {
			dest = ""
		} else if strings.has_prefix(dest, "@") {
			return usage(machine, "use a track ID or @master for mixer output")
		}
		cmd := json.Object {
			"op"     = "mixer.route",
			"track"  = args[1],
			"output" = dest,
		}
		return mixer_apply(root, cmd, expected, machine)

	case "send":
		if len(args) != 3 {return usage(machine, "use sig mixer send TRACK DEST [--gain DB]")}
		gain, has_gain, g_ok := mixer_take_float(&opts, "gain")
		if !g_ok {return usage(machine, "expected a finite number after --gain")}
		if len(opts) > 0 {return usage(machine, "unexpected option for mixer send")}
		if !has_gain {gain = -12.0}
		if !(gain >= -120 && gain <= 0) {
			return usage(machine, "send gain must be -120..0 dB")
		}
		cmd := json.Object {
			"op"      = "mixer.send",
			"track"   = args[1],
			"output"  = args[2],
			"gain_db" = 0.0 if gain == 0 else gain,
		}
		return mixer_apply(root, cmd, expected, machine)

	case "remove-send":
		if len(args) != 3 || len(opts) > 0 {
			return usage(machine, "use sig mixer remove-send TRACK DEST")
		}
		cmd := json.Object {
			"op"     = "mixer.remove_send",
			"track"  = args[1],
			"output" = args[2],
		}
		return mixer_apply(root, cmd, expected, machine)
	}

	return usage(machine, MIXER_USAGE)
}

@(private = "file")
mixer_take_float :: proc(opts: ^json.Object, key: string) -> (val: f64, present: bool, ok: bool) {
	raw, exists := opts^[key]
	if !exists {return 0, false, true}
	delete_key(opts, key)
	s, is_str := raw.(string)
	if !is_str || len(s) == 0 || len(s) > 32 || strings.trim_space(s) != s {
		return 0, true, false
	}
	v, parsed := strconv.parse_f64(s)
	if !parsed || math.is_nan(v) || math.is_inf(v, 0) {return 0, true, false}
	return v, true, true
}

@(private = "file")
mixer_apply :: proc(root: string, cmd: json.Object, expected: Maybe(int), machine: bool) -> int {
	batch := json.Object {
		"version"  = i64(1),
		"commands" = json.Array{cmd},
	}
	if rev, ok := expected.?; ok {batch["expected_revision"] = i64(rev)}
	encoded, err := json.unparse(batch)
	if err != nil {return usage(machine, "cannot encode mixer command")}
	return execute(root, "apply", transmute([]byte)encoded, machine)
}

@(private = "file")
mixer_project_error :: proc(machine: bool, msg: string) -> int {
	if machine {
		data, _ := api.failure("project", msg)
		fmt.println(string(data))
	} else {
		fmt.eprintf("sig: %s\n", msg)
	}
	return 1
}

@(private = "file")
mixer_invalid_error :: proc(machine: bool, msg: string, rev: int) -> int {
	if machine {
		data, _ := api.failure("invalid", msg, rev)
		fmt.println(string(data))
	} else {
		fmt.eprintf("sig: %s\n", msg)
	}
	return 2
}

@(private = "file")
mixer_conflict_error :: proc(machine: bool, msg: string, rev: int) -> int {
	if machine {
		data, _ := api.failure("conflict", msg, rev)
		fmt.println(string(data))
	} else {
		fmt.eprintf("sig: %s\n", msg)
	}
	return 3
}

@(private = "file")
mixer_list :: proc(root: string, machine: bool) -> int {
	h, err := api.head(root)
	if err != "" {return mixer_project_error(machine, err)}

	views := make([]Mixer_Track_View, len(h.project.tracks))
	for t, i in h.project.tracks {
		output := "@master"
		sends := make([dynamic]Mixer_Send_View, 0)
		for r in h.project.routes {
			if r.source != t.id {continue}
			if r.send {
				append(&sends, Mixer_Send_View{output = r.destination, gain_db = r.gain_db})
			} else if r.destination != "" {
				output = r.destination
			}
		}
		sends_slice := sends[:] if len(sends) > 0 else make([]Mixer_Send_View, 0)
		views[i] = {
			id             = t.id,
			name           = t.name,
			gain_db        = t.gain_db,
			output_gain_db = t.output_gain_db,
			pan            = t.pan,
			muted          = t.muted,
			solo           = t.solo,
			output         = output,
			sends          = sends_slice,
		}
	}

	if machine {
		data, _ := api.reply(struct {
			ok:       bool,
			revision: int,
			tracks:   []Mixer_Track_View,
		}{true, h.revision, views})
		fmt.println(string(data))
		return 0
	}

	fmt.printf("Mixer · %s · revision %d · %d tracks\n", h.project.name, h.revision, len(views))
	if len(views) == 0 {
		fmt.println("  (no tracks)")
		return 0
	}
	headers := [7]string{"ID", "GAIN", "PAN", "STATE", "OUTPUT", "SENDS", "NAME"}
	numeric := [7]bool{false, true, true, false, false, false, false}
	widths: [7]int
	for h_lbl, c in headers {widths[c] = len(h_lbl)}
	rows := make([][7]string, len(views))
	for v, i in views {
		state := "-"
		if v.muted &&
		   v.solo {state = "MS"} else if v.muted {state = "M"} else if v.solo {state = "S"}
		sends_str := "-"
		if len(v.sends) > 0 {
			b := strings.builder_make()
			for s, si in v.sends {
				if si > 0 {strings.write_string(&b, ", ")}
				fmt.sbprintf(&b, "%s (%.1f)", s.output, s.gain_db)
			}
			sends_str = strings.to_string(b)
		}
		rows[i] = {
			v.id,
			fmt.aprintf("%.1f", v.gain_db),
			fmt.aprintf("%.2f", v.pan),
			state,
			fmt.aprintf("%s (%.1f)", v.output, v.output_gain_db) if v.output_gain_db != 0 else v.output,
			sends_str,
			v.name,
		}
		for cell, c in rows[i] {
			w := utf8.rune_count_in_string(cell)
			if w > widths[c] {widths[c] = w}
		}
	}
	mixer_print_row(headers[:], widths[:], numeric[:])
	for &row in rows {mixer_print_row(row[:], widths[:], numeric[:])}
	return 0
}

@(private = "file")
mixer_print_row :: proc(values: []string, widths: []int, numeric: []bool) {
	fmt.print("  ")
	for v, c in values {
		if c > 0 {fmt.print("  ")}
		pad := max(0, widths[c] - utf8.rune_count_in_string(v))
		if numeric[c] {
			for _ in 0 ..< pad {fmt.print(" ")}
			fmt.print(v)
		} else {
			fmt.print(v)
			if c + 1 < len(values) {
				for _ in 0 ..< pad {fmt.print(" ")}
			}
		}
	}
	fmt.println()
}
