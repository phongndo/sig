// All values belong to a session/request arena. Strings and published
// snapshots are immutable. Never reset the arena while a reader holds them.
package session

import "../model"
import "core:fmt"
import "core:slice"

SCHEMA :: 19
MAX_HISTORY :: 16
MAX_COMMANDS :: 4096
MAX_NOTE_SCANS :: 8 * model.MAX_NOTES
// Account for both the initial draft and a full replacement. Repeated
// clone/remove cycles must not amplify a short request into unbounded copies.
NOTE_BUDGET :: 2 * model.MAX_NOTES + MAX_COMMANDS
MAX_REVISION :: 9_007_199_254_740_991

State :: struct {
	schema, revision:   int,
	project:            model.Project,
	undo, redo:         []Snapshot,
	origin, request_id: string,
}
Snapshot :: struct {
	project:            model.Project,
	origin, request_id: string,
}

create :: proc(name: string) -> State {
	return State {
		schema = SCHEMA,
		project = {name = name, tempo_milli = 120000, meter = {4, 4}},
		origin = "create",
	}
}

Track_Create :: struct {
	id, name: string,
}
Track_Rename :: struct {
	id, name: string,
}
Track_MIDI_Channel :: struct {
	id:      string,
	channel: int,
}
Track_Remove :: struct {
	id: string,
}
Pattern_Create :: struct {
	id, name: string,
	bars:     int,
}
Pattern_Clone :: struct {
	id, name, source: string,
}
Pattern_Rename :: struct {
	id, name: string,
}
Pattern_Resize :: struct {
	id:     string,
	length: int,
}
Pattern_Remove :: struct {
	id: string,
}
Note_Insert :: struct {
	pattern, id, sample: string,
	tick, key, velocity: int,
	duration:            Maybe(int),
}
Note_Update :: distinct Note_Insert
Note_Patch :: struct {
	pattern, id:                   string,
	sample:                        Maybe(string),
	tick, key, velocity, duration: Maybe(int),
}
Note_Replace_Sample :: struct {
	pattern, source, sample: string,
}
Note_Quantize :: struct {
	pattern, sample:                    string,
	from_tick, to_tick, grid, strength: int,
}
Note_Duration :: struct {
	pattern, id: string,
	duration:    int,
}
Sound_Create :: struct {
	id, name, kind: string,
}
Sound_Preset :: struct {
	sample, preset: string,
}
Sample_Loop :: struct {
	sample:               string,
	loop_start, loop_end: int,
}
Note_Remove :: struct {
	pattern, id: string,
}
Clip_Insert :: struct {
	id, track, pattern: string,
	tick:               int,
	muted:              Maybe(bool),
}
Clip_Assign :: struct {
	id, pattern: string,
}
Clip_Mute :: struct {
	id:    string,
	value: bool,
}
Clip_Move :: struct {
	id, track: string,
	tick:      int,
}
Clip_Retrack :: struct {
	id, track: string,
}
Clip_Remove :: struct {
	id: string,
}
Mixer_Set :: struct {
	track:        string,
	gain_db, pan: f64,
}
Mixer_Mute :: struct {
	track: string,
	value: bool,
}
Mixer_Solo :: struct {
	track: string,
	value: bool,
}
Meter :: struct {
	numerator, denominator: int,
}
Tempo :: struct {
	tempo_milli: int,
}
Tempo_Set :: struct {
	tick, tempo_milli: int,
}
Tempo_Remove :: struct {
	tick: int,
}
// MIDI adoption replaces the conductor track in one validated edit.
// Individual timing changes use tempo.set and tempo.remove.
Tempo_Import :: struct {
	tempo_milli: int,
	points:      []model.Tempo_Point,
}
// Only the local importer can supply a new asset.
Import :: struct {
	id, name: string,
}
// Only a trusted local bounce can create or replace a print. Clients
// can control an existing lane without referring to any file.
Lane_Freeze :: struct {
	lane: model.Frozen_Lane,
}
Track_Print :: struct {
	print: model.Channel_Print,
}
Print_Bypass :: struct {
	track: string,
	value: bool,
}
Print_Remove :: struct {
	track: string,
}

Lane_Bypass :: struct {
	track, sample: string,
	bypassed:      bool,
}
Lane_Thaw :: struct {
	track, sample: string,
}
Preset_Import :: struct {
	preset:  model.Plugin_Preset,
	replace: bool,
}
Preset_Assign :: struct {
	id, track: string,
}
Preset_Rename :: struct {
	id, name: string,
}
Preset_Remove :: struct {
	id: string,
}
Command :: union {
	Track_Create,
	Track_Rename,
	Track_MIDI_Channel,
	Track_Delay,
	Track_CC_Fanout,
	Track_Remove,
	Articulation_Set,
	Articulation_Remove,
	Pattern_Create,
	Pattern_Clone,
	Pattern_Rename,
	Pattern_Resize,
	Pattern_Remove,
	Expression_Insert,
	Expression_Update,
	Expression_Remove,
	Expression_Import,
	Note_Insert,
	Note_Update,
	Note_Patch,
	Note_Articulation,
	Note_Replace_Sample,
	Note_Quantize,
	Note_Transform,
	Note_Phrase,
	Note_Remove,
	Note_Duration,
	Sound_Create,
	Sound_Preset,
	Sample_Loop,
	Clip_Create,
	Clip_Duplicate,
	Clip_Resize,
	Clip_Comp,
	Clip_Split,
	Clip_Trim,
	Clip_Align,
	Clip_Fade,
	Clip_Insert,
	Clip_Assign,
	Clip_Mute,
	Clip_Move,
	Clip_Retrack,
	Clip_Remove,
	Arrangement_Repeat,
	Mixer_Set,
	Mixer_Mute,
	Mixer_Solo,
	Mixer_Output_Gain,
	Mixer_Route,
	Mixer_Send,
	Mixer_Remove_Send,
	Automation_Set,
	Automation_Splice,
	Automation_Remove,
	Automation_Bypass,
	Effect_Insert,
	Effect_Remove,
	Effect_Bypass,
	Effect_Move,
	Effect_Asset,
	Parameter_Set,
	Macro_Set,
	Macro_Remove,
	Macro_Link,
	Macro_Unlink,
	Macro_Value,
	Plugin_Slot_Insert,
	Plugin_Slot_Remove,
	Plugin_Slot_Bypass,
	Plugin_Slot_Param,
	Plugin_Slot_Preset,
	Track_Color_Set,
	Group_Set,
	Group_Remove,
	Group_Collapse,
	Note_Detail_Set,
	Tempo,
	Tempo_Set,
	Tempo_Remove,
	Tempo_Import,
	Meter,
	Meter_Set,
	Meter_Remove,
	Meter_Import,
	Import,
	Lane_Freeze,
	Lane_Bypass,
	Lane_Thaw,
	Track_Print,
	Print_Bypass,
	Print_Remove,
	Preset_Import,
	Preset_Assign,
	Preset_Rename,
	Preset_Remove,
}
Batch :: struct {
	commands:           []Command,
	origin, request_id: string,
	dry_run:            bool,
	expected_revision:  Maybe(int),
}

metadata_ok :: proc(origin, request_id: string) -> bool {
	return(
		(origin == "" || model.valid_name(origin)) &&
		(request_id == "" || model.valid_name(request_id)) \
	)
}

validate :: proc(s: ^State) -> string {
	if s.schema != SCHEMA {return "unsupported project schema"}
	if !metadata_ok(s.origin, s.request_id) {return "invalid revision metadata"}
	if s.revision < 0 ||
	   s.revision > MAX_REVISION ||
	   len(s.undo) + len(s.redo) >
		   min(MAX_HISTORY, s.revision) {return "invalid revision or history depth"}
	if err := model.validate(&s.project); err != "" {return err}
	for stack in ([2][]Snapshot{s.undo, s.redo}) {
		for &entry in stack {
			if !metadata_ok(entry.origin, entry.request_id) {return "invalid history metadata"}
			if err := model.validate(&entry.project); err != "" {return err}
		}
	}
	return ""
}

precondition :: proc(s: ^State, expected: Maybe(int)) -> string {
	if r, ok := expected.?;
	   ok && r != s.revision {return fmt.aprintf("expected revision %d, found %d", r, s.revision)}
	if s.revision >= MAX_REVISION {return "revision limit reached"}
	return ""
}

push :: proc(stack: []Snapshot, s: ^State) -> []Snapshot {
	n := min(len(stack) + 1, MAX_HISTORY)
	next := make([]Snapshot, n)
	copy(next, stack[len(stack) - (n - 1):])
	next[n - 1] = {s.project, s.origin, s.request_id}
	return next
}

travel :: proc(s: ^State, redo: bool, expected: Maybe(int), origin: string) -> string {
	if !metadata_ok(origin, "") {return "invalid origin"}
	if err := precondition(s, expected); err != "" {return err}
	from, to := &s.undo, &s.redo
	if redo {from, to = to, from}
	if len(from^) == 0 {return "history exhausted"}
	item := from^[len(from^) - 1]
	to^ = push(to^, s)
	from^ = from^[:len(from^) - 1]
	s.project = item.project
	s.origin, s.request_id = origin, ""
	s.revision += 1
	return ""
}

// Clone the editable arrays once per transaction. Tombstones keep note
// indices stable across a batch. Compaction preserves tie order.
Lane :: struct {
	notes:      [dynamic]model.Note,
	expression: [dynamic]model.Expression_Event,
	by_id:      map[string]int,
}
Draft :: struct {
	tempo:                model.Clock,
	tempo_edit:           [dynamic]model.Tempo_Point,
	meters:               model.Meter_Map,
	meter_edit:           [dynamic]model.Meter_Point,
	tracks:               [dynamic]model.Track,
	patterns:             [dynamic]model.Pattern,
	clips:                [dynamic]model.Clip,
	samples:              [dynamic]model.Sample,
	routes:               [dynamic]model.Route,
	effects:              [dynamic]model.Effect,
	automation:           [dynamic]model.Automation_Lane,
	plugin_presets:       [dynamic]model.Plugin_Preset,
	freezes:              [dynamic]model.Frozen_Lane,
	blends:               [dynamic]model.Blend,
	prints:               [dynamic]model.Channel_Print,
	track_delays:         [dynamic]model.Track_Delay,
	articulations:        [dynamic]model.Articulation,
	cc_fanout:            [dynamic]model.CC_Fanout,
	macros:               [dynamic]model.Macro,
	plugin_slots:         [dynamic]model.Plugin_Slot,
	track_colors:         [dynamic]model.Track_Color,
	track_groups:         [dynamic]model.Track_Group,
	note_details:         [dynamic]model.Note_Detail,
	submitted_points:     int,
	curve_buffers:        map[Curve_Key][]model.Automation_Point,
	lanes:                map[string]^Lane,
	allocated_notes:      int,
	allocated_expression: int,
	scanned_notes:        int,
	audio:                map[string]model.Audio_Clip,
	lookup:               Recording_Lookup,
}

add_lane :: proc(d: ^Draft, id: string, notes: []model.Note) -> bool {
	live := 0
	for note in notes {if note.id != "" {live += 1}}
	if d.allocated_notes + live > NOTE_BUDGET {return false}
	d.allocated_notes += live
	l := new(Lane)
	l.notes = make([dynamic]model.Note, 0, live)
	l.by_id = make(map[string]int, live)
	for n in notes {
		if n.id == "" {continue}
		l.by_id[n.id] = len(l.notes)
		append(&l.notes, n)
	}
	d.lanes[id] = l
	return true
}

apply :: proc(
	s: ^State,
	b: Batch,
	lookup := Recording_Lookup{},
	imported: []Note_Insert = nil,
) -> string {
	if err := precondition(s, b.expected_revision); err != "" {return err}
	if len(b.commands) < 1 || len(b.commands) > MAX_COMMANDS {return "expected 1..4096 commands"}
	if len(imported) > model.MAX_NOTES {return "too many notes"}
	if !metadata_ok(b.origin, b.request_id) {return "invalid origin or request ID"}
	p := s.project
	d := Draft {
		tempo          = model.clock(&p),
		meters         = model.meter_map(&p),
		tracks         = slice.clone_to_dynamic(p.tracks),
		patterns       = slice.clone_to_dynamic(p.patterns),
		clips          = slice.clone_to_dynamic(p.clips),
		samples        = slice.clone_to_dynamic(p.samples),
		routes         = slice.clone_to_dynamic(p.routes),
		effects        = slice.clone_to_dynamic(p.effects),
		automation     = slice.clone_to_dynamic(p.automation),
		plugin_presets = slice.clone_to_dynamic(p.plugin_presets),
		freezes        = slice.clone_to_dynamic(p.freezes),
		blends         = slice.clone_to_dynamic(p.blends),
		prints         = slice.clone_to_dynamic(p.prints),
		track_delays   = slice.clone_to_dynamic(p.track_delays),
		articulations  = slice.clone_to_dynamic(p.articulations),
		cc_fanout      = slice.clone_to_dynamic(p.cc_fanout),
		macros         = slice.clone_to_dynamic(p.macros),
		plugin_slots   = slice.clone_to_dynamic(p.plugin_slots),
		track_colors   = slice.clone_to_dynamic(p.track_colors),
		track_groups   = slice.clone_to_dynamic(p.track_groups),
		note_details   = slice.clone_to_dynamic(p.note_details),
		lanes          = make(map[string]^Lane),
		lookup         = lookup,
		audio          = make(map[string]model.Audio_Clip, len(p.audio_clips)),
	}
	for a in p.audio_clips {d.audio[a.id] = a}
	for pat in p.patterns {
		if !add_lane(&d, pat.id, pat.notes) {return "too many notes"}
		if why := copy_expression(&d, pat.id, pat.expression); why != "" {return why}
	}
	for cmd, i in b.commands {
		if err := edit(&d, cmd); err != "" {return fmt.aprintf("commands[%d]: %s", i, err)}
	}
	// Only MIDI import and clip freeze supply this bounded internal suffix.
	// Reuse note.insert without allocating a command union per note.
	for note, i in imported {
		// Reserve once per new pattern. Growth would retain all intermediate
		// note buffers and ID maps until the snapshot's arena is reset.
		if i == 0 || note.pattern != imported[i - 1].pattern {
			if l := d.lanes[note.pattern]; l != nil && len(l.notes) == 0 {
				end := i + 1
				for end < len(imported) && imported[end].pattern == note.pattern {end += 1}
				reserve(&l.notes, end - i)
				reserve(&l.by_id, end - i)
			}
		}
		if err := edit(&d, note); err != "" {
			return fmt.aprintf("commands[%d]: %s", len(b.commands) + i, err)
		}
	}
	for &pat in d.patterns {
		l := d.lanes[pat.id]
		end := 0
		for n in l.notes {
			if n.id != "" {l.notes[end] = n; end += 1}
		}
		pat.notes = l.notes[:end]
		pat.expression = l.expression[:]
	}
	regions := make([]model.Audio_Clip, len(d.audio))
	count := 0
	for _, a in d.audio {
		regions[count] = a
		count += 1
	}
	slice.sort_by(regions, proc(a, b: model.Audio_Clip) -> bool {return a.id < b.id})
	p = model.Project {
		p.name,
		d.tempo.base_milli,
		d.tracks[:],
		d.patterns[:],
		d.clips[:],
		d.samples[:],
		d.routes[:],
		d.effects[:],
		regions,
		d.meters.base,
		d.automation[:],
		d.plugin_presets[:],
		d.freezes[:],
		d.blends[:],
		d.prints[:],
		d.tempo.points,
		d.meters.points,
		d.track_delays[:],
		d.articulations[:],
		d.cc_fanout[:],
		d.macros[:],
		d.plugin_slots[:],
		d.track_colors[:],
		d.track_groups[:],
		d.note_details[:],
	}
	// Dropping a lane's last placement cannot strand an unselectable
	// print. Compact only the draft, once after all moves and inserts.
	if len(s.project.freezes) > 0 {
		at := 0
		for &f in p.freezes {
			if model.index(p.tracks, f.track) < 0 ||
			   model.freeze_presence(&p, &f) == .Absent &&
				   model.freeze_presence(&s.project, &f) != .Absent {continue}
			p.freezes[at] = f
			at += 1
		}
		p.freezes = p.freezes[:at]
	}
	if err := model.validate(&p); err != "" {return err}
	// Editing an active lane may make it stale. Explicit reactivation
	// requires a matching source in the final state of the entire batch.
	for &f in p.freezes {
		if f.bypassed {continue}
		i := model.freeze_index(&s.project, f.track, f.sample)
		if i >= 0 && s.project.freezes[i].bypassed && !model.freeze_current(&p, &f) {
			return "frozen lane is stale, reprint before enabling"
		}
	}
	// A bypassed print can be repaired in the same transaction.
	for &c in p.prints {
		if c.bypassed {continue}
		i := model.print_index(&s.project, c.track)
		if i < 0 || !s.project.prints[i].bypassed {continue}
		source, why := model.print_source(&p, c.track, c.preset)
		if why != "" ||
		   c.source_sha256 !=
			   source.sha256 {return "channel print is stale, reprint before enabling"}
	}
	if !b.dry_run {
		s.undo = push(s.undo, s)
		s.redo = nil
		s.revision += 1
		s.project = p
		s.origin, s.request_id = b.origin, b.request_id
	}
	return ""
}

edit :: proc(d: ^Draft, cmd: Command) -> string {
	if cmd == nil {return "empty edit"}
	switch c in cmd {
	case Meter:
		return change_meter(d, 0, {c.numerator, c.denominator}, false)
	case Meter_Set:
		if c.tick == 0 {return "use project.meter at the song start"}
		return change_meter(d, c.tick, {c.numerator, c.denominator}, false)
	case Meter_Remove:
		return change_meter(d, c.tick, {}, true)
	case Meter_Import:
		return replace_meters(d, c)
	case Tempo:
		return change_tempo(d, 0, c.tempo_milli, false)
	case Tempo_Import:
		if len(c.points) > model.MAX_TEMPO_POINTS {return "too many tempo changes"}
		d.tempo.base_milli = c.tempo_milli
		clear(&d.tempo_edit)
		append(&d.tempo_edit, ..c.points)
		return reindex_tempo(d)
	case Tempo_Set:
		if c.tick == 0 {return "use project.tempo at the song start"}
		return change_tempo(d, c.tick, c.tempo_milli, false)
	case Tempo_Remove:
		return change_tempo(d, c.tick, 0, true)
	case Track_Create:
		if model.index(d.tracks[:], c.id) >= 0 {return "duplicate track"}
		append(&d.tracks, model.Track{id = c.id, name = c.name})
	case Track_Rename:
		i := model.index(d.tracks[:], c.id)
		if i < 0 {return "unknown track"}
		d.tracks[i].name = c.name
	case Track_MIDI_Channel:
		i := model.index(d.tracks[:], c.id)
		if i < 0 {return "unknown track"}
		if !model.valid_midi_channel(c.channel) {
			return "expected MIDI channel 1..16 or 0 to clear"
		}
		d.tracks[i].midi_channel = c.channel
	case Track_Delay:
		return edit_track_delay(d, c)
	case Track_CC_Fanout:
		return edit_track_cc_fanout(d, c)
	case Track_Color_Set:
		return edit_track_color(d, c)
	case Group_Set:
		return edit_group_set(d, c)
	case Group_Remove:
		return edit_group_remove(d, c)
	case Group_Collapse:
		return edit_group_collapse(d, c)
	case Note_Detail_Set:
		return edit_note_detail(d, c)
	case Articulation_Set:
		return edit_articulation_set(d, c)
	case Articulation_Remove:
		return edit_articulation_remove(d, c)
	case Track_Remove:
		i := model.index(d.tracks[:], c.id)
		if i < 0 {return "unknown track"}
		ordered_remove(&d.tracks, i)
		for &p in d.plugin_presets {if p.track == c.id {p.track = ""}}
		for k := len(d.plugin_slots) - 1; k >= 0; k -= 1 {
			if d.plugin_slots[k].track == c.id {ordered_remove(&d.plugin_slots, k)}
		}
		for k := len(d.macros) - 1; k >= 0; k -= 1 {
			if d.macros[k].track == c.id {ordered_remove(&d.macros, k)}
		}
		for k := len(d.track_delays) - 1; k >= 0; k -= 1 {
			if d.track_delays[k].track == c.id {ordered_remove(&d.track_delays, k)}
		}
		for k := len(d.articulations) - 1; k >= 0; k -= 1 {
			if d.articulations[k].track == c.id {ordered_remove(&d.articulations, k)}
		}
		for k := len(d.cc_fanout) - 1; k >= 0; k -= 1 {
			if d.cc_fanout[k].track == c.id {ordered_remove(&d.cc_fanout, k)}
		}
		for k := len(d.track_colors) - 1; k >= 0; k -= 1 {
			if d.track_colors[k].track == c.id {ordered_remove(&d.track_colors, k)}
		}
		for &g in d.track_groups {
			kept := make([dynamic]string, 0, len(g.tracks))
			for tid in g.tracks {if tid != c.id {append(&kept, tid)}}
			g.tracks = kept[:]
		}
	case Mixer_Set:
		i := model.index(d.tracks[:], c.track)
		if i < 0 {return "unknown track"}
		d.tracks[i].gain_db, d.tracks[i].pan = c.gain_db, c.pan
	case Mixer_Mute:
		i := model.index(d.tracks[:], c.track)
		if i < 0 {return "unknown track"}
		d.tracks[i].muted = c.value
	case Mixer_Solo:
		i := model.index(d.tracks[:], c.track)
		if i < 0 {return "unknown track"}
		d.tracks[i].solo = c.value
	case Mixer_Output_Gain:
		i := model.index(d.tracks[:], c.track)
		if i < 0 {return "unknown track"}
		if !(c.gain_db >= -120 && c.gain_db <= 0) {return "output gain must be -120..0 dB"}
		d.tracks[i].output_gain_db = 0.0 if c.gain_db == 0 else c.gain_db
	case Mixer_Route:
		return edit_route(d, c)
	case Mixer_Send:
		return edit_send(d, c)
	case Mixer_Remove_Send:
		return remove_send(d, c)
	case Automation_Set:
		return edit_automation_set(d, c)
	case Automation_Splice:
		return edit_automation_splice(d, c)
	case Automation_Remove:
		i, ok := model.automation_index(d.automation[:], c.track, c.parameter)
		if !ok {return "unknown automation lane"}
		ordered_remove(&d.automation, i)
	case Automation_Bypass:
		i, ok := model.automation_index(d.automation[:], c.track, c.parameter)
		if !ok {return "unknown automation lane"}
		d.automation[i].bypassed = c.value
	case Effect_Insert:
		return edit_effect_insert(d, c)
	case Effect_Remove:
		return edit_effect_remove(d, c)
	case Effect_Bypass:
		return edit_effect_bypass(d, c)
	case Effect_Move:
		return edit_effect_move(d, c)
	case Effect_Asset:
		return edit_effect_asset(d, c)
	case Parameter_Set:
		return edit_parameter_set(d, c)
	case Macro_Set:
		return edit_macro_set(d, c)
	case Macro_Remove:
		return edit_macro_remove(d, c)
	case Macro_Link:
		return edit_macro_link(d, c)
	case Macro_Unlink:
		return edit_macro_unlink(d, c)
	case Macro_Value:
		return edit_macro_value(d, c)
	case Plugin_Slot_Insert:
		return edit_plugin_slot_insert(d, c)
	case Plugin_Slot_Remove:
		return edit_plugin_slot_remove(d, c)
	case Plugin_Slot_Bypass:
		return edit_plugin_slot_bypass(d, c)
	case Plugin_Slot_Param:
		return edit_plugin_slot_param(d, c)
	case Plugin_Slot_Preset:
		return edit_plugin_slot_preset(d, c)
	case Pattern_Create:
		bar := model.bar_ticks(d.meters.base)
		if bar <= 0 || c.bars < 1 || c.bars > model.MAX_TICK / bar {return "invalid bar count"}
		return new_pattern(d, c.id, c.name, c.bars * bar)
	case Pattern_Clone:
		i := model.index(d.patterns[:], c.source)
		if i < 0 {return "unknown source pattern"}
		lane := d.lanes[c.source]
		if why := new_pattern(d, c.id, c.name, d.patterns[i].length, lane.notes[:]);
		   why != "" {return why}
		return copy_expression(d, c.id, lane.expression[:])
	case Pattern_Rename:
		i := model.index(d.patterns[:], c.id)
		if i < 0 {return "unknown pattern"}
		d.patterns[i].name = c.name
	case Pattern_Resize:
		i := model.index(d.patterns[:], c.id)
		if i < 0 {return "unknown pattern"}
		if c.length < 1 || c.length > model.MAX_TICK {return "invalid pattern length"}
		if len(d.audio) > 0 && d.patterns[i].length != c.length {
			for clip in d.clips {
				if clip.pattern == c.id &&
				   clip.id in d.audio {return "use clip.trim for audio clips"}
			}
		}
		// Validate notes at the transaction boundary. A caller may move
		// or remove any out-of-range notes in the same batch.
		d.patterns[i].length = c.length
	case Pattern_Remove:
		i := model.index(d.patterns[:], c.id)
		if i < 0 {return "unknown pattern"}
		delete_key(&d.lanes, c.id)
		ordered_remove(&d.patterns, i)
		for k := len(d.note_details) - 1; k >= 0; k -= 1 {
			if d.note_details[k].pattern == c.id {ordered_remove(&d.note_details, k)}
		}
	case Expression_Import:
		return copy_expression(d, c.pattern, c.events)
	case Expression_Insert, Expression_Update:
		e, insert := cmd.(Expression_Insert)
		if !insert {e = Expression_Insert(cmd.(Expression_Update))}
		return set_expression(d, e, insert)
	case Expression_Remove:
		l := d.lanes[c.pattern]
		if l == nil {return "unknown pattern"}
		i := model.index(l.expression[:], c.id)
		if i < 0 {return "unknown expression event"}
		ordered_remove(&l.expression, i)
	case Note_Insert, Note_Update:
		n, insert := cmd.(Note_Insert)
		if !insert {n = Note_Insert(cmd.(Note_Update))}
		l := d.lanes[n.pattern]
		if l == nil {return "unknown pattern"}
		if !model.valid_id(n.id) {return "invalid note ID"}
		i, exists := l.by_id[n.id]
		duration, explicit := n.duration.?
		if !insert && exists && !explicit {duration = l.notes[i].duration}
		articulation := l.notes[i].articulation if (!insert && exists) else ""
		note := model.Note{n.id, n.sample, n.tick, n.key, n.velocity, duration, articulation}
		if insert {
			if exists {return "duplicate note"}
			if d.allocated_notes >= NOTE_BUDGET {return "note budget exceeded"}
			d.allocated_notes += 1
			l.by_id[n.id] = len(l.notes)
			append(&l.notes, note)
		} else {
			if !exists {return "unknown note"}
			l.notes[i] = note
		}
	case Note_Patch:
		lane := d.lanes[c.pattern]
		if lane == nil {return "unknown pattern"}
		i, exists := lane.by_id[c.id]
		if !exists {return "unknown note"}
		if c.sample == nil &&
		   c.tick == nil &&
		   c.key == nil &&
		   c.velocity == nil &&
		   c.duration == nil {
			return "note.patch requires sample, tick, key, velocity or duration"
		}
		// As with note.update, validate references and bounds on the final
		// draft so a resize or sound creation can follow in the same batch.
		n := &lane.notes[i]
		if v, ok := c.sample.?; ok {n.sample = v}
		if v, ok := c.tick.?; ok {n.tick = v}
		if v, ok := c.key.?; ok {n.key = v}
		if v, ok := c.velocity.?; ok {n.velocity = v}
		if v, ok := c.duration.?; ok {n.duration = v}
	case Note_Articulation:
		return edit_note_articulation(d, c)
	case Note_Replace_Sample:
		lane := d.lanes[c.pattern]
		if lane == nil {return "unknown pattern"}
		if c.source == c.sample {return "choose a different sample"}
		if model.index(d.samples[:], c.source) < 0 ||
		   model.index(d.samples[:], c.sample) < 0 {return "unknown sample"}
		d.scanned_notes += len(lane.notes)
		if d.scanned_notes > MAX_NOTE_SCANS {return "note operation budget exceeded"}
		changed := false
		for &n in lane.notes {
			if n.id != "" && n.sample == c.source {
				n.sample = c.sample
				changed = true
			}
		}
		if !changed {return "source has no notes in this pattern"}
	case Note_Quantize:
		lane := d.lanes[c.pattern]
		if lane == nil {return "unknown pattern"}
		if model.index(d.samples[:], c.sample) < 0 {return "unknown sample"}
		pattern := d.patterns[model.index(d.patterns[:], c.pattern)]
		if c.from_tick < 0 ||
		   c.to_tick <= c.from_tick ||
		   c.to_tick > pattern.length ||
		   c.grid < 1 ||
		   c.grid > c.to_tick - c.from_tick ||
		   c.strength < 1 ||
		   c.strength > 100 {
			return "invalid quantization range, grid or strength"
		}
		d.scanned_notes += len(lane.notes)
		if d.scanned_notes > MAX_NOTE_SCANS {return "note operation budget exceeded"}
		last := (c.to_tick - c.from_tick - 1) / c.grid
		for &note in lane.notes {
			if note.id == "" ||
			   note.sample != c.sample ||
			   note.tick < c.from_tick ||
			   note.tick >= c.to_tick {continue}
			step := min(last, (note.tick - c.from_tick + c.grid / 2) / c.grid)
			delta := (c.from_tick + step * c.grid - note.tick) * c.strength
			target := note.tick + (delta + (50 if delta >= 0 else -50)) / 100
			// Preserve the played length, even near the end of a pattern.
			if note.duration < 0 ||
			   note.duration > pattern.length - note.tick {return "note duration outside pattern"}
			note.tick = min(target, pattern.length - note.duration)
		}
	case Note_Transform:
		return transform_notes(d, c)
	case Note_Phrase:
		return transform_phrase(d, c)
	case Note_Duration:
		l := d.lanes[c.pattern]
		if l == nil {return "unknown pattern"}
		i, exists := l.by_id[c.id]
		if !exists {return "unknown note"}
		l.notes[i].duration = c.duration
	case Sound_Create:
		if !model.valid_sound(c.kind) {return "expected sound kind keys-v1 or midi"}
		append(&d.samples, model.Sample{id = c.id, name = c.name, kind = c.kind})
	case Sound_Preset:
		i := model.index(d.samples[:], c.sample)
		if i < 0 {return "unknown sample"}
		if d.samples[i].kind !=
		   model.SOUND_MIDI {return "only MIDI sounds can use a plug-in preset"}
		if c.preset != "" &&
		   model.index(d.plugin_presets[:], c.preset) < 0 {return "unknown preset"}
		d.samples[i].preset = c.preset
	case Sample_Loop:
		i := model.index(d.samples[:], c.sample)
		if i < 0 {return "unknown sample"}
		if d.samples[i].kind != "" {return "sample loops require a WAV"}
		d.samples[i].loop_start, d.samples[i].loop_end = c.loop_start, c.loop_end
	case Note_Remove:
		l := d.lanes[c.pattern]
		if l == nil {return "unknown pattern"}
		i, exists := l.by_id[c.id]
		if !exists {return "unknown note"}
		delete_key(&l.by_id, c.id)
		l.notes[i].id = ""
		for k := len(d.note_details) - 1; k >= 0; k -= 1 {
			if d.note_details[k].pattern == c.pattern && d.note_details[k].note == c.id {
				ordered_remove(&d.note_details, k)
			}
		}
	case Clip_Create:
		return create_clip(d, c)
	case Clip_Duplicate:
		return duplicate_clip(d, c)
	case Clip_Comp:
		return comp_clips(d, c)
	case Clip_Split:
		return edit_recording(d, c.id, cmd)
	case Clip_Align:
		return edit_recording(d, c.id, cmd)
	case Clip_Trim:
		return edit_recording(d, c.id, cmd)
	case Clip_Fade:
		return edit_recording(d, c.id, cmd)
	case Clip_Resize:
		if c.id in d.audio {return "use clip.trim for audio clips"}
		return resize_clip(d, c)
	case Clip_Insert:
		if model.index(d.clips[:], c.id) >= 0 {return "duplicate clip"}
		muted, _ := c.muted.?
		append(&d.clips, model.Clip{c.id, c.track, c.pattern, c.tick, muted})
	case Clip_Mute:
		i := model.index(d.clips[:], c.id)
		if i < 0 {return "unknown clip"}
		d.clips[i].muted = c.value
	case Clip_Assign:
		i := model.index(d.clips[:], c.id)
		if i < 0 {return "unknown clip"}
		d.clips[i].pattern = c.pattern
	case Arrangement_Repeat:
		return repeat_section(d, c)
	case Clip_Retrack:
		i := model.index(d.clips[:], c.id)
		if i < 0 {return "unknown clip"}
		// Audio_Clip stays identical, so the final changed-window check
		// won't see this placement. Check its source through the batch cache.
		if c.id in d.audio {
			if _, why := recording(d, d.clips[i]); why != "" {return why}
		}
		d.clips[i].track = c.track
	case Clip_Move:
		i := model.index(d.clips[:], c.id)
		if i < 0 {return "unknown clip"}
		src := d.clips[i]
		d.clips[i].track, d.clips[i].tick = c.track, c.tick
		copy_recording(d, src, d.clips[i])
	case Clip_Remove:
		i := model.index(d.clips[:], c.id)
		if i < 0 {return "unknown clip"}
		// Removing either take leaves the other intact, including its
		// explicit mute state. No source lookup is needed for deletion.
		if j := model.blend_index(&model.Project{blends = d.blends[:]}, c.id);
		   j >= 0 {ordered_remove(&d.blends, j)}
		delete_key(&d.audio, c.id)
		ordered_remove(&d.clips, i)
	case Lane_Freeze:
		i := model.freeze_index(
			&model.Project{freezes = d.freezes[:]},
			c.lane.track,
			c.lane.sample,
		)
		if i < 0 {
			if len(d.freezes) >= model.MAX_FREEZES {return "too many frozen lanes"}
			append(&d.freezes, c.lane)
		} else {
			d.freezes[i] = c.lane
		}
	case Lane_Bypass:
		i := model.freeze_index(&model.Project{freezes = d.freezes[:]}, c.track, c.sample)
		if i < 0 {return "no frozen lane for this track and sound"}
		d.freezes[i].bypassed = c.bypassed
	case Lane_Thaw:
		i := model.freeze_index(&model.Project{freezes = d.freezes[:]}, c.track, c.sample)
		if i < 0 {return "no frozen lane for this track and sound"}
		ordered_remove(&d.freezes, i)
	case Track_Print:
		i := model.print_index(&model.Project{prints = d.prints[:]}, c.print.track)
		if i < 0 {
			if len(d.prints) >= model.MAX_PRINTS {return "too many channel prints"}
			append(&d.prints, c.print)
		} else {d.prints[i] = c.print}
	case Print_Bypass:
		i := model.print_index(&model.Project{prints = d.prints[:]}, c.track)
		if i < 0 {return "no channel print on this track"}
		d.prints[i].bypassed = c.value
	case Print_Remove:
		i := model.print_index(&model.Project{prints = d.prints[:]}, c.track)
		if i < 0 {return "no channel print on this track"}
		ordered_remove(&d.prints, i)
	case Preset_Import:
		i := model.index(d.plugin_presets[:], c.preset.id)
		if c.replace {
			if i < 0 {return "unknown preset"}
			old := d.plugin_presets[i]
			if (old.format != c.preset.format || old.class_id != c.preset.class_id) &&
			   model.preset_in_use(&model.Project{samples = d.samples[:]}, old.id) {
				return "detach the preset from MIDI sounds before changing its plug-in class"
			}
			d.plugin_presets[i] = c.preset
		} else {
			if i >= 0 {return "duplicate preset ID"}
			if len(d.plugin_presets) >=
			   model.MAX_PLUGIN_PRESETS {return "too many plug-in presets"}
			append(&d.plugin_presets, c.preset)
		}
	case Preset_Assign:
		i := model.index(d.plugin_presets[:], c.id)
		if i < 0 {return "unknown preset"}
		d.plugin_presets[i].track = c.track
	case Preset_Rename:
		i := model.index(d.plugin_presets[:], c.id)
		if i < 0 {return "unknown preset"}
		d.plugin_presets[i].name = c.name
	case Preset_Remove:
		i := model.index(d.plugin_presets[:], c.id)
		if i < 0 {return "unknown preset"}
		if model.preset_in_use(&model.Project{samples = d.samples[:]}, c.id) {
			return "detach the preset from MIDI sounds before removing it"
		}
		if model.preset_in_use(
			&model.Project{prints = d.prints[:]},
			c.id,
		) {return "remove the channel print before removing its preset"}
		ordered_remove(&d.plugin_presets, i)
	case Import:
		append(&d.samples, model.Sample{id = c.id, name = c.name})
	}
	return ""
}
