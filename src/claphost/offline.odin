package claphost

// An absent render extension means the plug-in has no mode preference.
set_offline :: proc(inst: ^Instance) -> Error {
	return set_render_mode(inst, true)
}

set_render_mode :: proc(inst: ^Instance, offline: bool) -> Error {
	if inst == nil || inst.state != .Initialized {return .Invalid_State}
	render := (^Plugin_Render)(inst.plugin.get_extension(inst.plugin, "clap.render"))
	if render != nil {
		if render.has_hard_realtime_requirement == nil ||
		   render.set == nil ||
		   (offline && render.has_hard_realtime_requirement(inst.plugin)) ||
		   !render.set(inst.plugin, i32(offline)) {
			return .Unsupported_Extension
		}
	}
	return .None
}

// Only query from the host thread outside a processing call. An offline
// instance remains active between successive process calls.
timing :: proc(inst: ^Instance) -> (latency, tail: int) {
	if inst == nil || inst.state != .Active && inst.state != .Processing {return}
	p := inst.plugin
	lat := (^Plugin_Frame_Count)(p.get_extension(p, "clap.latency"))
	if lat != nil && lat.get != nil {latency = int(lat.get(p))}
	end := (^Plugin_Frame_Count)(p.get_extension(p, "clap.tail"))
	if end != nil && end.get != nil {tail = int(end.get(p))}
	return
}

accepts_notes :: proc(inst: ^Instance) -> bool {
	return inst != nil && inst.state == .Initialized && inst.ports.note_dialect != 0
}
