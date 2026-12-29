#+feature dynamic-literals
// One request per arena. The local control plane owns all project IO.
// Never call this API from an audio callback.
package api

import "../audio"
import "../files"
import "../library"
import "../midi"
import "../model"
import "../session"
import "../store"
import "../wire"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:time"

VERSION :: "0.14.1"

Validated :: store.Validated

// A single disk read backs the transport, edit revision and history controls.
Head :: struct {
	project:                          ^model.Project,
	revision, undo_depth, redo_depth: int,
	origin:                           string,
}

// An embedded client may retain this view in the request arena. Metadata is
// sampled under the writer lock so later external saves remain detectable.
Commit :: struct {
	state:     Head,
	validated: Validated,
	inode:     u128,
	modified:  time.Time,
}

as_head :: proc(s: ^session.State) -> Head {
	return {&s.project, s.revision, len(s.undo), len(s.redo), s.origin}
}

head :: proc(root: string, keep: ^Validated = nil) -> (Head, string) {
	s, err := store.load(root, keep = keep)
	if err != "" {return {}, err}
	return as_head(s), ""
}

snapshot :: proc(root: string) -> (^model.Project, int, string) {
	state, err := head(root)
	return state.project, state.revision, err
}

reply :: proc(v: any, ok := true) -> ([]byte, bool) {
	data, err := json.marshal(v, {sort_maps_by_key = true})
	if err != nil {
		return transmute([]byte)string(
				`{"ok":false,"error":{"code":"internal","message":"cannot encode response"}}`,
			),
			false
	}
	return data, ok
}

failure :: proc(code, message: string, revision := -1, request_id := "") -> ([]byte, bool) {
	return reply(struct {
			ok:         bool,
			error:      struct {
				code, message: string,
			},
			revision:   int,
			request_id: string,
		}{false, {code, message}, revision, request_id}, false)
}

// Reject unexpected options even when a misspelling would have a valid default.
arguments :: proc(obj: json.Object, allowed: ..string) -> string {
	for k, v in obj {
		known := false
		for name in allowed {if k == name {known = true; break}}
		if !known {return fmt.aprintf("unexpected argument %q", k)}
		valid: bool
		switch k {
		case "offset",
		     "undo",
		     "redo",
		     "limit",
		     "rate",
		     "version",
		     "expected_revision",
		     "source_track",
		     "channel",
		     "min_key",
		     "max_key",
		     "min_velocity",
		     "max_velocity",
		     "one_shot_ticks",
		     "tick",
		     "start_tick",
		     "end_tick":
			n, ok := v.(i64)
			valid = ok && n >= 0
		case "start_frame":
			_, valid = v.(i64)
		case "commands":
			_, valid = v.(json.Array)
		case "edits", "listen":
			_, valid = v.(json.Object)
		case "dry_run",
		     "notes_only",
		     "muted",
		     "expression",
		     "adopt_tempo",
		     "adopt_meter",
		     "whole_pattern",
		     "replace":
			_, valid = v.(bool)
		case:
			s, ok := v.(string)
			valid = ok && s != "" && !strings.contains(s, "\x00")
		}
		if !valid {return fmt.aprintf("invalid %s", k)}
	}
	return ""
}

number :: proc(obj: json.Object, name: string, fallback: int) -> int {
	if v, ok := obj[name].(i64); ok {return int(v)}
	return fallback
}

// Supplied by the host at process startup, never decoded from tool arguments.
Grants :: struct {
	allow_new:    bool,
	import_dir:   string,
	midi_dir:     string,
	library_dir:  string,
	transport:    bool,
	// Borrowed from the trusted desktop host for a single call.
	preset_state: []byte,
	take_stamp:   ^files.Reader_Stamp,
	// Optional private pre-fader print. Borrowed from the local worker.
	staged_lane:  ^files.Reader,
}

parse_object :: proc(args: []byte) -> (json.Object, string) {
	if len(args) > 2 << 20 ||
	   !wire.safe(args) {return nil, "invalid JSON or request exceeds limits"}
	value, err := json.parse(args, .JSON, true)
	obj, ok := value.(json.Object)
	if err != nil || !ok {return nil, "expected a strict JSON object"}
	return obj, ""
}

// A retained snapshot supplied for a write pins the manifest bytes as well
// as the revision. Refuse same-revision replacements before any side effects.
call :: proc(
	root, method: string,
	args: []byte,
	origin: string,
	grants: Grants = {},
	committed: ^Commit = nil,
	previous: ^Validated = nil,
) -> (
	[]byte,
	bool,
) {
	obj, parse_err := parse_object(args)
	if parse_err != "" {return failure("invalid", parse_err)}
	return call_object(root, method, obj, origin, grants, committed, previous)
}

// The MCP adapter has already parsed and bounded the whole JSON frame. Reuse
// that value so numeric arguments keep their original integer or float type.
call_object :: proc(
	root, method: string,
	obj: json.Object,
	origin: string,
	grants: Grants,
	committed: ^Commit = nil,
	previous: ^Validated = nil,
) -> (
	[]byte,
	bool,
) {
	if origin == "mcp" {
		switch method {
		case "transport":
			if !grants.transport {return failure("denied", "live transport disabled")}
		case "library_list", "library_use":
			if grants.library_dir == "" || !files.real_dir(grants.library_dir) {
				return failure("denied", "library access disabled")
			}
			if method == "library_use" && "expected_revision" not_in obj {
				return failure(
					"invalid",
					"expected_revision is required to import from the library",
				)
			}
		case "new":
			if !grants.allow_new || !strings.has_suffix(root, ".sigproj") {
				return failure("denied", "project creation disabled")
			}
		case "import", "audio_import":
			path, _ := obj["path"].(string)
			if grants.import_dir == "" ||
			   !files.real_dir(grants.import_dir) ||
			   strings.contains_any(path, "/\\\x00") ||
			   !strings.has_suffix(path, ".wav") {
				return failure("denied", "expected a WAV basename in the authorized directory")
			}
		case "midi_import":
			path, _ := obj["path"].(string)
			if grants.midi_dir == "" ||
			   !files.real_dir(grants.midi_dir) ||
			   !strings.has_suffix(path, ".mid") ||
			   strings.contains_any(path, "/\\\x00") {
				return failure(
					"denied",
					"expected a .mid basename in the authorized MIDI directory",
				)
			}
		case "rack_save":
			output, _ := obj["output"].(string)
			if !strings.has_suffix(output, ".sigrack") ||
			   !model.valid_id(strings.trim_suffix(output, ".sigrack")) {
				return failure(
					"denied",
					"expected a lowercase rack ID plus .sigrack in the project's racks directory",
				)
			}
		case "rack_load":
			path, _ := obj["path"].(string)
			if !strings.has_suffix(path, ".sigrack") ||
			   !model.valid_id(strings.trim_suffix(path, ".sigrack")) {
				return failure(
					"denied",
					"expected a lowercase rack ID plus .sigrack in the project's racks directory",
				)
			}
		case "preset_import",
		     "preset_export",
		     "fixture",
		     "studio",
		     "sketch",
		     "stems",
		     "library_add",
		     "library_save",
		     "clip_score",
		     "lane_freeze",
		     "track_print",
		     "clip_freeze":
			return failure("denied", "local operation only")
		}
	}
	why: string
	switch method {
	case "transport":
		if strings.contains(root, "\x00") {return failure("invalid", "invalid project path")}
		return transport(root, obj)
	case "library_list":
		why = arguments(obj, "search", "offset", "limit")
	case "library_add":
		why = arguments(obj, "path", "destination")
	case "library_use", "library_save":
		why = arguments(obj, "id", "path", "expected_revision")
	case "rack_save":
		why = arguments(obj, "track", "output", "name", "expected_revision")
	case "rack_load":
		why = arguments(obj, "track", "path", "expected_revision", "dry_run", "request_id")
	case "inspect":
		why = arguments(obj, "pattern", "offset", "limit", "expected_revision")
	case "history_list":
		why = arguments(obj, "expected_revision")
	case "diff":
		why = arguments(obj, "undo", "redo", "edits", "offset", "limit", "expected_revision")
	case "query":
		why = query_arguments(obj)
	case "apply", "validate":
		why = arguments(obj, "version", "expected_revision", "request_id", "dry_run", "commands")
	case "undo", "redo":
		why = arguments(obj, "expected_revision")
	case "render":
		why = arguments(
			obj,
			"output",
			"rate",
			"expected_revision",
			"from",
			"to",
			"start_tick",
			"end_tick",
			"edits",
			"listen",
		)
	case "midi_import":
		why = arguments(
			obj,
			"path",
			"sample",
			"instrument",
			"source_track",
			"channel",
			"track",
			"tick",
			"expected_revision",
			"dry_run",
			"muted",
			"expression",
			"adopt_tempo",
			"adopt_meter",
			"request_id",
		)
	case "midi_export":
		why = arguments(obj, "output", "one_shot_ticks", "notes_only", "expected_revision")
	case "stems":
		why = arguments(
			obj,
			"output",
			"tap",
			"rate",
			"expected_revision",
			"from",
			"to",
			"start_tick",
			"end_tick",
		)
	case "analyze", "loudness":
		why = arguments(
			obj,
			"rate",
			"expected_revision",
			"from",
			"to",
			"start_tick",
			"end_tick",
			"edits",
			"listen",
		)
	case "clip_score":
		why = arguments(obj, "clip", "sample", "whole_pattern", "output", "expected_revision")
	case "lane_freeze", "track_print":
		if method == "track_print" {
			why = arguments(obj, "track", "preset", "path", "media_sha256", "expected_revision")
		} else {
			why = arguments(obj, "track", "sample", "preset", "path", "expected_revision")
		}
		if previous == nil ||
		   len(previous.manifest) == 0 ||
		   grants.take_stamp == nil ||
		   grants.take_stamp^ == {} {
			return failure(
				"denied",
				"an exact local plug-in print and project snapshot are required",
			)
		}
		if "expected_revision" not_in
		   obj {return failure("invalid", "expected_revision is required for a plug-in print")}
	case "clip_freeze":
		why = arguments(obj, "clip", "sample", "whole_pattern", "path", "id", "expected_revision")
		if "expected_revision" not_in
		   obj {return failure("invalid", "expected_revision is required to freeze a clip")}
	case "audio_import":
		why = arguments(
			obj,
			"path",
			"track",
			"id",
			"name",
			"start_tick",
			"start_frame",
			"expected_revision",
		)
		if "start_frame" in obj && "start_tick" in obj {
			return failure("invalid", "choose start_frame or start_tick")
		}
		if "expected_revision" not_in
		   obj {return failure("invalid", "expected_revision is required to import a recording")}
	case "import":
		why = arguments(obj, "path", "id", "expected_revision")
	case "preset_import":
		why = arguments(obj, "id", "path", "name", "track", "replace", "expected_revision")
		if "id" not_in obj || ("path" in obj) == (len(grants.preset_state) != 0) {
			return failure("invalid", "preset import requires an id and one state source")
		}
		if replace, _ := obj["replace"].(bool); replace && "expected_revision" not_in obj {
			return failure("invalid", "replacing a preset requires expected_revision")
		}
	case "preset_export":
		why = arguments(obj, "id", "output", "expected_revision")
		if "id" not_in obj ||
		   "output" not_in
			   obj {return failure("invalid", "preset export requires an id and output")}
	case "sketch":
		why = arguments(obj, "name", "destination", "expected_revision")
	case "new":
		why = arguments(obj, "name")
	case "studio":
		why = arguments(obj, "name", "style")
		if value, ok := obj["style"];
		   ok {if style, valid := value.(string); !valid || (style != "hyperhouse" && style != "afterglow") {return failure("invalid", "expected style hyperhouse or afterglow")}}
	case "fixture":
		why = arguments(obj, "kind")
	case "schema", "capabilities":
		why = arguments(obj)
	case:
		return failure("invalid", "unknown method")
	}
	if why != "" {return failure("invalid", why)}
	resolved := grants
	switch method {
	case "library_list", "library_add", "library_save", "library_use":
		resolved.library_dir, why = library_root(grants)
		if why != "" {return failure("io", why)}
	}
	switch method {
	case "library_list":
		return library_list(resolved.library_dir, obj)
	case "library_add":
		return library_add(resolved.library_dir, obj)
	case "schema":
		return reply(struct {
			ok:                    bool,
			version, max_commands: int,
			commands:              Schemas,
			sound_kinds:           [2]string,
			note_transforms:       Transform_Schema,
			expression:            Expression_Schema,
			effects:               Effect_Schema,
			automation:            Automation_Schema,
			queries:               map[string]Query_Schema,
		} {
			true,
			1,
			session.MAX_COMMANDS,
			schemas(),
			{model.SOUND_KEYS, model.SOUND_MIDI},
			transform_schema(),
			expression_schema(),
			effect_schema(),
			automation_schema(),
			query_schema(),
		})
	case "capabilities":
		methods := [dynamic]string {
			"inspect",
			"query",
			"history_list",
			"diff",
			"apply",
			"undo",
			"redo",
			"render",
			"analyze",
			"loudness",
			"schema",
			"capabilities",
			"midi_export",
			"rack_save",
			"rack_load",
		}
		if origin !=
		   "mcp" {append(&methods, "sketch", "studio", "fixture", "stems", "clip_score", "clip_freeze")}
		if origin != "mcp" || grants.allow_new {append(&methods, "new")}
		if origin != "mcp" || grants.midi_dir != "" {append(&methods, "midi_import")}
		if origin != "mcp" || grants.import_dir != "" {append(&methods, "import", "audio_import")}
		if origin != "mcp" || grants.transport {append(&methods, "transport")}
		if origin != "mcp" ||
		   grants.library_dir != "" {append(&methods, "library_list", "library_use")}
		if origin !=
		   "mcp" {append(&methods, "library_add", "library_save", "preset_import", "preset_export")}
		return reply(struct {
			ok:                  bool,
			version:             string,
			schema, ppq, voices: int,
			methods:             []string,
		}{true, VERSION, session.SCHEMA, model.PPQ, audio.MAX_VOICES, methods[:]})
	}
	if root == "" ||
	   strings.contains(root, "\x00") {return failure("invalid", "supply --project PATH.sigproj")}
	switch method {
	case "sketch":
		destination, _ := obj["destination"].(string)
		name, _ := obj["name"].(string)
		if err := sketch(root, destination, name, origin, number(obj, "expected_revision", -1));
		   err != "" {
			if strings.has_prefix(err, "expected revision") {return failure("conflict", err)}
			return failure("project", err)
		}
		return reply(struct {
			ok:       bool,
			path:     string,
			revision: int,
		}{true, destination, 1})
	case "new", "fixture", "studio":
		rev := 0
		if method != "fixture" {
			name, _ := obj["name"].(string)
			if !model.valid_name(name) {return failure("invalid", "a project name is required")}
			if method == "studio" {
				style, _ := obj["style"].(string)
				if style ==
				   "hyperhouse" {why = sugar(root, name, origin)} else {why = studio(root, name, origin)}
				rev = 1
			} else {why = store.create(root, name)}
		} else {
			kind, _ := obj["kind"].(string)
			data, signal_err := audio.percussion(kind)
			if signal_err != "" {return failure("invalid", signal_err)}
			why = files.publish(root, data)
		}
		if why != "" {return failure("io", why)}
		display_path := root
		if origin == "mcp" {display_path = "."}
		return reply(struct {
			ok:       bool,
			path:     string,
			revision: int,
		}{true, display_path, rev})
	case "history_list", "diff":
		return read_history(root, method, origin, obj)
	case "inspect",
	     "query",
	     "render",
	     "analyze",
	     "loudness",
	     "midi_export",
	     "stems",
	     "clip_score",
	     "preset_export",
	     "rack_save":
		p, r, err := snapshot(root)
		if err != "" {return failure("project", err)}
		if number(obj, "expected_revision", r) != r {
			return failure("conflict", "project changed before reading snapshot", r)
		}
		if method == "inspect" {return inspect(p, r, obj, root)}
		if method == "query" {return query(p, r, obj, root)}
		if method == "preset_export" {return preset_export(root, p, r, obj)}
		if method == "rack_save" {
			track, _ := obj["track"].(string)
			output, _ := obj["output"].(string)
			name, _ := obj["name"].(string)
			save_path := output
			display_out := output
			if origin == "mcp" {
				racks_dir := fmt.aprintf("%s/racks", root)
				_ = os.make_directory(racks_dir)
				save_path = fmt.aprintf("%s/%s", racks_dir, output)
				display_out = fmt.aprintf("racks/%s", output)
			}
			if rerr := rack_save(p, track, save_path, name); rerr != "" {
				return failure("project", rerr, r)
			}
			return reply(struct {
				ok:       bool,
				revision: int,
				track:    string,
				output:   string,
			}{true, r, track, display_out})
		}
		if method == "clip_score" {return write_score(p, r, obj)}
		if method == "midi_export" {return write_midi(p, r, root, obj, origin)}
		if method == "stems" {return write_stems(p, r, root, obj, origin)}
		if edits, ok := obj["edits"].(json.Object); ok {
			draft, code, message := audition(root, p, r, edits, origin)
			if message != "" {return failure(code, message, r)}
			p = draft
		}
		return bounce(p, r, root, method, obj, origin)
	}
	return mutate(root, method, obj, origin, resolved, committed, previous)
}

mutate :: proc(
	root, method: string,
	obj: json.Object,
	origin: string,
	grants: Grants,
	committed: ^Commit,
	previous: ^Validated,
) -> (
	[]byte,
	bool,
) {
	b := session.Batch {
		origin = origin,
	}
	request_id, _ := obj["request_id"].(string)
	if method == "apply" || method == "validate" {
		parsed, err := batch(obj, origin, method == "validate")
		if err != "" {return failure("invalid", err, -1, request_id)}
		b = parsed
	}
	if rev, ok := obj["expected_revision"].(i64); ok {b.expected_revision = int(rev)}
	song: midi.Song
	if method == "midi_import" {
		var_err: string
		song, var_err = read_midi(obj, origin, grants)
		if var_err != "" {return failure("invalid", var_err, -1, request_id)}
		b.dry_run, _ = obj["dry_run"].(bool)
		b.request_id = request_id
	}
	fd, lock_err := files.acquire(root)
	if lock_err ==
	   "busy" {return failure("busy", "another writer holds the project lock, retry", -1, request_id)}
	if lock_err != "" {return failure("project", lock_err, -1, request_id)}
	defer files.close(fd)
	// The desktop may be holding a preview across an external replacement
	// of the bundle with a different project at the same revision.
	check_snapshot := previous != nil && len(previous.manifest) > 0
	matches_previous: bool
	source: store.Validated
	s, err := store.load(root, fd, previous, &source, &matches_previous)
	if err != "" {return failure("project", err, -1, request_id)}
	r := s.revision
	if conflict := session.precondition(s, b.expected_revision);
	   conflict != "" {return failure("conflict", conflict, r, request_id)}
	if check_snapshot && !matches_previous {
		message := "Project changed before edit. Reload and try again."
		if method == "audio_import" {message = "project changed before recording import"}
		if method == "clip_freeze" {message = "project changed before freeze"}
		return failure("conflict", message, r, request_id)
	}
	imported: []session.Note_Insert
	midi_receipt: MIDI_Import
	if method == "midi_import" {
		b.commands, imported, midi_receipt, err = arrange_midi(s, song, obj)
		if err != "" {return failure("invalid", err, r, request_id)}
	}
	if method == "rack_load" {
		track, _ := obj["track"].(string)
		path, _ := obj["path"].(string)
		if track == "" || path == "" {
			return failure("invalid", "rack_load requires track and path", r, request_id)
		}
		load_path := path
		if origin == "mcp" {
			load_path = fmt.aprintf("%s/racks/%s", root, path)
		}
		b.commands, err = rack_load_commands(&s.project, track, load_path)
		if err != "" {return failure("invalid", err, r, request_id)}
		b.dry_run, _ = obj["dry_run"].(bool)
		b.request_id = request_id
	}
	count := 1
	asset: string
	assets := files.INVALID
	defer files.close(assets)
	data: []byte
	print: model.Frozen_Lane
	channel: model.Channel_Print
	take: Audio_Import
	switch method {
	case "lane_freeze", "track_print":
		assets = files.directory_child(fd, "assets")
		if assets ==
		   files.INVALID {return failure("io", "missing or symlinked assets directory", r)}
		print, asset, err = import_print(
			&channel if method == "track_print" else nil,
			s,
			b,
			obj,
			assets,
			grants,
		)
		if err == PRINT_CHANGED {return failure("conflict", err, r)}
		if err == "" && !files.matches(assets, fmt.aprintf("%s/assets", root)) {
			if asset != "" {files.remove_leaf(assets, asset)}
			return failure("conflict", "project assets changed before plug-in print", r)
		}
	case "preset_import":
		assets = files.directory_child(fd, "assets")
		if assets ==
		   files.INVALID {return failure("io", "missing or symlinked assets directory", r)}
		asset, err = preset_import(s, b, obj, assets, grants.preset_state)
		if err == "" && !files.matches(assets, fmt.aprintf("%s/assets", root)) {
			if asset != "" {files.remove_leaf(assets, asset)}
			return failure("conflict", "project assets changed before preset import", r)
		}
	case "audio_import":
		assets = files.directory_child(fd, "assets")
		if assets ==
		   files.INVALID {return failure("io", "missing or symlinked assets directory", r)}
		take, err = import_recording(s, b, obj, assets, grants)
		if err == "" {
			asset = fmt.aprintf("%s.wav", take.sample)
			if !files.matches(assets, fmt.aprintf("%s/assets", root)) {
				files.remove_leaf(assets, asset)
				return failure("conflict", "project assets changed before import", r)
			}
		}
	case "library_save":
		return library_save(grants.library_dir, fd, &s.project, r, obj)
	case "undo", "redo":
		before := s.project
		err = session.travel(s, method == "redo", b.expected_revision, origin)
		if err == "" {err = validate_enabled_prints(fd, &before, &s.project)}
	case "import", "library_use", "clip_freeze":
		id, _ := obj["id"].(string)
		path, _ := obj["path"].(string)
		_, name := os.split_path(path)
		if method == "library_use" && !model.valid_name(name) {name = id}
		score: model.Clip_Score
		b.commands = []session.Command{session.Import{id, name}}
		if method == "clip_freeze" {
			b.commands, imported, score, err = freeze_commands(s, obj, id, name)
			if err != "" {return failure("invalid", err, r)}
			count = len(b.commands) + len(imported)
		}
		err = session.apply(s, b, imported = imported)
		if err == "" {
			if method == "library_use" {
				data, err = library.read(grants.library_dir, path)
			} else if origin == "mcp" {
				data, err = files.read_child(grants.import_dir, path, audio.MAX_FILE_BYTES)
			} else {
				data, err = files.read(path, audio.MAX_FILE_BYTES)
			}
			if err == "" && method == "import" {err = audio.validate(data)}
			if err == "" && method == "clip_freeze" {err = validate_freeze(&score, data)}
			assets = files.directory_child(fd, "assets")
			if assets < 0 {err = "missing or symlinked assets directory"}
			if err == "" {
				asset = fmt.aprintf("%s.wav", id)
				// Undo retains assets for redo. Reattach an identical file,
				// but never overwrite media referenced by another snapshot.
				if existing, read_err := files.read_leaf(assets, asset, audio.MAX_FILE_BYTES);
				   read_err == "" {
					asset = ""
					if string(existing) !=
					   string(data) {err = "sample ID reserved by different audio"}
				} else {
					err = files.publish_leaf(assets, asset, data)
				}
			}
		}
	case:
		count = len(b.commands) + len(imported)
		// Validate the actual final loop regions even on a dry run. Only this
		// private draft sees the proposed project before the atomic save.
		proposal, work := s^, b
		work.dry_run = false
		err = apply_edits(fd, &proposal, work, imported)
		// An opt-in import must be representable on the requested channels.
		// Validate the same bounded merge used by export, even for dry runs.
		if err == "" && midi_receipt.expression_events != nil {
			_, _, err = midi.encode(&proposal.project, model.PPQ / 4, true)
		}
		if err == "" && !b.dry_run {s^ = proposal}
	}
	if err != "" {return failure("invalid", err, r, request_id)}
	if !b.dry_run {
		keep := &committed.validated if committed != nil else nil
		if why := store.save(root, s, dir = fd, keep = keep, expected = source.manifest);
		   why != "" {
			// A replacement manifest might already depend on the new asset.
			// Do not unlink media underneath a different project.
			if why == files.LEAF_CHANGED {
				return failure(
					"conflict",
					"Project changed during save. Reload and try again.",
					r,
					request_id,
				)
			}
			if asset != "" {files.remove_leaf(assets, asset)}
			return failure("io", why, r, request_id)
		}
		if committed != nil {
			info, _ := os.lstat(fmt.tprintf("%s/project.json", root), context.temp_allocator)
			committed.state = as_head(s)
			if files.matches(fd, root) {
				committed.inode, committed.modified = info.inode, info.modification_time
			}
		}
	}
	if method == "track_print" {
		return reply(struct {
			ok:                                                     bool,
			revision, commands:                                     int,
			track, preset, source_sha256, media_sha256, wav_sha256: string,
			frames:                                                 int,
		} {
			true,
			s.revision,
			count,
			channel.track,
			channel.preset,
			channel.source_sha256,
			channel.media_sha256,
			channel.wav_sha256,
			channel.frames,
		})
	}
	if method == "lane_freeze" {
		return reply(struct {
			ok:                                       bool,
			revision, commands:                       int,
			track, sample, source_sha256, wav_sha256: string,
			frames:                                   int,
		} {
			true,
			s.revision,
			count,
			print.track,
			print.sample,
			print.source_sha256,
			print.wav_sha256,
			print.frames,
		})
	}
	if method == "audio_import" {return reply(take)}
	if method == "midi_import" {
		midi_receipt.ok, midi_receipt.revision, midi_receipt.commands = true, s.revision, count
		midi_receipt.dry_run, midi_receipt.request_id, midi_receipt.origin =
			b.dry_run, request_id, origin
		return reply(midi_receipt)
	}
	return reply(struct {
		ok:                 bool,
		revision, commands: int,
		dry_run:            bool,
		request_id, origin: string,
	}{true, s.revision, count, b.dry_run, request_id, origin})
}

// Inspect each affected file at most once. Missing unrelated samples
// must never prevent editing. Disabling a loop needs no file access.
@(private)
validate_loops :: proc(
	root: files.Directory,
	project: ^model.Project,
	commands: []session.Command,
) -> string {
	checked: [model.MAX_ITEMS]bool
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	budget := 128 << 20
	assets := files.INVALID
	defer files.close(assets)
	for cmd in commands {
		op, ok := cmd.(session.Sample_Loop)
		if !ok {continue}
		i := model.index(project.samples, op.sample)
		if i < 0 {return "unknown sample"}
		sample := project.samples[i]
		if checked[i] || sample.loop_end == 0 {continue}
		checked[i] = true
		vm.arena_free_all(&scratch)
		frames: int
		why: string
		{
			context.allocator = vm.arena_allocator(&scratch)
			if assets < 0 {assets = files.directory_child(root, "assets")}
			data, err := files.read_leaf(
				assets,
				fmt.aprintf("%s.wav", sample.id),
				min(budget, audio.MAX_FILE_BYTES),
			)
			if err !=
			   "" {return "cannot check loop, sample missing or over the 128 MiB validation budget"}
			budget -= len(data)
			frames, why = audio.source_frames(data)
		}
		if why != "" {return fmt.aprintf("sample %s: %s", sample.id, why)}
		if sample.loop_end >
		   frames {return fmt.aprintf("sample %s: loop ends past frame %d", sample.id, frames)}
	}
	return ""
}

Pattern_Info :: struct {
	id, name:      string,
	length, notes: int,
}
Overview :: struct {
	ok:                                             bool,
	revision:                                       int,
	name:                                           string,
	tempo_milli, tempo_changes, meter_changes, ppq: int,
	meter:                                          model.Meter,
	bar_ticks, beat_ticks:                          int,
	tracks:                                         []model.Track,
	automation:                                     []Lane_Info,
	plugin_presets:                                 []model.Plugin_Preset,
	missing_presets:                                []string,
	freezes:                                        []Freeze_Info,
	prints:                                         []Print_Info,
	patterns:                                       []Pattern_Info,
	samples:                                        []model.Sample,
	clips:                                          []model.Clip,
	clip_count:                                     int,
	duration_ticks:                                 int,
	offset, limit, returned:                        int,
	has_more:                                       bool,
	audio_clips:                                    []model.Audio_Clip,
	blends:                                         []model.Blend,
	track_delays:                                   []model.Track_Delay `json:",omitempty"`,
	articulations:                                  []model.Articulation `json:",omitempty"`,
	cc_fanout:                                      []model.CC_Fanout `json:",omitempty"`,
	macros:                                         []model.Macro `json:",omitempty"`,
	plugin_slots:                                   []model.Plugin_Slot `json:",omitempty"`,
	track_colors:                                   []model.Track_Color `json:",omitempty"`,
	track_groups:                                   []model.Track_Group `json:",omitempty"`,
	note_details:                                   []model.Note_Detail `json:",omitempty"`,
	missing:                                        []string,
}

inspect :: proc(p: ^model.Project, r: int, obj: json.Object, root: string) -> ([]byte, bool) {
	pattern, _ := obj["pattern"].(string)
	limit, offset := number(obj, "limit", QUERY_DEFAULT_LIMIT), number(obj, "offset", 0)
	if limit < 1 || limit > QUERY_MAX_LIMIT {return failure("invalid", "limit must be 1..512", r)}
	if pattern != "" {
		i := model.index(p.patterns, pattern)
		if i < 0 {return failure("invalid", "unknown pattern", r)}
		pat := p.patterns[i]
		n := len(pat.notes)
		notes := pat.notes[min(offset, n):min(offset + limit, n)]
		return reply(struct {
			ok:                             bool,
			revision:                       int,
			pattern:                        string,
			total, offset, limit, returned: int,
			has_more:                       bool,
			notes:                          []model.Note,
		}{true, r, pattern, n, offset, limit, len(notes), offset + len(notes) < n, notes})
	}
	n := len(p.clips)
	out := Overview {
		ok              = true,
		revision        = r,
		name            = p.name,
		tempo_milli     = p.tempo_milli,
		tempo_changes   = len(p.tempo_points),
		meter_changes   = len(p.meter_points),
		ppq             = model.PPQ,
		meter           = model.resolved_meter(p.meter),
		bar_ticks       = model.bar_ticks(p.meter),
		beat_ticks      = model.beat_ticks(p.meter),
		tracks          = p.tracks,
		automation      = lane_info(p),
		plugin_presets  = p.plugin_presets,
		missing_presets = preset_unavailable(root, p.plugin_presets),
		freezes         = freeze_overview(root, p),
		prints          = print_overview(root, p),
		samples         = p.samples,
		patterns        = make([]Pattern_Info, len(p.patterns)),
		clips           = p.clips[min(offset, n):min(offset + limit, n)],
		clip_count      = n,
		offset          = offset,
		limit           = limit,
		track_delays    = p.track_delays,
		articulations   = p.articulations,
		cc_fanout       = p.cc_fanout,
		macros          = p.macros,
		plugin_slots    = p.plugin_slots,
		track_colors    = p.track_colors,
		track_groups    = p.track_groups,
		note_details    = p.note_details,
	}
	out.returned = len(out.clips)
	out.has_more = offset + out.returned < n
	if len(p.audio_clips) > 0 {
		edits: [dynamic]model.Audio_Clip
		for c in out.clips {
			if a, ok := model.audio_clip(p, c.id); ok {append(&edits, a)}
		}
		out.audio_clips = edits[:]
		if len(p.blends) > 0 {
			page := make(map[string]bool, len(out.clips))
			for c in out.clips {page[c.id] = true}
			blends: [dynamic]model.Blend
			for b in p.blends {if page[b.from] || page[b.to] {append(&blends, b)}}
			out.blends = blends[:]
		}
	}
	lengths := make(map[string]int, len(p.patterns))
	for pat, i in p.patterns {
		out.patterns[i] = {pat.id, pat.name, pat.length, len(pat.notes)}
		lengths[pat.id] = pat.length
	}
	// Include the entire arrangement even when the requested page is empty.
	for c in p.clips {
		end := c.tick + model.clip_length(p, c, lengths[c.pattern])
		out.duration_ticks = max(out.duration_ticks, end)
	}
	missing: [dynamic]string
	valid_dir := has_wav(p.samples) && files.real_dir(fmt.aprintf("%s/assets", root))
	for sample in p.samples {
		if sample.kind != "" {continue}
		if valid_dir {
			file, err := os.lstat(
				fmt.aprintf("%s/assets/%s.wav", root, sample.id),
				context.allocator,
			)
			if err == nil && file.type == .Regular {continue}
		}
		append(&missing, sample.id)
	}
	out.missing = missing[:]
	return reply(out)
}

bounce :: proc(
	p: ^model.Project,
	r: int,
	root, method: string,
	obj: json.Object,
	origin: string,
) -> (
	[]byte,
	bool,
) {
	rate := number(obj, "rate", 48000)
	start, end, range_err := timeline_range(model.meter_map(p), obj)
	if range_err != "" {return failure("invalid", range_err, r)}
	output, _ := obj["output"].(string)
	preview := origin == "mcp" && method == "render"
	if method == "render" && output == "" {return failure("invalid", "output is required", r)}
	if rate < 8000 || rate > 192000 {return failure("invalid", "rate must be 8000..192000 Hz", r)}
	listen, problem := parse_listen(p, obj)
	if problem != "" {return failure("invalid", problem, r)}
	if method == "loudness" {
		return loudness(p, r, root, rate, start, end, listen, "edits" in obj || "listen" in obj)
	}
	stats: audio.Stats
	err: string
	if preview || origin == "desktop" && method == "render" {
		dir := files.subdir(root, "renders")
		defer files.close(dir)
		if !strings.has_suffix(output, ".wav") ||
		   !model.valid_id(strings.trim_suffix(output, ".wav")) ||
		   dir < 0 {
			return failure(
				"denied",
				"expected a lowercase file ID plus .wav in the project's renders directory",
				r,
			)
		}
		if preview {stats, err = audio.preview(p, root, output, rate, 30 * rate, dir, start, end, listen)} else {stats, err = audio.render(p, root, output, rate, dir, start, end, listen)}
		output = fmt.aprintf("renders/%s", output)
	} else {
		stats, err = audio.render(
			p,
			root,
			output,
			rate,
			start_tick = start,
			end_tick = end,
			listen = listen,
		)
	}
	if err != "" {return failure("audio", err, r)}
	return reply(struct {
		ok:             bool,
		revision:       int,
		output:         string,
		preview:        bool,
		audition:       bool,
		rate, frames:   int,
		peak, rms:      f64,
		clipped_frames: int,
	} {
		true,
		r,
		output,
		preview,
		"edits" in obj || "listen" in obj,
		stats.rate,
		stats.frames,
		stats.peak,
		stats.rms,
		stats.clipped_frames,
	})
}
