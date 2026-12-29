package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"
import s "vendor:sdl3"

import "../../src/api"
import "../../src/audio"
import "../../src/model"
import pref "../../src/preferences"
import "core:strings"

notice :: proc(e: ^Report, message: string, failed := false) {
	e.hint_size = copy(e.hint[:], message)
	e.error = failed
}

Snapshot_Pool :: [13]Snapshot

// Allocate once on the control thread. All pointers stay valid until
// device shutdown and the final worker join in close_editor. A refresh
// may run under a request arena, so the pool needs its own heap lifetime.
snapshot_pool :: proc(e: ^Editor) -> ^Snapshot_Pool {
	if e.slots == nil {e.slots = new(Snapshot_Pool, runtime.heap_allocator())}
	return e.slots
}

// Reserve a separate borrow before passing a slot to a background compiler.
snapshot_slot :: proc(e: ^Editor) -> ^Snapshot {
	// A finished audition can be the last user of a large recording.
	_ = vacant_preview(&e.rt.preview_slots)
	slot := vacant(snapshot_pool(e), e.current, e.swap.variant)
	slot.assets.cache = &e.assets
	e.rt.preview_cache = &e.assets
	return slot
}

load_snapshot :: proc(root: string, slot: ^Snapshot, listen: ^Listen_State = nil) -> string {
	vm.arena_free_all(&slot.arena)
	context.allocator = vm.arena_allocator(&slot.arena)
	state, err := api.head(root, &slot.validated)
	if err != "" {return err}
	compile_snapshot(root, slot, state, listen)
	return ""
}

compile_snapshot :: proc(
	root: string,
	slot: ^Snapshot,
	state: api.Head,
	listen: ^Listen_State = nil,
) {
	slot.mix_row = 0
	slot.project, slot.revision = state.project, state.revision
	slot.undo_depth, slot.redo_depth, slot.origin =
		state.undo_depth, state.redo_depth, state.origin
	slot.freezes = nil
	if len(slot.project.freezes) > 0 {
		slot.freezes = new(Freeze_Cache, vm.arena_allocator(&slot.arena))
		slot.freezes^ = index_freezes(slot.project)
	}
	prepare_snapshot(slot, slot.project, root, listen)
}

prepare_snapshot :: proc(
	slot: ^Snapshot,
	p: ^model.Project,
	root: string,
	listen: ^Listen_State = nil,
) {
	slot.seed = {}
	slot.plan, slot.problem = listen_compile(p, root, listen, assets = &slot.assets)
	if slot.plan == nil {return}
	slot.seed, slot.problem = audio.prepare_cursor(slot.plan)
	if slot.problem != "" {slot.plan = nil; audio.release_assets(&slot.assets)}
}

// Read metadata before loading. A replacement during this read is seen at
// the next poll, including if it occurs after snapshot() and before compile().
refresh :: proc(e: ^Editor, force: bool, stop := false) -> bool {
	if edit_busy(e) {
		if force {edit_refuse(e, "Save in progress   ·   Reload after completion")}
		return false
	}
	info, stat_err := os.lstat(e.manifest, context.temp_allocator)
	if !force &&
	   stat_err == nil &&
	   e.modified == info.modification_time &&
	   e.inode == info.inode {return true}
	slot := snapshot_slot(e)
	if err := load_snapshot(e.root, slot, nil if stop else &e.listen); err != "" {
		notice(e, err, true)
		return false
	}
	e.modified, e.inode = info.modification_time, info.inode
	if e.rt.scope == nil {e.rt.scope = new(Spectrum_Tap)}
	if stop {transport_stop(&e.rt); clear_waves(e)}
	present(e, slot, force)
	return true
}

present :: proc(e: ^Editor, slot: ^Snapshot, force: bool, armed: ^Snapshot = nil) {
	if e.drag.action.op == .WaveEditor ||
	   e.drag.action.op == .Seek && e.drag.action.seek == .Waveform {cancel_drag(e)}
	if e.drag.action.op == .Key {cancel_drag(e)}
	measurement_invalidate(e)
	interrupted := e.swap.active
	if interrupted {end_swap(e, false)}
	// Follow entity identity when another client removes an earlier clip.
	if e.grid.clip !=
	   nil {if index := model.index(slot.project.clips, e.grid.clip.id); index >= 0 {e.grid.clip_index = index}}
	first_audio :=
		e.current != nil &&
		len(e.current.project.clips) == 0 &&
		len(slot.project.tracks) == 1 &&
		len(slot.project.audio_clips) > 0
	meter_changed := arrangement_meter_change(e, slot.project)
	prepare_pattern_change(e, slot.project, meter_changed)
	e.takes.count = 0
	index_blends(e, slot.project)
	e.current = slot
	e.freezes = {}
	if slot.freezes != nil {e.freezes = slot.freezes^}
	e.freeze_cursor = 0
	automation_refresh(e)
	// The plan length excludes effect tails. Fall back to the document if
	// the device-independent plan could not be built (e.g. missing media).
	if plan := slot.plan; plan != nil {
		e.arranged_ticks = model.tick_at_frame(plan.length, model.clock(slot.project), plan.rate)
	} else {
		e.arranged_ticks = song_end(slot.project)
	}
	// A first take or redo in an empty project should open like the same file on disk.
	if meter_changed {
		e.settings.initialized = false
		if e.nav.timeline.span > 0 {set_timeline(e, e.nav.timeline)}
	}
	if first_audio {initial_timeline(e)}
	reset_marks(&e.marks, slot.project)
	sync_clip_waves(e)
	listen_prune(e)
	reindex_pattern(e)
	if slot.plan == nil || slot.plan.length == 0 {transport_stop(&e.rt)}
	if cut := selection(&e.rt); cut.last > e.arranged_ticks {clear_section(&e.rt)}
	// A completed live take may already have a compiled armed variant.
	// Publish exactly once, so a callback cannot adopt a silent intermediate.
	publish(&e.rt, armed if armed != nil else slot)
	if force || !e.error {notice(e, "")}
	if interrupted {notice(e, "Project changed · comparison closed")}
}

close_editor :: proc(e: ^Editor) {
	delete(e.blend_rows)
	// Must follow device_uninit, which joins the consumer.
	finish_edits(e)
	measurement_close(e)
	stop_primer(&e.rt)
	record_close(e)
	capture_picker_close(&e.settings.capture)
	starter_close(e)
	finish_export(e, true)
	plugin_close(e)
	midi_close(e)
	monitor_reap(e, true)
	shortcuts_close(e)
	delete(e.settings.path)
	delete(e.settings.dir)
	listen_clear(e)
	browser_close(e)
	close_workspace(e)
	release_audition(&e.rt)
	close_keys(&e.rt.keys)
	free(e.rt.scope)
	clear_waves(e)
	if e.owned_root {delete(e.manifest); delete(e.root)}
	delete(e.grid.rows)
	delete(e.marks.patterns)
	delete(e.marks.storage)
	delete(e.roll.clipboard)
	delete(e.roll.data.points)
	if e.slots != nil {
		for &slot in e.slots {
			audio.release_assets(&slot.assets)
			vm.arena_destroy(&slot.arena)
		}
		free(e.slots, runtime.heap_allocator())
		e.slots, e.current = nil, nil
	}
}

request :: proc(e: ^Editor, method, args: string) -> bool {
	return send(e.root, &e.report, method, args)
}

send :: proc(root: string, e: ^Report, method, args: string) -> bool {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	return invoke(root, e, method, args, nil)
}

invoke :: proc(
	root: string,
	e: ^Report,
	method, args: string,
	receipt: ^api.Commit,
	previous: ^api.Validated = nil,
	grants: api.Grants = {},
) -> bool {
	data, ok := api.call(
		root,
		method,
		transmute([]byte)args,
		"desktop",
		grants = grants,
		committed = receipt,
		previous = previous,
	)
	if !ok {
		response: struct {
			error: struct {
				message: string,
			},
		}
		if json.unmarshal(data, &response, .JSON) != nil || response.error.message == "" {
			notice(e, "Request failed", true)
		} else {
			notice(e, response.error.message, true)
		}
	}
	return ok
}

// One bounded export. The worker has its own arena and never reads a UI
// snapshot. The immutable project path is valid until the worker is joined.
Export_Job :: struct {
	worker:     ^thread.Thread,
	root:       string,
	revision:   int,
	midi:       bool,
	skip_audio: int,
	cut:        Section,
	result:     Report,
}

export_project :: proc(job: ^Export_Job) {
	stamp := time.to_unix_nanoseconds(time.now())
	method, name, args: string
	if job.midi {
		method = "midi_export"
		name = fmt.tprintf("score-r%d-%d.mid", job.revision, stamp)
		args = encode(struct {
			output:            string,
			expected_revision: int,
			notes_only:        bool,
		}{name, job.revision, job.skip_audio > 0})
	} else if job.cut.last > 0 {
		method = "render"
		name = fmt.tprintf("area-r%d-%d.wav", job.revision, stamp)
		args = encode(struct {
			output:                                        string,
			rate, expected_revision, start_tick, end_tick: int,
		}{name, RATE, job.revision, job.cut.first, job.cut.last})
	} else {
		method = "render"
		name = fmt.tprintf("mix-r%d-%d.wav", job.revision, stamp)
		args = encode(struct {
			output:                  string,
			rate, expected_revision: int,
		}{name, RATE, job.revision})
	}
	if send(job.root, &job.result, method, args) {
		suffix := ""
		if job.skip_audio > 0 {
			plural := "s" if job.skip_audio != 1 else ""
			suffix = fmt.tprintf("   ·   Skipped %d audio clip%s", job.skip_audio, plural)
		}
		notice(&job.result, fmt.tprintf("Exported   renders/%s%s", name, suffix))
	}
}

finish_export :: proc(e: ^Editor, wait: bool) {
	worker := e.job.worker
	if worker == nil || (!wait && !thread.is_done(worker)) {return}
	thread.join(worker)
	thread.destroy(worker)
	e.report = e.job.result
	e.job = {}
}

@(private)
midi_path :: proc(lower: string) -> bool {
	return strings.has_suffix(lower, ".mid") || strings.has_suffix(lower, ".midi")
}

drop :: proc(e: ^Editor, path: string) {
	if midi_path(strings.to_lower(path, context.temp_allocator)) {
		import_score(e, path)
		return
	}
	if drop_on_convolver(e, path) {return}
	if edit_busy(e) {defer_file(e, path, .Sample); return}
	id := fresh_id(e.current.project.samples, "sample", e.current.revision)
	args := encode(struct {
		path, id:          string,
		expected_revision: int,
	}{path, id, e.current.revision})
	if submit_edit(e, "import", args) {
		on_edited(e, mix_id(id), sample_added)
	}
}

// If the user is currently inspecting a Convolver effect, import the dropped
// WAV file and attach it directly as that Convolver's impulse response!
@(private)
drop_on_convolver :: proc(e: ^Editor, path: string) -> bool {
	if e.mix.page != .Effect || e.current == nil {return false}
	ch := mix_channel(e)
	stage_idx := mix_stage(e, &ch)
	if stage_idx < 0 || e.current.project.effects[stage_idx].kind != "convolver" {return false}
	if midi_path(strings.to_lower(path, context.temp_allocator)) {return false}
	if edit_busy(e) {return false}
	id := fresh_id(e.current.project.samples, "ir", e.current.revision)
	args := encode(struct {
		path, id:          string,
		expected_revision: int,
	}{path, id, e.current.revision})
	if submit_edit(e, "import", args) {
		on_edited(e, mix_id(id), convolver_ir_imported)
		return true
	}
	return false
}

@(private)
convolver_ir_imported :: proc(e: ^Editor, id: Mixer_Id) {
	target := id
	sample_id := listen_id(&target)
	if e.current == nil || model.index(e.current.project.samples, sample_id) < 0 {return}
	ch := mix_channel(e)
	stage_idx := mix_stage(e, &ch)
	if stage_idx < 0 || e.current.project.effects[stage_idx].kind != "convolver" {return}
	fx_id := e.current.project.effects[stage_idx].id
	edit(e, encode(struct {
			op, id, asset: string,
		}{"effect.asset", fx_id, sample_id}))
	notice(e, fmt.tprintf("Loaded IR %s into Convolver", sample_id))
}

@(private)
sample_added :: proc(e: ^Editor, id: Mixer_Id) {
	target := id
	e.grid.row = max(0, model.index(e.current.project.samples, listen_id(&target)))
	e.first_sound = e.grid.row
}

@(private)
recording_sound :: proc(p: ^model.Project, sample: string) -> bool {
	for region in p.audio_clips {if region.sample == sample {return true}}
	return false
}

// An empty project has no binding. The MIDI import command creates
// a playable source in the same transaction as the score.
@(private)
score_target :: proc(e: ^Editor) -> string {
	if len(e.grid.rows) == 0 {return ""}
	return e.current.project.samples[e.grid.row].id
}

@(private)
Score_Start :: struct {
	first, track:      int,
	adopt, expression: bool,
}

import_score :: proc(e: ^Editor, path: string, tick := 0, muted := false, expression := false) {
	p := e.current.project
	if edit_busy(e) {
		defer_file(e, path, .MidiExpression if expression else .Midi, tick, muted = muted)
		return
	}
	first, track := len(p.clips), len(p.tracks)
	sample := score_target(e)
	instrument := model.SOUND_KEYS if sample == "" else ""
	// Expressive imports own a new silent sound even when a recording is selected.
	if expression {sample, instrument = "", model.SOUND_MIDI}
	// Selecting the just-recorded take also selects its backing sample.
	// Preserve that explicit binding, but do not retrigger the whole
	// recording on every note as soon as the import finishes.
	quiet := muted || recording_sound(p, sample)
	// Only inherit the file clock when opening a score on a pristine
	// default timeline. A chosen tempo, template or placement wins.
	adopt :=
		tick == 0 &&
		e.current.revision == 0 &&
		track == 0 &&
		first == 0 &&
		len(p.patterns) == 0 &&
		len(p.samples) == 0 &&
		p.tempo_milli == 120000 &&
		len(p.tempo_points) == 0 &&
		len(p.meter_points) == 0 &&
		model.resolved_meter(p.meter) == (model.Meter{4, 4})
	args := encode(struct {
		path:                                        string,
		sample:                                      string `json:",omitempty"`,
		instrument:                                  string `json:",omitempty"`,
		tick, expected_revision:                     int,
		muted, adopt_tempo, adopt_meter, expression: bool,
	}{path, sample, instrument, tick, e.current.revision, quiet, adopt, adopt, expression})
	if submit_edit(e, "midi_import", args) {
		on_edited(e, Score_Start{first, track, adopt, expression}, score_added)
	}
}

@(private)
score_added :: proc(e: ^Editor, start: Score_Start) {
	first, track := start.first, start.track
	e.view = .Roll
	e.roll.zoom = 2
	select_and_reveal_clip(e, first)
	reveal_panel(e, .Roll)
	n := len(e.current.project.tracks) - track
	suffix := "s" if n != 1 else ""
	if start.expression {
		e.first_sound = e.grid.row
		patterns := e.current.project.patterns
		events := 0
		for clip in e.current.project.clips[first:] {
			events += len(patterns[model.index(patterns, clip.pattern)].expression)
		}
		notice(
			e,
			fmt.tprintf(
				"%d MIDI-only track%s   ·   %d expression event%s   ·   Plug-ins → Song",
				n,
				suffix,
				events,
				"s" if events != 1 else "",
			),
		)
		return
	}
	if e.grid.clip != nil && e.grid.clip.muted {
		p := e.current.project
		if recording_sound(p, p.samples[e.grid.row].id) {
			action :=
				"Choose a sound with Swap" if can_swap(e) else "Import a sound, then use Swap"
			notice(
				e,
				fmt.tprintf(
					"MIDI muted   ·   Each note triggers the recording   ·   %s",
					action,
				),
			)
			return
		}
		mute := command_item(e, .ClipMute)
		hint :=
			fmt.tprintf("%s to unmute selected clip", mute.shortcut) if mute.shortcut != "" else mute.title
		notice(e, fmt.tprintf("Imported %d muted MIDI clip%s   ·   %s", n, suffix, hint))
	} else {
		clock := "Kept project tempo"
		if start.adopt {
			p := e.current.project
			meter := model.resolved_meter(p.meter)
			clock = fmt.tprintf(
				"%.2f BPM   ·   %d/%d",
				f64(p.tempo_milli) / 1000,
				meter.numerator,
				meter.denominator,
			)
		}
		notice(e, fmt.tprintf("Imported %d MIDI track%s   ·   %s", n, suffix, clock))
	}
}

@(private)
select_and_reveal_clip :: proc(e: ^Editor, index: int) {
	select_clip(e, index)
	if g := &e.grid; g.clip != nil {
		first, last := visible_ticks(timeline_window(e))
		if g.clip.tick < first || g.clip.tick >= last {timeline_reveal(e, g.clip.tick)}
		reveal_track(e, model.index(e.current.project.tracks, g.clip.track))
	}
}

dispatch :: proc(e: ^Editor, a: Action) {
	if a.op != .Menu {e.menu = false}
	if e.swap.active && !swap_action(a.op) {return}
	if edit_busy(e) && defer_action(e, a) {return}
	s := e.current
	g := &e.grid
	p := s.project
	switch a.op {
	case .Settings, .SettingsAction, .ShortcutAction:
		settings_action(e, a)
	case .Plugin:
		plugin_open(e, a.grip)
	case .PluginAction:
	case .MidiDevice:
		midi_action(e, a)
	case .Listen:
		listen_action(e, a)
	case .MixAction, .MixDrag:
		mix_action(e, a)
	case .OpenLibrary, .BrowserAction:
		if a.op == .OpenLibrary {reveal_panel(e, .Sounds)}
		browser_action(e, a)
	case .Workspace, .DockTab, .Split, .ClosePanel, .WorkspaceAction, .Colors, .ColorsAction:
		workspace_action(e, a)
	case .Phrase:
		if a.delta < 0 || a.delta >= len(PHRASES) {return}
		phrases := PHRASES
		transform := phrases[a.delta]
		phrase_tool(e, transform.mode, transform.amount)
	case .Swap:
		begin_swap(e)
	case .CompareSound:
		compare_sound(e, a.row)
	case .UseSound:
		keep_swap(e)
	case .CancelSwap:
		end_swap(e, true)
	case .Automation:
		automation_dispatch(e, a)
	case .Ruler:
	case .UseTake:
		use_take(e, a.delta == TAKE_FADE)
	case .SplitAudio:
		split_audio(e)
	case .ClipMute:
		if g.clip != nil {edit(e, encode(struct {
					op, id: string,
					value:  bool,
				}{"clip.mute", g.clip.id, !g.clip.muted}))}
	case .LoopClip:
		if g.clip !=
		   nil {select_section(e, g.clip.tick, g.clip.tick + model.clip_length(e.current.project, g.clip^, g.pattern.length))}
	case .ClearArea:
		clear_section(&e.rt)
	case .RepeatArea:
		repeat_range(e)
	case .None, .Pitch, .Move, .NoteLevel, .ControlPoint, .PointEditor, .ResizeNote, .WaveLoop:
	case .Expand:
		e.roll.expanded = !e.roll.expanded
		focus_pitch(e)
	case .Hold:
		end_typing(e)
		if keyboard_source(e).kind == "" {
			e.hold = !e.hold
		} else {
			e.short_keys = !e.short_keys
		}
	case .ClearLoop:
		set_wave_loop(e, 0, 0)
	case .RollMenu:
		e.roll.menu = Roll_Menu(a.delta)
		e.roll.choice = roll_index(e, e.roll.menu)
	case .RollOption:
		switch e.roll.menu {
		case .Closed:
		case .Data:
			e.roll.data.lane = Data_Lane(clamp(a.delta, 0, len(Data_Lane) - 1))
		case .Grid:
			e.roll.grid = clamp(a.delta, 0, 6)
		case .Length:
			e.roll.size = clamp(a.delta, 0, 8)
		case .Span:
			e.nav.piano = {}
			e.roll.zoom = clamp(a.delta, 0, 2); limit_page(e); focus_pitch(e)
		}
		e.roll.menu = .Closed
	case .DuplicateNotes:
		repeat_selection(e)
	case .EraseNotes:
		roll_mutation(e, {}, true)
	case .ToShot:
		roll_mutation(e, {}, to_shot = true)
	case .Quantize:
		if g.pattern == nil || len(g.rows) == 0 || e.view == .Mixer {return}
		quantize_view(e, a.delta)
	case .Record:
		record_toggle(e)
	case .Click:
		click_toggle(&e.rt)
	case .Stop:
		record_stop(e)
		end_typing(e)
		transport_stop(&e.rt)
	case .Back:
		start := selection(&e.rt).first if !sync.atomic_load(&e.rt.once) else 0
		transport_seek(&e.rt, model.frame(start, model.clock(p), RATE))
	case .Loop:
		sync.atomic_store(&e.rt.once, !sync.atomic_load(&e.rt.once))
	case .Seek:
		section := selection(&e.rt)
		if section.last > 0 &&
		   (a.delta < section.first || a.delta >= section.last) {clear_section(&e.rt)}
		if end := last_seek_frame(e); end >= 0 {
			transport_seek(&e.rt, clamp(model.frame(a.delta, model.clock(p), RATE), 0, end))
		}
	case .Mute, .Solo:
		t := p.tracks[a.row]
		edit(e, encode(struct {
				op, track: string,
				value:     bool,
			} {
				"mixer.mute" if a.op == .Mute else "mixer.solo",
				t.id,
				!t.muted if a.op == .Mute else !t.solo,
			}))
	case .Fader, .Pan:
		t := p.tracks[a.row]
		gain, pan := mix_value(t, a.op, a.delta)
		if gain != t.gain_db || pan != t.pan {edit(e, encode(struct {
					op, track:    string,
					gain_db, pan: f64,
				}{"mixer.set", t.id, gain, pan}))}
	case .Typing:
		end_typing(e)
		e.typing = !e.typing
		notice(e, "")
	case .TakeSize:
		e.take_size = (e.take_size + 1) % 3
	case .KeyRange:
		e.octave = clamp(e.octave + a.delta, KEY_OCTAVE_MIN, KEY_OCTAVE_MAX)
	case .Keep:
		end_typing(e)
		keep_take(e)
	case .Guides:
		// Cycle Off -> Pattern (same-pattern ghosts only) -> Arrangement (opt-in cross-pattern) -> Off.
		if e.hide_guides || e.settings.current.guide_mode == .Off {
			e.settings.current.guide_mode = .Pattern
			e.hide_guides = false
		} else if e.settings.current.guide_mode == .Pattern {
			e.settings.current.guide_mode = .Arrangement
			e.hide_guides = false
		} else {
			e.settings.current.guide_mode = .Off
			e.hide_guides = true
		}
	case .ScaleToggle:
		next := (int(e.settings.current.scale_mode) + 1) % len(pref.Scale_Mode)
		e.settings.current.scale_mode = pref.Scale_Mode(next)
	case .ToggleSlide:
		if g.pattern != nil && e.roll.selection.count > 0 {
			for note, ni in g.pattern.notes {
				if !has_note(&e.roll.selection, ni) {continue}
				cur, _ := model.note_detail(e.current.project, g.pattern.id, note.id)
				edit(e, encode(struct {
						op, pattern, id: string,
						pan, fine_pitch: f64,
						slide:           bool,
					}{"note.detail", g.pattern.id, note.id, cur.pan, cur.fine_pitch, !cur.slide}))
				break
			}
		}
	case .CycleArticulation:
		if g.pattern != nil && e.roll.selection.count > 0 {
			track_id :=
				g.clip.track if g.clip != nil else (p.tracks[0].id if len(p.tracks) > 0 else "")
			arts := make([dynamic]string, 0, 16, context.temp_allocator)
			append(&arts, "")
			for art in e.current.project.articulations {
				if art.track == track_id {append(&arts, art.id)}
			}
			if len(arts) > 1 {
				for note, ni in g.pattern.notes {
					if !has_note(&e.roll.selection, ni) {continue}
					cur_idx := 0
					for aid, ai in arts {if aid == note.articulation {cur_idx = ai; break}}
					next_art := arts[(cur_idx + 1) % len(arts)]
					edit(e, encode(struct {
							op, pattern, id, articulation: string,
						}{"note.articulation", g.pattern.id, note.id, next_art}))
					break
				}
			}
		}
	case .Recent:
		if recent_available(e) {starter_open(e, .Recent)}
	case .Templates:
		starter_open(e, .Browse)
	case .SaveTemplate:
		starter_open(e, .Save)
	case .Reference:
		if !show_dialog(
			e.window,
			.Recording,
		) {notice(e, "Recording dialog unavailable or already open", true)}
	case .StarterAction:
		starter_action(e, Starter_Op(a.row), a.delta)
	case .New, .Open, .Import, .Sketch, .ImportMidi, .ImportExpression, .ImportAudio:
		e.menu = false
		kind: Dialog_Kind = .Sample
		if a.op == .ImportAudio {kind = .AudioTrack}
		if a.op == .Open {kind = .Open}
		if a.op == .ImportMidi {kind = .Midi}
		if a.op == .ImportExpression {kind = .MidiExpression}
		if a.op == .New || a.op == .Sketch {kind = .New}
		if !show_dialog(
			e.window,
			kind,
		) {notice(e, "File dialog unavailable or already open", true)} else {e.sketch = a.op == .Sketch}
	case .Menu:
		e.menu = !e.menu || e.menu_index != a.delta
		e.menu_index = clamp(a.delta, 0, len(MENU_NAMES) - 1)
	case .Commands:
		open_commands(e)
	case .RollAction:
		run_roll_shortcut(e, a)
	case .WaveEditor:
		wave_action(e, Wave_Op(a.delta))
	case .View:
		if a.delta == int(View.Steps) && !a.grip {e.wave_steps = true}
		reset_selection(e)
		e.view = View(a.delta)
		reveal_panel(e, view_panel(e.view))
		if e.view == .Roll {limit_page(e); focus_pitch(e)}
	case .Preview, .Key:
		if a.row != g.row {reset_selection(e)}
		g.row = a.row
		if a.op == .Preview && e.view == .Roll {focus_pitch(e)}
		if a.op == .Key {play_pitch(e, a.delta)} else {preview(e, a.delta)}
	case .Variation:
		commands, index, err := variation_commands(p, g.clip_index, s.revision, Variation(a.delta))
		if err != "" {notice(e, err, true); return}
		edit_after(e, commands, index, select_and_reveal_clip)
	case .FitTime:
		if fit_timeline(e, a.delta != 0) &&
		   e.space.ready &&
		   !e.space.geometry.visible[.Arrangement] {
			reveal_panel(e, .Arrangement)
		}
	case .Zoom:
		v := timeline_window(e)
		anchor := (f64(e.tick) - v.first) / v.span
		if anchor < 0 || anchor >= 1 {anchor = 0.5}
		navigate_time(e, .Arrangement, anchor, 0.5 if a.delta > 0 else 2.0, 0)
	case .Scroll:
		navigate_time(e, .Arrangement, 0, 1, 0.5 * f64(a.delta))
	case .Track:
		if e.automation.open {automation_track(e, a.row)}
		if e.space.focus == .Mixer && e.mix.wide {mix_focus(e, a.row)}
		for clip, i in p.clips {if clip.track == p.tracks[a.row].id {select_clip(e, i); break}}
	case .TrackPage:
		if axis := &e.nav.tracks; axis.span > 0 {
			step_rows(axis, a.delta)
			e.first_track = row_goal(axis)
		} else {e.first_track = max(0, e.first_track + a.delta)}
	case .SamplePage:
		e.first_sound = max(0, e.first_sound + a.delta)
	case .Octave:
		e.roll.center = false
		if axis := &e.nav.keys; axis.span > 0 {
			step_rows(axis, -a.delta)
			e.base = 128 - e.visible_keys - row_goal(axis)
		} else {e.base = clamp(e.base + a.delta, 0, 127)}
	case .Play:
		if !e.device {notice(e, "No audio output available", true); return}
		if s.plan == nil {notice(e, s.problem, true); return}
		if s.plan.length == 0 {notice(e, "Create a clip before starting playback", true); return}
		if transport_running(&e.rt) {transport_pause(&e.rt)} else {transport_play(&e.rt)}
	case .Reload:
		if edit_busy(e) {edit_refuse(e, "Finish saving edits before reloading"); return}
		forget_keys(&e.rt.keys)
		clear_waves(e)
		refresh(e, true)
	case .Export, .ExportMidi, .ExportArea:
		if edit_busy(e) {edit_refuse(e, "Finish saving edits before exporting"); return}
		e.menu = false
		if e.job.worker != nil {return}
		if a.op == .ExportArea && selection(&e.rt).last == 0 {return}
		if a.op == .ExportMidi && len(p.clips) <= len(p.audio_clips) {
			notice(e, "No MIDI notes to export", true)
			return
		}
		e.job = Export_Job {
			root     = e.root,
			revision = s.revision,
			midi     = a.op == .ExportMidi,
		}
		if e.job.midi {e.job.skip_audio = len(p.audio_clips)}
		if a.op == .ExportArea {e.job.cut = selection(&e.rt)}
		e.job.worker = thread.create_and_start_with_poly_data(&e.job, export_project)
		if e.job.worker == nil {notice(e, "Cannot start export worker", true)}
	case .Undo, .Redo:
		if (a.op == .Undo && s.undo_depth == 0) || (a.op == .Redo && s.redo_depth == 0) {return}
		method := "undo" if a.op == .Undo else "redo"
		submit_edit(e, method, encode(struct {
				expected_revision: int,
			}{s.revision}))
	case .ShowFreeze:
		show_freeze(e, a)
	case .Thaw, .FreezeBypass:
		freeze_action(e, a)
	case .MidiChannel:
		channel_open(e)
	case .Signature:
		signature_open(e)
	case .TempoMap:
		tempo_open(e, a.delta if a.grip else e.tick)
	case .Tempo:
		tempo_adjust(e, a)
	case .Gain:
		if g.track == nil {return}
		gain := clamp(g.track.gain_db + f64(a.delta), -120, 12)
		if gain != g.track.gain_db {
			edit(e, encode(struct {
					op, track:    string,
					gain_db, pan: f64,
				}{"mixer.set", g.track.id, gain, g.track.pan}))
		}
	case .Clip:
		select_clip(e, g.clip_index + a.delta)
		if g.clip != nil {reveal_track(e, model.index(p.tracks, g.clip.track))}
		if g.clip != nil && e.bars > 0 {
			v := timeline_window(e)
			first, last := visible_ticks(v)
			if g.clip.tick < first ||
			   g.clip.tick >= last {timeline_to(e, max(0, g.clip.tick - int(v.span / 2)))}
		}
	case .Bar:
		reset_selection(e)
		if e.view == .Roll && e.nav.piano.span > 0 {
			v := roll_window(e)
			v.first += f64(a.delta * bar_ticks(e))
			set_roll_window(e, v)
		} else {
			e.nav.piano = {}
			g.page += a.delta
			reindex(g, p)
			limit_page(e)
		}
		if e.view == .Roll {focus_pitch(e)}
	case .Row:
		reset_selection(e)
		if r := sequencer_dock_rows(e); e.view == .Steps && r.v != nil {
			g.row = clamp(rows_key_target(r, g.row, a.delta), 0, r.count - 1)
			rows_reveal(r, g.row)
			e.nav.step_sound = g.row
		} else {g.row = clamp(g.row + a.delta, 0, max(0, len(g.rows) - 1))}
		if e.view == .Roll {focus_pitch(e)}
	case .Column:
		g.column = clamp(g.column + a.delta, 0, max(0, page_steps(g) - 1))
	case .Select, .Toggle, .Velocity:
		if a.row < 0 || a.row >= len(g.rows) || a.col < 0 || a.col >= page_steps(g) {return}
		if g.row != a.row {reset_selection(e)}
		g.row, g.column = a.row, a.col
		if a.op != .Select {edit(e, note_edit(g, s, a.delta, default_velocity(e)))}
	case .SourceMenu:
		open_source_menu(e)
	case .First, .AddKeys, .AddMidi, .SeedStep, .SeedPitch:
		browser_blur(e)
		e.browser.library = false
		start_phrase(e, a)
	}
}

keyboard :: proc(g: ^Grid, event: s.KeyboardEvent) -> Action {
	if event.mod & (s.KMOD_CTRL | s.KMOD_GUI) != {} {
		if !event.repeat {
			switch event.key {
			case s.K_B:
				if event.mod & s.KMOD_SHIFT != {} {return {op = .OpenLibrary}}
			case s.K_COMMA:
				return {op = .Settings}
			case s.K_1, s.K_2, s.K_3, s.K_4:
				return {
					op = .WorkspaceAction,
					delta = int(event.key) - int(s.K_1),
					row = int(Workspace_Cmd.Preset),
				}
			case s.K_N:
				return {op = .New}
			case s.K_T:
				return {op = .Variation, delta = int(Variation.New)}
			case s.K_J:
				return {op = .Variation, delta = int(Variation.Unique)}
			case s.K_K:
				return {op = .Commands}
			case s.K_P:
				if event.mod & s.KMOD_ALT != {} {return {op = .Plugin}}
				if event.mod & s.KMOD_SHIFT != {} {return {op = .Commands}}
			case s.K_O:
				return {op = .Open}
			case s.K_I:
				return {op = .ImportMidi if event.mod & s.KMOD_SHIFT != {} else .Import}
			case s.K_E:
				return {op = .ExportMidi if event.mod & s.KMOD_SHIFT != {} else .Export}
			case s.K_U:
				return {op = .Quantize, delta = 50 if event.mod & s.KMOD_SHIFT != {} else 100}
			case s.K_D:
				return {
					op = .Variation,
					delta = int(
						Variation.Clone if event.mod & s.KMOD_SHIFT != {} else Variation.Repeat,
					),
				}
			case s.K_L:
				return {op = .LoopClip}
			}
		}
		if event.key == s.K_Z &&
		   !event.repeat {return {op = .Redo if event.mod & s.KMOD_SHIFT != {} else .Undo}}
		return {}
	}
	switch event.key {
	case s.K_LEFT:
		return {op = .Column, delta = -1}
	case s.K_RIGHT:
		return {op = .Column, delta = 1}
	case s.K_UP:
		return {op = .Row, delta = -1}
	case s.K_DOWN:
		return {op = .Row, delta = 1}
	case s.K_LEFTBRACKET:
		return {op = .Bar, delta = -1}
	case s.K_RIGHTBRACKET:
		return {op = .Bar, delta = 1}
	}
	if event.repeat {return {}}
	switch event.key {
	case s.K_K:
		return {op = .Typing}
	case s.K_F1:
		return {op = .Commands}
	case s.K_EQUALS, s.K_PLUS:
		return {op = .Zoom, delta = -1}
	case s.K_MINUS:
		return {op = .Zoom, delta = 1}
	case s.K_COMMA, s.K_PERIOD:
		return {op = .Clip, delta = -1 if event.key == s.K_COMMA else 1}
	case s.K_S:
		return {op = .Swap}
	case s.K_1:
		return {op = .View}
	case s.K_2:
		return {op = .View, delta = 1}
	case s.K_3:
		return {op = .View, delta = 2}
	case s.K_HOME:
		return {op = .Back}
	case s.K_L:
		return {op = .Loop}
	case s.K_M:
		return {op = .ClipMute}
	case s.K_DELETE, s.K_BACKSPACE:
		return {op = .Variation, delta = int(Variation.Remove)}
	case s.K_SPACE:
		if event.mod & s.KMOD_SHIFT != {} {return {op = .Stop}}
		return {op = .Play}
	case s.K_RETURN:
		return {op = .Toggle, row = g.row, col = g.column}
	case s.K_R:
		return {op = .Reload}
	}
	return {}
}
select_clip :: proc(e: ^Editor, index: int) {
	if e.takes.count > 0 && take_member(e, index) < 0 {clear_takes(e)}
	p := e.current.project
	g := &e.grid
	linked :=
		g.pattern != nil &&
		index >= 0 &&
		index < len(p.clips) &&
		g.pattern.id == p.clips[index].pattern &&
		g.meter != clip_meter(p, index)
	cancel_pattern_gesture(e)
	if !linked {
		reset_selection(e)
		e.nav.piano = {}
		g.page = 0
		g.pattern = nil
	}
	g.clip_index = index
	reindex_pattern(e)
	if e.automation.open && g.track != nil {automation_track(e, model.index(p.tracks, g.track.id))}
	if linked || g.pattern == nil {return}
	if len(g.pattern.notes) > 0 {g.row = max(0, model.index(p.samples, g.pattern.notes[0].sample))}
	focus_pitch(e)
}

focus_pitch :: proc(e: ^Editor) {
	e.nav.keys = {}
	g := &e.grid
	visible := e.visible_keys if e.visible_keys > 0 else 13
	e.base = max(0, 60 - visible / 2)
	e.roll.center = true
	if g.pattern == nil || len(g.rows) == 0 {return}
	id := e.current.project.samples[g.row].id
	lo, hi := 127, 0
	first, last := visible_ticks(roll_window(e))
	if e.view != .Roll {first = page_tick(g); last = first + bar_ticks(e)}
	for note in g.pattern.notes {
		if note.sample == id &&
		   note.tick < last &&
		   note.tick + max(1, note.duration) >
			   first {lo = min(lo, note.key); hi = max(hi, note.key)}
	}
	if hi >= lo {e.base = clamp((lo + hi - visible + 1) / 2, 0, 128 - visible)}
}

preview :: proc(e: ^Editor, key: int) {
	if !e.device {notice(e, "No audio output available", true); return}
	if len(e.grid.rows) == 0 {return}
	e.preview_row = e.grid.row
	sample := e.current.project.samples[e.grid.row]
	if sample.kind == model.SOUND_MIDI {
		notice(e, "MIDI only   ·   Press S to assign a sound")
		return
	}
	if why := audition_sample(&e.rt, e.root, sample.id, key, sample.kind);
	   why != "" {notice(e, why, true)}
}

// Only transfer ownership once the new manifest is valid. An active export
// holds the previous path until the worker joins.
switch_project :: proc(e: ^Editor, path: string, create: bool) -> bool {
	if edit_busy(e) {edit_refuse(e, "Finish saving edits before changing projects"); return false}
	if record_busy(
		e,
	) {notice(e, "Finish the current recording or audio import before changing projects", true); return false}
	plugin_close(e)
	if e.job.worker !=
	   nil {notice(e, "Finish exporting before changing projects", true); return false}
	root := strings.trim_suffix(path, "/")
	if create {
		if !strings.has_suffix(root, ".sigproj") {root = fmt.tprintf("%s.sigproj", root)}
		_, name := os.split_path(root)
		if e.sketch {
			if !request(e, "sketch", encode(struct {
					destination, name: string,
					expected_revision: int,
				}{root, strings.trim_suffix(name, ".sigproj"), e.current.revision})) {return false}
		} else if !send(root, &e.report, "new", encode(struct {
				name: string,
			}{strings.trim_suffix(name, ".sigproj")})) {return false}
	}
	end_typing(e)
	old_root, old_manifest := e.root, e.manifest
	e.root = strings.clone(root)
	e.manifest = fmt.aprintf("%s/project.json", root)
	if !refresh(e, true, true) {
		delete(e.root); delete(e.manifest)
		e.root, e.manifest = old_root, old_manifest
		return false
	}
	midi_reset(e)
	if e.settings.loaded {
		e.hide_guides = !e.settings.current.show_guides
	} else {
		e.hide_guides = true
	}
	e.settings.initialized = false
	listen_clear(e)
	browser_reset(e)
	e.mix = {}
	if e.owned_root {delete(old_root); delete(old_manifest)}
	e.owned_root = true
	clear_section(&e.rt)
	e.take = {}
	forget_keys(&e.rt.keys)
	e.first_sound, e.first_track, e.start, e.bars = 0, 0, 0, 8
	e.nav = {}
	e.grid.row = 0
	select_clip(e, 0)
	initial_timeline(e)
	remember_project(e)
	settings_reconnect(e)
	if e.window !=
	   nil {s.SetWindowTitle(e.window, fmt.ctprintf("Sig  —  %s", e.current.project.name))}
	return true
}

end_rename :: proc(e: ^Editor, commit: bool) {
	if !e.rename.active {return}
	if commit {
		command, err := rename_command(&e.rename)
		if err != "" {notice(e, err, true); return}
		edit(e, command)
	}
	e.rename = {}
	if e.window != nil {_ = s.StopTextInput(e.window)}
}

key_event :: proc(e: ^Editor, event: s.KeyboardEvent) {
	stop_rows(e)
	if e.starter.active {starter_key(e, event); return}
	if e.settings.active {settings_key(e, event); return}
	if e.plugin.active {plugin_key(e, event); return}
	if e.roll.form.active {point_editor_key(e, event); return}
	if e.channel.track.n > 0 {channel_key(e, event); return}
	if e.signature.open {signature_key(e, event); return}
	if e.tempo.open {tempo_key(e, event); return}
	if midi_key(e, event) {return}
	if workspace_key(e, event) {return}
	if e.palette.active {search_key(e, event); return}
	if e.swap.active {swap_key(e, event); return}
	if browser_key(e, event) {return}
	if !e.rename.active && mixer_key(e, event) {return}
	if e.rename.active {
		switch event.key {
		case s.K_RETURN:
			end_rename(e, true)
		case s.K_BACKSPACE:
			rename_backspace(&e.rename)
		case s.K_ESCAPE:
			end_rename(e, false)
		}
		return
	}
	if event.key == s.K_ESCAPE {
		if e.drag.action.op == .None && !e.menu && automation_key(e, event) {return}
		if e.drag.action.op == .None && !e.menu && e.roll.menu == .Closed {
			if take_focus(e) {clear_takes(e); notice(e, ""); return}
			if e.roll.selection.count >
			   0 {e.roll.selection = {}} else if e.roll.focused {e.roll.focused = false} else if e.roll.expanded {e.roll.expanded = false; focus_pitch(e)}
		}
		e.roll.menu = .Closed; cancel_drag(e); e.menu = false; notice(e, ""); return
	}
	if e.drag.action.op != .None && e.drag.action.op != .Key {return}
	if e.roll.menu != .Closed {roll_menu_key(e, event); return}
	if e.typing && event.mod & (s.KMOD_CTRL | s.KMOD_GUI | s.KMOD_ALT) == {} {
		if key, ok := key_pitch(event.key, e.octave); ok {
			if !event.repeat {play_typing(e, event.key, key)}
			return
		}
	}
	if e.drag.action.op == .Key {return}
	if automation_key(e, event) {return}
	if shortcut_key(e, event) {return}
	if (event.key == s.K_RETURN || event.key == s.K_KP_ENTER) && take_focus(e) {
		if !event.repeat &&
		   !e.typing &&
		   !e.menu &&
		   event.mod & (s.KMOD_CTRL | s.KMOD_GUI | s.KMOD_ALT | s.KMOD_SHIFT) == {} {
			dispatch(e, {op = .UseTake})
		}
		return
	}
	if event.mod & (s.KMOD_CTRL | s.KMOD_GUI | s.KMOD_ALT) == {} && !event.repeat {
		switch event.key {
		case s.K_TAB:
			dispatch(
				e,
				{
					op    = .View,
					delta = (int(e.view) + (2 if event.mod & s.KMOD_SHIFT != {} else 1)) % 3,
					grip  = true, // Cycle docks without explicitly requesting step editing.
				},
			)
			return
		case s.K_E:
			if active_roll(e) {dispatch(e, {op = .Expand}); return}
		case s.K_G:
			if active_roll(e) {dispatch(e, {op = .Guides}); return}
		}
	}
	if listen_key(e, event) {return}
	if roll_key(e, event) {return}
	action := keyboard(&e.grid, event)
	if wave_visible(e) {
		#partial switch action.op {
		case .Toggle:
			notice(e, "Choose Steps to edit the recording trigger"); return
		case .Column:
			wave_navigate(e, 0, 1, f64(action.delta) / 8); return
		case .Row:
			wave_action(e, .In if action.delta < 0 else .Out); return
		}
	}
	if action.op == .Variation &&
	   action.delta == int(Variation.Repeat) &&
	   selection(&e.rt).last > 0 {action.op = .RepeatArea}
	dispatch(e, action)
}
