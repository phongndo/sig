package api

import "../audio"
import "../files"
import "../library"
import "../model"
import "core:encoding/json"
import "core:fmt"
import "core:os"

// MCP calls have already passed the explicit directory grant check. The
// per-user default is resolved only for local tools and the desktop.
@(private)
library_root :: proc(grants: Grants) -> (string, string) {
	if grants.library_dir != "" {return grants.library_dir, ""}
	return library.user_root()
}

@(private)
library_list :: proc(dir: string, obj: json.Object) -> ([]byte, bool) {
	search, _ := obj["search"].(string)
	offset := number(obj, "offset", 0)
	limit := number(obj, "limit", QUERY_DEFAULT_LIMIT)
	if limit < 1 || limit > QUERY_MAX_LIMIT {return failure("invalid", "limit must be 1..512")}
	if search != "" && !model.valid_name(search) {
		return failure("invalid", "search must be 1..128 printable UTF-8 bytes")
	}
	catalog, err := library.scan(dir)
	if err != "" {return failure("io", err)}
	page := make([dynamic]library.Entry, 0, limit)
	total := 0
	for entry in catalog.entries {
		if !library.matches(entry, search) {continue}
		if total >= offset && len(page) < limit {append(&page, entry)}
		total += 1
	}
	return reply(struct {
		ok:                             bool,
		total, offset, limit, returned: int,
		has_more, truncated:            bool,
		skipped:                        int,
		items:                          []library.Entry,
	} {
		true,
		total,
		offset,
		limit,
		len(page),
		offset + len(page) < total,
		catalog.truncated,
		catalog.skipped,
		page[:],
	})
}

@(private)
library_add :: proc(dir: string, obj: json.Object) -> ([]byte, bool) {
	path, ok := obj["path"].(string)
	if !ok {return failure("invalid", "source path is required")}
	_, name := os.split_path(path)
	target := obj["destination"].(string) or_else name
	data, err := files.read(path, audio.MAX_FILE_BYTES)
	if err != "" {return failure("io", err)}
	return publish_sample(dir, target, data)
}

// Called under the same revision check and directory lock as a project edit.
// This writes only the external copy, never the project or its history.
@(private)
library_save :: proc(
	dir: string,
	fd: files.Directory,
	p: ^model.Project,
	revision: int,
	obj: json.Object,
) -> (
	[]byte,
	bool,
) {
	id, _ := obj["id"].(string)
	i := model.index(p.samples, id)
	if i < 0 {return failure("invalid", "unknown sample", revision)}
	if p.samples[i].kind != "" {return failure("invalid", "library save requires a WAV", revision)}
	assets := files.directory_child(fd, "assets")
	if assets == files.INVALID {return failure("project", "cannot open project assets", revision)}
	defer files.close(assets)
	leaf := fmt.aprintf("%s.wav", id)
	data, err := files.read_leaf(assets, leaf, audio.MAX_FILE_BYTES)
	if err != "" {return failure("io", err, revision)}
	return publish_sample(dir, obj["path"].(string) or_else leaf, data, revision)
}

@(private)
publish_sample :: proc(dir, path: string, data: []byte, revision := -1) -> ([]byte, bool) {
	if err := library.save(dir, path, data); err != "" {return failure("invalid", err, revision)}
	return reply(struct {
		ok:              bool,
		path:            string,
		bytes, revision: int,
	}{true, path, len(data), revision})
}
