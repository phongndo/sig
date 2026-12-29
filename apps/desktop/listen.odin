package main

import "../../src/audio"
import "../../src/model"
import vm "core:mem/virtual"
import s "vendor:sdl3"

// Borrow no strings from retired plan slots. IDs follow a lane through
// reordering, selection changes, linked patterns and undo.
Listen_State :: struct {
	bus:   Mixer_Id,
	lanes: [dynamic]Listen_Row,
}

@(private)
Listen_Row :: struct {
	track, sample: Mixer_Id,
	mute, solo:    bool,
}

@(private)
Listen_Op :: enum {
	Mute,
	Solo,
	Bus,
	Clear,
}

@(private)
listen_id :: proc(id: ^Mixer_Id) -> string {return string(id.data[:id.n])}

@(private)
listen_find :: proc(l: ^Listen_State, track, sample: string) -> int {
	for &row, i in l.lanes {
		if listen_id(&row.track) == track && listen_id(&row.sample) == sample {return i}
	}
	return -1
}

@(private)
listen_valid :: proc(p: ^model.Project, row: ^Listen_Row) -> bool {
	return(
		model.index(p.tracks, listen_id(&row.track)) >= 0 &&
		model.index(p.samples, listen_id(&row.sample)) >= 0 \
	)
}

listen_clear :: proc(e: ^Editor) {
	delete(e.listen.lanes)
	e.listen = {}
}

listen_prune :: proc(e: ^Editor) {
	p := e.current.project
	l := &e.listen
	if l.bus.n > 0 && model.index(p.tracks, listen_id(&l.bus)) < 0 {l.bus = {}}
	for i := len(l.lanes) - 1; i >= 0; i -= 1 {
		if !listen_valid(p, &l.lanes[i]) {unordered_remove(&l.lanes, i)}
	}
}

listen_compile :: proc(
	p: ^model.Project,
	root: string,
	l: ^Listen_State,
	armed_track := "",
	assets: ^audio.Asset_Lease = nil,
) -> (
	^audio.Plan,
	string,
) {
	if p == nil || l == nil || l.bus.n == 0 && len(l.lanes) == 0 {
		return audio.compile_live(p, root, RATE, armed_track, lease = assets, allow_stale = true)
	}
	a: vm.Arena
	defer vm.arena_destroy(&a)
	alloc := vm.arena_allocator(&a)
	spec: audio.Listen
	if l.bus.n > 0 && model.index(p.tracks, listen_id(&l.bus)) >= 0 {spec.bus = listen_id(&l.bus)}
	mute := make([dynamic]audio.Lane_ID, 0, len(l.lanes), alloc)
	solo := make([dynamic]audio.Lane_ID, 0, len(l.lanes), alloc)
	for &row in l.lanes {
		if !listen_valid(p, &row) {continue}
		id := audio.Lane_ID{listen_id(&row.track), listen_id(&row.sample)}
		if row.mute {append(&mute, id)}
		if row.solo {append(&solo, id)}
	}
	spec.mute, spec.solo = mute[:], solo[:]
	return audio.compile_live(p, root, RATE, armed_track, spec, assets, allow_stale = true)
}

listen_audible :: proc(e: ^Editor, track, sample: string) -> bool {
	i := model.index(e.current.project.tracks, track)
	if i < 0 || e.current.plan == nil || !e.current.plan.source_audible[i] {return false}
	own, any_solo := false, false
	for &lane in e.listen.lanes {
		if lane.solo {any_solo = true}
		if listen_id(&lane.track) == track && listen_id(&lane.sample) == sample {
			if lane.mute {return false}
			own = lane.solo
		}
	}
	return !any_solo || own
}

@(private)
listen_button :: proc(op: Listen_Op, row := 0) -> Action {return {
		op = .Listen,
		delta = int(op),
		row = row,
	}}

listen_action :: proc(e: ^Editor, a: Action) {
	if e.current == nil || e.swap.active {return}
	p := e.current.project
	previous := e.listen
	candidate := Listen_State {
		bus = previous.bus,
	}
	candidate.lanes = make([dynamic]Listen_Row, 0, len(previous.lanes) + 1)
	append(&candidate.lanes, ..previous.lanes[:])
	published := false
	defer if !published {delete(candidate.lanes)}
	l := &candidate
	switch Listen_Op(a.delta) {
	case .Mute, .Solo:
		if e.grid.track == nil || a.row < 0 || a.row >= len(p.samples) {return}
		track, sample := e.grid.track.id, p.samples[a.row].id
		i := listen_find(l, track, sample)
		if i < 0 {
			i = len(l.lanes)
			append(&l.lanes, Listen_Row{track = mix_id(track), sample = mix_id(sample)})
		}
		row := &l.lanes[i]
		if Listen_Op(a.delta) == .Mute {row.mute = !row.mute} else {row.solo = !row.solo}
		if !row.mute && !row.solo {unordered_remove(&l.lanes, i)}
	case .Bus:
		if a.row < 0 || a.row >= len(p.tracks) {return}
		id := p.tracks[a.row].id
		if listen_id(&l.bus) == id {l.bus = {}} else {l.bus = mix_id(id)}
	case .Clear:
		if l.bus.n == 0 && len(l.lanes) == 0 {return}
		l.bus = {}
		clear(&l.lanes)
	}
	// Rebuild in an unborrowed slot. No edit, validation transaction or
	// revision bump. Preserve piano-roll selection on the same revision.
	revision := e.current.revision
	selection, focused := e.roll.selection, e.roll.focused
	e.listen = candidate
	if !refresh(e, true) {e.listen = previous; return}
	published = true
	delete(previous.lanes)
	if e.current.revision == revision {
		e.roll.selection, e.roll.focused = selection, focused
	}
}

listen_lane :: proc(c: ^Canvas, e: ^Editor, a: ^Action, i: int, b: Box) {
	if e.grid.track == nil {return}
	j := listen_find(&e.listen, e.grid.track.id, e.current.project.samples[i].id)
	for op, k in ([2]Listen_Op{.Mute, .Solo}) {
		on := j >= 0 && (e.listen.lanes[j].mute if k == 0 else e.listen.lanes[j].solo)
		h := min(20, b.h - 2)
		button := Box{b.x + b.w - 52 + k * 25, b.y + (b.h - h) / 2, 22, h}
		if mixer_switch(
			c,
			button,
			"M" if k == 0 else "S",
			on,
			c.theme.warn if k == 0 else c.theme.accent,
		) {a^ = listen_button(op, i)}
	}
}

listen_key :: proc(e: ^Editor, event: s.KeyboardEvent) -> bool {
	if event.mod & s.KMOD_ALT == {} ||
	   event.mod & (s.KMOD_GUI | s.KMOD_CTRL | s.KMOD_SHIFT) != {} ||
	   e.current == nil ||
	   e.swap.active {return false}
	action: Action
	switch event.key {
	case s.K_M, s.K_S:
		if e.space.focus != .Sequencer && e.space.focus != .Roll {return false}
		action = listen_button(.Mute if event.key == s.K_M else .Solo, e.grid.row)
	case s.K_L:
		if e.space.focus != .Mixer {return false}
		ch := mix_channel(e)
		action = listen_button(.Bus, ch.row) if ch.row >= 0 else listen_button(.Clear)
	case s.K_0:
		action = listen_button(.Clear)
	case:
		return false
	}
	if !event.repeat {listen_action(e, action)}
	return true
}

listen_help :: proc(a: Action) -> string {
	switch Listen_Op(a.delta) {
	case .Mute:
		return "Mute this sample on this track   ·   Option M   ·   Option 0 clears listening"
	case .Solo:
		return "Solo this sample on this track   ·   Option S   ·   Option 0 clears listening"
	case .Bus:
		return "Listen through this bus only   ·   Option L   ·   Keeps the saved mix"
	case .Clear:
		return "Clear all temporary lane and bus listening   ·   Option 0"
	}
	return ""
}

// The saved mix stays authoritative for exports. Use the usual track-count
// slot so neither the status text nor the device indicator moves.
listen_footer :: proc(c: ^Canvas, e: ^Editor, a: ^Action) -> bool {
	if len(e.listen.lanes) == 0 && e.listen.bus.n == 0 {return false}
	b := Box{c.w - 300, c.h - FOOT + 1, 168, FOOT - 1}
	if mixer_switch(c, b, "Listen · Export unchanged", true, c.theme.warn) {
		a^ = listen_button(.Clear)
	}
	return true
}

// A swapped note follows the chosen sound in the comparison. Any pre-existing
// target notes on the same track now share that lane, as in the proposed edit.
listen_compare :: proc(e: ^Editor, slot: ^Snapshot, p: ^model.Project, index: int) {
	spec := e.listen
	owned := len(spec.lanes) > 0 && e.grid.track != nil
	defer if owned {delete(spec.lanes)}
	if owned {
		track := e.grid.track.id
		from, to := p.samples[e.swap.source].id, p.samples[index].id
		spec.lanes = make([dynamic]Listen_Row, 0, len(e.listen.lanes))
		for row in e.listen.lanes {
			v := row
			if string(v.track.data[:v.track.n]) == track {
				if string(v.sample.data[:v.sample.n]) == to {continue}
				if string(v.sample.data[:v.sample.n]) == from {v.sample = mix_id(to)}
			}
			append(&spec.lanes, v)
		}
	}
	prepare_snapshot(slot, p, e.root, &spec)
}
