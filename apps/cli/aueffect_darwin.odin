// macOS Audio Unit v2 effect CLI commands (`sig au list|inspect|bounce`).
// Registry listing reads metadata only; plugin instantiation happens solely
// on explicit `au inspect` or `au bounce`.
package main

import "../../src/api"
import au "../../src/audiounit"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

@(private = "file")
AU_List_Item :: struct {
	type:         string,
	manufacturer: string,
	subtype:      string,
	name:         string,
}

@(private = "file")
AU_List_Reply :: struct {
	ok:        bool,
	platform:  string,
	available: bool,
	count:     int,
	total:     int,
	truncated: bool,
	effects:   []AU_List_Item,
}

@(private = "file")
AU_Param_Item :: struct {
	id:          u32,
	name:        string,
	min:         f32,
	max:         f32,
	default_val: f32 `json:"default"`,
	value:       f32,
	logarithmic: bool,
	readable:    bool,
	writable:    bool,
}

@(private = "file")
AU_Inspect_Reply :: struct {
	ok:              bool,
	type:            string,
	manufacturer:    string,
	subtype:         string,
	name:            string,
	sample_rate:     int,
	latency_frames:  int,
	latency_seconds: f64,
	tail_frames:     int,
	tail_seconds:    f64,
	parameter_count: int,
	parameters:      []AU_Param_Item,
}

@(private = "file")
AU_Bounce_Reply :: struct {
	ok:               bool,
	type:             string,
	manufacturer:     string,
	subtype:          string,
	source:           string,
	output:           string,
	sample_rate:      int,
	latency_frames:   int,
	latency_seconds:  f64,
	input_frames:     int,
	tail_frames:      int,
	rendered_frames:  int,
	peak:             f64,
	clipped_frames:   int,
	tail_cap_seconds: f64,
	tail_capped:      bool,
}

// Entry point called by `apps/cli/main.odin` with `args = pos[1:]` when `pos[0] == "au"`.
au_command :: proc(args: []string, options: json.Object, machine: bool) -> int {
	if len(args) == 0 {
		return usage(
			machine,
			"use sig au list | inspect MFR SUB | bounce MFR SUB SRC --output DST",
		)
	}
	switch args[0] {
	case "list":
		return au_list_cmd(args, options, machine)
	case "inspect":
		return au_inspect_cmd(args, options, machine)
	case "bounce":
		return au_bounce_cmd(args, options, machine)
	case:
		return usage(machine, fmt.aprintf("unknown au subcommand %q", args[0]))
	}
}

@(private = "file")
au_fail :: proc(machine: bool, code, message: string) -> int {
	if machine {
		data, _ := api.failure(code, message)
		fmt.println(string(data))
	} else {
		fmt.eprintf("sig: %s\n", message)
	}
	return 1
}

@(private = "file")
au_emit_json :: proc(v: any) -> int {
	data, err := json.marshal(v, {sort_maps_by_key = true})
	if err != nil {
		fail, _ := api.failure("internal", "cannot encode au response")
		fmt.println(string(fail))
		return 1
	}
	fmt.println(string(data))
	return 0
}

@(private = "file")
parse_fourcc :: proc(s: string) -> (u32, bool) {
	if len(s) != 4 {return 0, false}
	for i in 0 ..< 4 {
		if s[i] < 0x20 || s[i] >= 0x7f {return 0, false}
	}
	return au.fourcc(s[0], s[1], s[2], s[3]), true
}

@(private = "file")
format_fourcc :: proc(code: u32) -> string {
	b := [4]byte {
		byte((code >> 24) & 0xff),
		byte((code >> 16) & 0xff),
		byte((code >> 8) & 0xff),
		byte(code & 0xff),
	}
	for c in b {
		if c < 0x20 || c >= 0x7f {return fmt.aprintf("0x%08x", code)}
	}
	return strings.clone(string(b[:]))
}

@(private = "file")
parse_settings :: proc(raw: string) -> ([]au.Setting, string) {
	if raw == "" {return nil, "empty --set list"}
	out: [dynamic]au.Setting
	seen := make(map[u32]bool)
	rest := raw
	for {
		part := rest
		more := false
		if comma := strings.index_byte(rest, ','); comma >= 0 {
			part = rest[:comma]
			rest = rest[comma + 1:]
			more = true
		}
		if part == "" {return nil, "empty entry in --set"}
		eq := strings.index_byte(part, '=')
		if eq <= 0 || eq >= len(part) - 1 {
			return nil, fmt.aprintf("expected ID=VALUE in --set, got %q", part)
		}
		id_str, val_str := part[:eq], part[eq + 1:]
		if len(id_str) > 10 {return nil, fmt.aprintf("invalid parameter ID %q", id_str)}
		for i in 0 ..< len(id_str) {
			if id_str[i] < '0' || id_str[i] > '9' {
				return nil, fmt.aprintf("invalid parameter ID %q", id_str)
			}
		}
		id_u64, id_ok := strconv.parse_u64_of_base(id_str, 10)
		if !id_ok || id_u64 > u64(max(u32)) {
			return nil, fmt.aprintf("parameter ID out of range: %q", id_str)
		}
		val_f64, val_ok := strconv.parse_f64(val_str)
		if !val_ok ||
		   math.is_nan(val_f64) ||
		   math.is_inf(val_f64) ||
		   abs(val_f64) > f64(max(f32)) {
			return nil, fmt.aprintf("invalid parameter value %q", val_str)
		}
		id := u32(id_u64)
		if id in seen {return nil, fmt.aprintf("duplicate parameter ID %d in --set", id)}
		if len(out) >= au.MAX_PARAMS {return nil, "too many --set parameters"}
		seen[id] = true
		append(&out, au.Setting{id = id, value = f32(val_f64)})
		if !more {break}
	}
	return out[:], ""
}

@(private = "file")
au_list_cmd :: proc(args: []string, options: json.Object, machine: bool) -> int {
	if len(args) != 1 || len(options) != 0 {
		return usage(machine, "use sig au list [--json]")
	}
	entries: [au.MAX_DISCOVER]au.Entry
	count, total := au.enumerate_effects(entries[:])
	items := make([]AU_List_Item, count)
	for i in 0 ..< count {
		e := &entries[i]
		items[i] = {
			type         = format_fourcc(e.desc.type),
			manufacturer = format_fourcc(e.desc.manufacturer),
			subtype      = format_fourcc(e.desc.subtype),
			name         = strings.clone(au.entry_name(e)),
		}
	}
	if machine {
		return au_emit_json(
			AU_List_Reply {
				ok = true,
				platform = "darwin",
				available = true,
				count = count,
				total = total,
				truncated = total > count,
				effects = items,
			},
		)
	}
	trunc := " · truncated" if total > count else ""
	fmt.printf("Audio Units · %d effects%s\n", count, trunc)
	for item in items {
		fmt.printf(
			"  %-4s  %-4s  %-4s  %s\n",
			item.type,
			item.manufacturer,
			item.subtype,
			item.name,
		)
	}
	return 0
}

@(private = "file")
au_inspect_cmd :: proc(args: []string, options: json.Object, machine: bool) -> int {
	if len(args) != 3 || len(options) != 0 {
		return usage(machine, "use sig au inspect MANUFACTURER SUBTYPE [--json]")
	}
	mfr, m_ok := parse_fourcc(args[1])
	sub, s_ok := parse_fourcc(args[2])
	if !m_ok || !s_ok {
		return usage(machine, "expected 4-character ASCII FourCC for manufacturer and subtype")
	}

	name := ""
	meta: [1]au.Entry
	if n, _ := au.enumerate_effects(meta[:], mfr, sub); n > 0 {
		name = strings.clone(au.entry_name(&meta[0]))
	}

	rate :: 48000
	desc := au.Descriptor{au.TYPE_EFFECT, sub, mfr}
	u, st := au.open(desc, f64(rate), au.BOUNCE_BLOCK_FRAMES, offline = true)
	if u == nil || st != 0 {
		code := "not_found" if st == au.ERR_NOT_FOUND else "audio"
		return au_fail(
			machine,
			code,
			fmt.aprintf("cannot open Audio Unit %s/%s (status %d)", args[1], args[2], st),
		)
	}
	defer au.close(u)

	lat_sec, _ := au.latency_seconds(u)
	lat_fr := au.latency_frames(u)
	tail_sec, _ := au.tail_seconds(u)
	tail_fr := au.tail_frames(u)

	raw_params: [au.MAX_PARAMS]au.Param_Info
	np, _ := au.list_parameters(u, raw_params[:])
	items := make([]AU_Param_Item, np)
	for i in 0 ..< np {
		p := &raw_params[i]
		val, vst := au.get_param(u, p.id)
		if vst != 0 {val = p.default_val}
		items[i] = {
			id          = p.id,
			name        = strings.clone(au.param_name(p)),
			min         = p.min_value,
			max         = p.max_value,
			default_val = p.default_val,
			value       = val,
			logarithmic = p.logarithmic,
			readable    = p.readable,
			writable    = p.writable,
		}
	}

	if machine {
		return au_emit_json(
			AU_Inspect_Reply {
				ok = true,
				type = format_fourcc(au.TYPE_EFFECT),
				manufacturer = args[1],
				subtype = args[2],
				name = name,
				sample_rate = rate,
				latency_frames = lat_fr,
				latency_seconds = lat_sec,
				tail_frames = tail_fr,
				tail_seconds = tail_sec,
				parameter_count = len(items),
				parameters = items,
			},
		)
	}
	fmt.printf("Audio Unit · %s (%s/%s)\n", name if name != "" else "unnamed", args[1], args[2])
	fmt.printf(
		"  latency: %d frames (%.4fs)  tail: %d frames (%.4fs)\n",
		lat_fr,
		lat_sec,
		tail_fr,
		tail_sec,
	)
	fmt.printf("  parameters (%d):\n", len(items))
	for item in items {
		fmt.printf(
			"    [%d] %-24s value=%.4g  range=[%.4g..%.4g]  default=%.4g\n",
			item.id,
			item.name,
			item.value,
			item.min,
			item.max,
			item.default_val,
		)
	}
	return 0
}

@(private = "file")
au_bounce_cmd :: proc(args: []string, options: json.Object, machine: bool) -> int {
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
	mfr, m_ok := parse_fourcc(args[1])
	sub, s_ok := parse_fourcc(args[2])
	if !m_ok || !s_ok {
		return usage(machine, "expected 4-character ASCII FourCC for manufacturer and subtype")
	}
	src := args[3]
	dest, has_dest := options["output"].(string)
	if src == "" || !has_dest || dest == "" {
		return usage(machine, "au bounce requires SOURCE.wav and --output DEST.wav")
	}

	settings: []au.Setting
	if set_val, has_set := options["set"]; has_set {
		set_str, ok := set_val.(string)
		if !ok {return usage(machine, "expected string after --set")}
		why: string
		settings, why = parse_settings(set_str)
		if why != "" {return usage(machine, why)}
	}

	rep, err := au.bounce(src, dest, mfr, sub, settings)
	if err != "" {
		return au_fail(machine, "audio", err)
	}

	if machine {
		return au_emit_json(
			AU_Bounce_Reply {
				ok = true,
				type = format_fourcc(au.TYPE_EFFECT),
				manufacturer = args[1],
				subtype = args[2],
				source = src,
				output = dest,
				sample_rate = rep.rate,
				latency_frames = rep.latency_frames,
				latency_seconds = rep.latency_seconds,
				input_frames = rep.input_frames,
				tail_frames = rep.tail_frames,
				rendered_frames = rep.rendered_frames,
				peak = rep.peak,
				clipped_frames = rep.clipped_frames,
				tail_cap_seconds = rep.tail_cap_sec,
				tail_capped = rep.tail_capped,
			},
		)
	}
	cap_note := " (capped)" if rep.tail_capped else ""
	fmt.printf("Bounced %s -> %s via %s/%s\n", src, dest, args[1], args[2])
	fmt.printf(
		"  %d Hz · in=%d · tail=%d%s (cap %.0fs) · out=%d frames · latency=%d · peak=%.4f · clipped=%d\n",
		rep.rate,
		rep.input_frames,
		rep.tail_frames,
		cap_note,
		rep.tail_cap_sec,
		rep.rendered_frames,
		rep.latency_frames,
		rep.peak,
		rep.clipped_frames,
	)
	return 0
}
