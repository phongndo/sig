// Project presets are data. The importer, query path, template copier and
// exporter have no plug-in loader and never infer an executable from a class.
package api

import "../files"
import "../model"
import "../pluginstate"
import "../session"
import "core:crypto/sha2"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:strings"

#assert(model.MAX_PRESET_BYTES == pluginstate.MAX_STATE_BYTES)

@(private)
preset_digest :: proc(data: []byte) -> string {
	ctx: sha2.Context_256
	digest: [sha2.DIGEST_SIZE_256]byte
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, digest[:])
	return string(hex.encode(digest[:]))
}

@(private)
preset_leaf :: proc(p: model.Plugin_Preset) -> string {
	return fmt.aprintf("%s.sigstate", p.sha256)
}

@(private)
preset_read_leaf :: proc(assets: files.Directory, p: model.Plugin_Preset) -> ([]byte, string) {
	if !model.valid_preset_sha256(p.sha256) ||
	   !model.valid_plugin_class(p.format, p.class_id) {return nil, "invalid preset metadata"}
	data, err := files.read_leaf(assets, preset_leaf(p), min(p.bytes, model.MAX_PRESET_BYTES))
	if err != "" {return nil, "missing, inaccessible or oversized preset"}
	if len(data) != p.bytes || preset_digest(data) != p.sha256 {
		return nil, "preset content differs from project"
	}
	if _, why := pluginstate.decode(p.format, p.class_id, data); why != "" {return nil, why}
	return data, ""
}

// Recheck the captured metadata when explicitly recalling or exporting a
// sound. The caller owns the bytes. A directory replacement cannot redirect
// the read to a second file after validation.
read_preset :: proc(root: string, p: model.Plugin_Preset) -> ([]byte, string) {
	fd, err := files.open_dir(root)
	if err != "" {return nil, "cannot open preset project"}
	defer files.close(fd)
	assets := files.directory_child(fd, "assets")
	if assets == files.INVALID {return nil, "missing or symlinked preset assets"}
	defer files.close(assets)
	return preset_read_leaf(assets, p)
}

@(private)
preset_import :: proc(
	s: ^session.State,
	b: session.Batch,
	obj: json.Object,
	assets: files.Directory,
	captured: []byte,
) -> (
	created, problem: string,
) {
	// A desktop snapshot may live across many gestures. Keep the class
	// identity, never the decoded native payload, in its arena.
	caller := context.allocator
	payload: vm.Arena
	defer vm.arena_destroy(&payload)
	data: []byte
	format, class: string
	{
		context.allocator = vm.arena_allocator(&payload)
		raw := captured
		if len(raw) == 0 {
			path, _ := obj["path"].(string)
			err: string
			raw, err = files.read(path, model.MAX_PRESET_BYTES)
			if err != "" {return "", strings.clone(err, caller)}
		}
		kind, state, why := pluginstate.inspect(raw)
		if why != "" {return "", strings.clone(why, caller)}
		data, format, class = raw, kind, strings.clone(state.id, caller)
	}
	p := model.Plugin_Preset {
		format   = format,
		class_id = class,
		sha256   = preset_digest(data),
		bytes    = len(data),
	}
	p.id, _ = obj["id"].(string)
	p.track, _ = obj["track"].(string)
	p.name, _ = obj["name"].(string)
	replace, _ := obj["replace"].(bool)
	if replace {
		if i := model.index(s.project.plugin_presets, p.id); i >= 0 {
			old := s.project.plugin_presets[i]
			if "track" not_in obj {p.track = old.track}
			if "name" not_in obj {p.name = old.name}
		}
	}
	if p.name == "" {p.name = p.id}
	work := b
	work.commands = []session.Command{session.Preset_Import{preset = p, replace = replace}}
	if rejected := session.apply(s, work); rejected != "" {return "", rejected}
	// State is immutable even across undo, redo and replace. An existing
	// file can be shared only after a byte-for-byte comparison.
	leaf := preset_leaf(p)
	context.allocator = vm.arena_allocator(&payload)
	if stored, read_err := files.read_leaf(assets, leaf, p.bytes); read_err == "" {
		if string(stored) != string(data) {return "", "preset asset damaged or changed"}
		return "", ""
	}
	if publish_err := files.publish_leaf(assets, leaf, data); publish_err != "" {
		context.allocator = caller
		return "", fmt.aprintf("cannot create preset asset (%s)", publish_err)
	}
	return leaf, ""
}

@(private)
preset_export :: proc(
	root: string,
	p: ^model.Project,
	revision: int,
	obj: json.Object,
) -> (
	[]byte,
	bool,
) {
	id, _ := obj["id"].(string)
	index := model.index(p.plugin_presets, id)
	if index < 0 {return failure("invalid", "unknown plug-in preset", revision)}
	preset := p.plugin_presets[index]
	data, why := read_preset(root, preset)
	if why != "" {return failure("asset", why, revision)}
	output, _ := obj["output"].(string)
	if publish_err := files.publish(output, data);
	   publish_err != "" {return failure("io", publish_err, revision)}
	return reply(struct {
		ok:                 bool,
		revision:           int,
		id, output, sha256: string,
		bytes:              int,
	}{true, revision, id, output, preset.sha256, len(data)})
}

// Inspection is cheap even for a bank of large sounds. Only explicit
// operations decode and verify opaque payloads.
@(private)
preset_unavailable :: proc(root: string, presets: []model.Plugin_Preset) -> []string {
	if len(presets) == 0 {return nil}
	missing: [dynamic]string
	dir, _ := files.open_dir(root)
	defer files.close(dir)
	assets := files.INVALID
	if dir != files.INVALID {assets = files.directory_child(dir, "assets")}
	defer files.close(assets)
	for p in presets {
		if r, why := files.open_leaf_reader(assets, preset_leaf(p), p.bytes); why == "" {
			size := r.size
			files.close_reader(&r)
			if size == p.bytes {continue}
		}
		append(&missing, p.id)
	}
	return missing[:]
}

// Keep transient memory proportional to the largest sound, not the bank.
@(private)
copy_preset :: proc(input, output: files.Directory, p: model.Plugin_Preset) -> string {
	caller := context.allocator
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	data, why := preset_read_leaf(input, p)
	if why == "" {why = files.publish_leaf(output, preset_leaf(p), data)}
	if why != "" {return fmt.aprintf("preset %s: %s", p.id, why, allocator = caller)}
	return ""
}
