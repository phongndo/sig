package api

import "../audio"
import "../model"
import "core:encoding/json"

@(private)
parse_listen :: proc(p: ^model.Project, obj: json.Object) -> (audio.Listen, string) {
	raw, present := obj["listen"]
	if !present {return {}, ""}
	spec, ok := raw.(json.Object)
	if !ok || len(spec) == 0 {return {}, "listen requires bus, mute or solo"}
	listen: audio.Listen
	for key, value in spec {
		switch key {
		case "bus":
			id, is_id := value.(string)
			if !is_id || !model.valid_id(id) {return {}, "invalid listen bus ID"}
			listen.bus = id
		case "mute", "solo":
			rows, is_array := value.(json.Array)
			if !is_array ||
			   len(rows) == 0 ||
			   len(rows) >
				   model.MAX_ITEMS *
					   model.MAX_ITEMS {return {}, "listen mute and solo require nonempty lane arrays"}
			lanes := make([]audio.Lane_ID, len(rows))
			for row, i in rows {
				lane, is_lane := row.(json.Object)
				if !is_lane || len(lane) != 2 {return {}, "listen lane requires track and sample"}
				if why := arguments(lane, "track", "sample"); why != "" {return {}, why}
				lanes[i] = {lane["track"].(string), lane["sample"].(string)}
			}
			if key == "mute" {listen.mute = lanes} else {listen.solo = lanes}
		case:
			return {}, "unexpected listen argument"
		}
	}
	return listen, audio.validate_listen(p, listen)
}
