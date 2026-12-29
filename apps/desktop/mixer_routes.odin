package main

import "../../src/api"
import "../../src/model"
import "core:fmt"

// A routing menu can stay open across many frames. Validate only requested
// rows, once per source and snapshot. Never cache pointers into a project.
@(private)
Route_Status :: enum {
	Unknown,
	Ready,
	Source,
	In_Use,
	Feedback,
	Full,
	Gain,
	Invalid,
}

@(private)
Route_Choices :: struct {
	revision, source: int,
	inode:            u128,
	status:           [model.MAX_ITEMS + 1][3]Route_Status,
}

@(private)
mix_send_index :: proc(p: ^model.Project, ch: ^Mixer_Channel, dst: int) -> int {
	if dst < 0 || dst >= len(p.tracks) {return -1}
	for idx in ch.sends[:ch.send_count] {
		if p.routes[idx].destination == p.tracks[dst].id {return idx}
	}
	return -1
}

@(private)
mix_route_status :: proc(e: ^Editor, ch: ^Mixer_Channel, dst: int, op: Mix_Op) -> Route_Status {
	p := e.current.project
	if ch.row < 0 || dst < -1 || dst >= len(p.tracks) {return .Invalid}
	if dst == ch.row {return .Source}
	if op == .Set_Send && dst < 0 {return .Invalid}
	cache := &e.mix.choices
	if cache.revision != e.current.revision || cache.source != ch.row || cache.inode != e.inode {
		cache^ = {
			revision = e.current.revision,
			source   = ch.row,
			inode    = e.inode,
		}
	}
	column := 0 if op == .Set_Output else (1 if op == .Parallel else 2)
	entry := &cache.status[dst + 1][column]
	if entry^ == .Unknown {entry^ = mix_try_route(p, ch, dst, op)}
	return entry^
}

// Include muted paths, sends and indirect ancestors. Use the same graph
// validator as the final batch, including its coherent path gain limit.
@(private)
mix_try_route :: proc(
	p: ^model.Project,
	ch: ^Mixer_Channel,
	dst: int,
	op: Mix_Op,
) -> Route_Status {
	main := op == .Set_Output
	if ch.output == dst {return .Ready if main else .In_Use}
	if mix_send_index(p, ch, dst) >= 0 {return .Ready if op == .Parallel else .In_Use}
	if !main && dst >= 0 && len(p.routes) >= model.MAX_ROUTES {return .Full}
	routes: [model.MAX_ROUTES + 1]model.Route
	count := 0
	for r in p.routes {
		if r.source == ch.id && !r.send && (main || dst < 0) {continue}
		routes[count] = r
		count += 1
	}
	tracks := p.tracks
	copy_tracks: [model.MAX_ITEMS]model.Track
	if dst >= 0 {
		if count >= model.MAX_ROUTES {return .Full}
		gain := SEND_INFO.initial if op == .Set_Send else 0.0
		routes[count] = {ch.id, p.tracks[dst].id, gain, !main}
		count += 1
	} else if !main {
		// Master cannot be a send. Add it as the new primary while
		// retaining the previous primary at its existing level.
		copy(copy_tracks[:], tracks)
		tracks = copy_tracks[:len(tracks)]
		routes[count] = {ch.id, tracks[ch.output].id, tracks[ch.row].output_gain_db, true}
		count += 1
		tracks[ch.row].output_gain_db = 0
	}
	_, why := model.compile_routing(tracks, routes[:count])
	switch why {
	case "":
		return .Ready
	case "routing cycle detected":
		return .Feedback
	case "routing path gain exceeds 48 dB limit":
		return .Gain
	}
	return .Invalid
}

@(private)
mix_status_label :: proc(status: Route_Status) -> string {
	switch status {
	case .Unknown, .Invalid:
		return "Unavailable"
	case .Ready:
		return ""
	case .Source:
		return "Source"
	case .In_Use:
		return "In use"
	case .Feedback:
		return "Feedback"
	case .Full:
		return "Route limit"
	case .Gain:
		return "Gain limit"
	}
	return ""
}

@(private)
mix_route :: proc(e: ^Editor, ch: ^Mixer_Channel, dst: int, op: Mix_Op) {
	if status := mix_route_status(e, ch, dst, op); status != .Ready {
		notice(e, mix_status_label(status), true)
		return
	}
	p := e.current.project
	accepted := false
	target := p.tracks[dst].id if dst >= 0 else ""
	Main :: struct {
		op, track, output: string,
	}
	Send :: struct {
		op, track, output: string,
		gain_db:           f64,
	}
	Level :: struct {
		op, track: string,
		gain_db:   f64,
	}
	if op == .Set_Output {
		if ch.output == dst {return}
		accepted = edit(e, encode(Main{"mixer.route", ch.id, target}))
	} else if dst < 0 {
		feed := Send{"mixer.send", ch.id, p.tracks[ch.output].id, p.tracks[ch.row].output_gain_db}
		accepted = edit(
			e,
			fmt.tprint(
				encode(Main{"mixer.route", ch.id, ""}),
				encode(feed),
				encode(Level{"mixer.output_gain", ch.id, 0}),
				sep = ",",
			),
		)
	} else if mix_send_index(p, ch, dst) >= 0 {
		accepted = edit(e, encode(Main{"mixer.remove_send", ch.id, target}))
	} else {
		accepted = edit(
			e,
			encode(Send{"mixer.send", ch.id, target, SEND_INFO.initial if op == .Set_Send else 0}),
		)
	}
	if accepted &&
	   op ==
		   .Set_Send {on_edited(e, Mixer_Page.Channel, proc(e: ^Editor, page: Mixer_Page) {mix_page(&e.mix, page)})}
}

@(private)
mix_new_bus :: proc(e: ^Editor, ch: ^Mixer_Channel) {
	if ch.row < 0 {return}
	p := e.current.project
	// Match name and ID numbers when possible, even after renames and undo.
	for n in 1 ..= 2 * len(p.tracks) + 1 {
		id, name := fmt.tprintf("bus-%d", n), fmt.tprintf("Bus %d", n)
		if model.index(p.tracks, id) >= 0 {continue}
		used := false
		for t in p.tracks {if t.name == name {used = true; break}}
		if used {continue}
		data: []byte
		why: string
		{
			context.allocator = context.temp_allocator
			data, why = api.bus_batch(p, e.current.revision, ch.id, id, name)
		}
		if why != "" {notice(e, why, true); return}
		if submit_edit(e, "apply", string(data)) {on_edited(e, len(p.tracks), bus_done)}
		return
	}
}

@(private)
bus_done :: proc(e: ^Editor, index: int) {
	mix_focus(e, index)
	if !e.mix.wide {e.mix.open = false}
	notice(e, fmt.tprintf("Routed through %s", e.current.project.tracks[index].name))
}
