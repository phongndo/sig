#+feature dynamic-literals
package api

import "../model"
import "core:encoding/json"

// Insert an empty unity-gain track in the existing main path. Keep all
// parallel sends and any downstream processing. The caller submits this as
// one normal apply request, tied to the revision used to choose the output.
bus_batch :: proc(p: ^model.Project, revision: int, source, id, name: string) -> ([]byte, string) {
	if p == nil || model.index(p.tracks, source) < 0 {return nil, "unknown source track"}
	if !model.valid_id(id) || !model.valid_name(name) {return nil, "invalid bus ID or name"}
	if model.index(p.tracks, id) >= 0 {return nil, "duplicate track"}
	if len(p.tracks) >= model.MAX_ITEMS {return nil, "track limit reached"}
	if len(p.routes) >= model.MAX_ROUTES {return nil, "route limit reached"}
	commands := json.Array {
		json.Object{"op" = "track.create", "id" = id, "name" = name},
		json.Object{"op" = "mixer.route", "track" = source, "output" = id},
	}
	for r in p.routes {
		if !r.send && r.source == source {
			append(
				&commands,
				json.Object{"op" = "mixer.route", "track" = id, "output" = r.destination},
			)
			break
		}
	}
	batch := json.Object {
		"version"           = i64(1),
		"expected_revision" = i64(revision),
		"commands"          = commands,
	}
	data, err := json.unparse(batch)
	if err != nil {return nil, "cannot encode bus commands"}
	return transmute([]byte)data, ""
}
