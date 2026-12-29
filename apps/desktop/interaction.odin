package main

import "../../src/audio"
import "../../src/model"
import pref "../../src/preferences"
import "core:fmt"
import "core:sync"
import s "vendor:sdl3"


help :: proc(a: Action) -> string {
	#partial switch a.op {
	case .WaveEditor:
		return wave_help(a)
	case .OpenLibrary, .BrowserAction:
		return browser_help(a)
	case .Listen:
		return listen_help(a)
	case .MixAction, .MixDrag:
		return mixer_help(a)
	case .DockTab:
		return "Drag to dock    ·    Double click to maximize    ·    Right click to hide"
	case .Split:
		return "Drag to resize panels    ·    Esc to restore"
	case .Workspace:
		return "Change workspace, show panels or edit colors    ·    Cmd / Ctrl 1–4"
	case .ClosePanel:
		return "Hide panel   ·   Restore from Workspaces"
	case .Colors:
		return "Edit the color scheme    ·    Cmd / Ctrl ,"
	case .Swap:
		return "S   ·   Change sounds in this pattern   ·   Muted clips stay silent"
	case .Quantize:
		return(
			"Snap this sound in this bar to sixteenths   ·   Cmd / Ctrl Shift U for half strength" \
		)
	case .ControlPoint:
		return(
			PRIMARY +
			"click exact edit   ·   Alt free time   ·   Shift fine value   ·   Double-click reset   ·   Right-click delete" \
		)
	case .NoteLevel:
		return "Drag to edit this note’s velocity without moving its onset"
	case .Sketch:
		return "New project using this kit, tempo and mixer   ·   Leave the current song intact"
	case .Typing:
		return "K   Play the selected sound on two rows of your computer keyboard"
	case .KeyRange:
		return "Transpose the computer keyboard by one octave"
	case .Keep:
		return "Keep the last played bars as a new independent track with the original timing"
	case .TakeSize:
		return "Choose how many bars to keep, ending with the last note"
	case .Automation:
		return automation_help(a)
	case .Track:
		return "Double click to rename this track"
	case .Guides:
		return "Show or hide notes from other parts at this point in the arrangement"
	case .Toggle:
		return(
			"Drag to paint or erase   ·   Shift-click for piano roll   ·   Alt-drag for timing" \
		)
	case .Velocity:
		return "Drag to shape velocity across existing hits"
	case .SplitAudio:
		return "Split the selected recording at the playhead   ·   Cmd / Ctrl Shift X"
	case .Move:
		if a.take_header {return "Shift-click to group takes   ·   Drag to move   ·   Alt drag to copy   ·   Right click to mute"}
		if a.audio_edge != .None {return audio_edge_help(a.audio_edge)}
		if a.grip {return "Resize this clip   ·   Shared patterns detach   ·   Cmd / Ctrl for fine timing"}
		if a.seek == .Line {return "Drag the playhead   ·   Double click for piano roll"}
		return(
			"Move   ·   Alt drag to copy   ·   Alt Shift to link   ·   Double click for roll   ·   Right click to mute" \
		)
	case .Ruler:
		return(
			"Drag to seek   ·   Cmd/Ctrl drag to loop   ·   Right click clears   ·   Shift + right click for tempo   ·   Alt + right click for meter" \
		)
	case .RepeatArea:
		return "Repeat complete clips across tracks in one edit   ·   Cmd / Ctrl D"
	case .ExportArea:
		return "Export only the highlighted range to a new WAV"
	case .ClearArea:
		return "Clear the selection and return to the whole song"
	case .Pitch:
		return(
			"Drag to draw   ·   Cmd drag selects   ·   Shift drag copies   ·   Right click erases   ·   Alt for free timing" \
		)
	case .ResizeNote:
		return "Drag the end to set length   ·   Alt for free timing   ·   Right click erases"
	case .WaveLoop:
		return "Drag to select a sustain loop   ·   Right click clears   ·   Click to audition"
	case .ClearLoop:
		return "Disable loop and use the natural decay"
	case .Hold:
		return "Keys   ·   Switch between one-shot and held notes"
	case .Expand:
		return "Toggle the full-height piano roll"
	case .ToShot:
		return "Restore selected notes to one-shot playback"
	case .DuplicateNotes:
		return "Repeat the selected phrase   ·   Cmd / Ctrl B"
	case .EraseNotes:
		return "Delete the selection"
	case .RollMenu:
		if a.delta ==
		   int(
			   Roll_Menu.Data,
		   ) {return "Velocity by sound   ·   Expression applies to the whole pattern"}
		return "Choose timing for the piano roll"
	case .Preview, .Key:
		if a.grip {return "Drag across keys to play   ·   Keys mode captures a take"}
		return "Select a sound   ·   Preview its pitch"
	case .Signature:
		if a.row == 0 &&
		   a.delta ==
			   0 {return "Edit the active time signature   ·   Right click to start a new bar at the playhead"}
		return(
			"Type beats / unit   ·   P  At playhead   ·   [ ]  Browse   ·   Enter  Apply   ·   Esc  Close" \
		)
	case .Tempo:
		return(
			"Click to edit this tempo   ·   Drag or scroll for BPM   ·   Shift for fine drag   ·   Right click at playhead" \
		)
	case .TempoMap:
		return tempo_help(a)
	case .Record:
		return "Record audio at the playhead   ·   Right click for input and channel"
	case .Click:
		return "Metronome   ·   Drag vertically for level   ·   Right click resets the level"
	case .ImportAudio:
		return "Add a WAV, MP3 or FLAC track at the playhead"
	case .Zoom:
		return "Pinch or Cmd / Ctrl wheel to zoom at the pointer"
	case .FitTime:
		return "Fit arrangement   ·   Shift-click to zoom to the loop or selected clip"
	case .Scroll:
		return "Pan by half a view   ·   Shift wheel for finer movement"
	case .Seek:
		if a.seek == .Waveform {return WAVE_HINT}
		if a.seek == .Piano {return "Drag to seek   ·   Pinch or Cmd / Ctrl wheel to zoom"}
		if a.seek ==
		   .Timeline {return "Drag to seek   ·   Shift drag to draw a clip   ·   Double click to add one bar"}
		return "Drag to seek   ·   Esc restores position and loop"
	case .Fader:
		return "Drag to set gain   ·   Right click for unity"
	case .Pan:
		return "Drag to pan   ·   Right click to center"
	case .Loop:
		return "Toggle looping   ·   L     Select a clip with Cmd / Ctrl L"
	case .Mute:
		return "Mute track"
	case .Solo:
		return "Solo track"
	case .Menu:
		return "Open menu"
	case .Commands:
		return "Find an action or keyboard shortcut    ·    Cmd / Ctrl K"
	case .SourceMenu:
		return "Add a sound   ·   Choose an instrument, WAV or MIDI-only lane"
	case .SeedStep, .SeedPitch:
		return "Write the first note   ·   Create the sound and pattern in one undo step"
	case .First:
		return "Create a one-bar pattern on a new track"
	case .AddKeys:
		return "Electric keys   ·   Play with MIDI or press K for the typing keyboard"
	case .AddMidi:
		return "Silent lane for MIDI export, sound assignment or plug-in rendering"
	case .ImportExpression:
		return "New MIDI-only tracks with pitch bend, modulation, pressure and sustain"
	case .ShowFreeze:
		return freeze_help(a)
	case .Thaw:
		return(
			"Remove this lane’s frozen audio   ·   Keep the MIDI and preset   ·   Undo restores the print" \
		)
	case .FreezeBypass:
		if a.grip {return "Enable this lane’s frozen audio   ·   No plug-in required"}
		return "Bypass the frozen audio   ·   Keep the print and allow export"
	case .MidiChannel:
		if a.delta ==
		   0 {return "Default channel 1   ·   Change the channel for every clip on this track"}
		return "Choose the MIDI channel for every clip on this track"
	case .Plugin:
		if a.grip {return "Choose a CLAP or VST3 instrument, then Song and Listen"}
		return "Browse plug-ins"
	case .ImportMidi:
		return "Add MIDI tracks with the selected sound or start with electric keys"
	case .ExportMidi:
		return "Export notes to renders   ·   Include muted parts and skip audio clips"
	case .Export:
		return "Export stereo WAV to the project’s renders folder"
	case .Variation:
		tips := [5]string {
			"Append a linked pattern",
			"Append an independent copy",
			"Add a track with a fresh pattern",
			"Make this clip independent",
			"Remove selected clip and keep its pattern",
		}
		return tips[a.delta]
	}
	return(
		"Space   Play / pause      ·      1  2  3   Editors      ·      [  ]   Pattern bar      ·      Drop WAV or MIDI" \
	)
}

press :: proc(
	c: ^Canvas,
	e: ^Editor,
	a: Action,
	right: bool,
	mod: s.Keymod = {},
	double := false,
) {
	if e.palette.active {
		if !right && palette_press(c, &e.palette) {return}
		if a.op == .None && over(c, palette_layout(c, PALETTE_VISIBLE_MAX).panel) {return}
		close_commands(e)
		if a.op != .None && !right {dispatch(e, a)}
		return
	}
	if e.swap.active && !swap_action(a.op) {return}
	if e.drag.action.op != .None {cancel_drag(e); return}
	if right && a.op == .Signature {
		signature_open_at(e, a.delta if a.grip else e.tick)
		return
	}
	if right && (a.op == .Tempo || a.op == .TempoMap) {
		tempo_open(e, a.delta if a.op == .TempoMap && a.grip else e.tick)
		return
	}
	if right && a.op == .Record && !record_busy(e) {capture_settings(e); return}
	if right &&
	   a.op == .Click {click_set(&e.rt, click_view(&e.rt).enabled, CLICK_DEFAULT_DB); return}
	g := &e.grid
	if right &&
	   a.op != .Ruler &&
	   a.op != .Automation &&
	   a.op != .Move &&
	   a.op != .Toggle &&
	   a.op != .ControlPoint &&
	   a.op != .Pitch &&
	   a.op != .ResizeNote &&
	   a.op != .WaveLoop &&
	   a.op != .Fader &&
	   a.op != .MixDrag &&
	   a.op != .Pan {return}
	d := Drag {
		action = a,
		x      = c.mx,
		y      = c.my,
		row    = a.row,
		col    = a.col,
		value  = a.delta,
	}
	#partial switch a.op {
	case .Key:
		if !a.grip {dispatch(e, a); return}
		if a.row != g.row || !play_typing(e, POINTER_KEY, a.delta) {return}
	case .Automation:
		if Automation_Op(a.delta) == .Point {
			automation_press(c, e, &d, right, mod)
		} else if !right {dispatch(e, a)}
		return
	case .FitTime:
		if mod & s.KMOD_SHIFT != {} {d.action.delta = 1}
		dispatch(e, d.action)
		return
	case .MixDrag:
		if !mix_begin(c, e, &d, right) {return}
	case .Ruler:
		if right && mod & s.KMOD_SHIFT != {} {
			step := 1 if mod & s.KMOD_ALT != {} else clip_grid(e)
			tempo_open(e, ruler_tick(c, e, c.mx, step))
			return
		}
		if right && mod & s.KMOD_ALT != {} {
			signature_open_at(e, ruler_tick(c, e, c.mx, clip_grid(e)))
			return
		}
		if right {clear_section(&e.rt); return}
		if mod & (s.KMOD_CTRL | s.KMOD_GUI | s.KMOD_SHIFT | s.KMOD_ALT) == {} {
			begin_scrub(c, e, a)
			return
		}
		ruler_press(c, e, &d, mod)
	case .Seek:
		if begin_blank(c, e, &d, mod, double) {return}
		begin_scrub(c, e, a)
		return
	case .ControlPoint:
		if !controller_press(c, e, &d, mod, right, double) {return}
	case .NoteLevel:
		d.value = a.delta
	case .Toggle, .Velocity:
		if g.pattern == nil ||
		   a.row < 0 ||
		   a.row >= len(g.rows) ||
		   a.col < 0 ||
		   a.col >= page_steps(g) {return}
		if g.row != a.row {reset_selection(e)}
		g.row, g.column = a.row, a.col
		note := g.rows[a.row][a.col].top
		v := a.op == .Velocity
		d.stroke = {
			active       = true,
			row          = a.row,
			pattern      = g.pattern,
			page         = g.page,
			revision     = e.current.revision,
			forced_erase = right,
			erase        = right || (!v && note != nil),
			velocity     = v,
		}
		if !v && !right && mod & (s.KMOD_SHIFT | s.KMOD_ALT) != {} {
			if note == nil || mod & (s.KMOD_GUI | s.KMOD_CTRL) != {} {return}
			if mod & s.KMOD_SHIFT != {} {
				dispatch(e, {op = .View, delta = int(View.Roll)})
				mark_note(&e.roll.selection, model.index(g.pattern.notes, note.id))
				show_cursor(e, note.tick, note.key)
				g.column = a.col
				return
			}
			d.stroke.timing, d.stroke.erase = true, false
			d.initial, d.value = note.tick, note.tick
		} else if !v || note != nil {
			d.stroke.values[a.col] = a.delta if v else default_velocity(e)
		}
	case .Pitch, .ResizeNote:
		begin_note(c, e, &d, right, mod)
		return
	case .WaveEditor:
		wave_press(c, e, &d, mod); return
	case .WaveLoop:
		if right {set_wave_loop(e, 0, 0); return}
		d.initial = a.delta
		d.value = a.delta
	case .Move:
		begin_clip(c, e, &d, right, mod, double)
		return
	case .Click:
		if !a.grip {dispatch(e, a); return}
		d.initial = click_view(&e.rt).db
		d.value = d.initial
	case .TempoMap, .Signature:
		if !a.grip {dispatch(e, a); return}
		if record_busy(e) || e.swap.active {return}
		d.row, d.initial = e.current.revision, a.delta
		d.col = 1 if mod & s.KMOD_ALT != {} else clip_grid(e)
	case .Tempo:
		if record_busy(e) {return}
		point := active_tempo(e)
		d.initial, d.value = point.tempo_milli, point.tempo_milli
		d.row = point.tick
		d.col = 100 if mod & s.KMOD_SHIFT != {} else 1000
	case .Pan, .Fader:
		if right && automation_touch(e, a) {
			dispatch(e, automation_action(.Pan if a.op == .Pan else .Gain, a.row))
			return
		}
		if right {dispatch(e, {op = a.op, row = a.row}); return}
		if !a.grip {monitor_mix(e, &d)}
	case:
		dispatch(e, a)
		return
	}
	e.drag = d
}

// Gesture geometry is resolved against the original revision. No mutation,
// undo checkpoint, or plan compilation until the corresponding button-up.
motion :: proc(c: ^Canvas, e: ^Editor) {
	d := &e.drag
	if d.action.op == .None {return}
	if d.action.op == .Key {glide_key(c, e); return}
	if d.action.op == .Seek {scrub_to(c, e); return}
	if d.action.op == .WaveEditor {wave_motion(c, e); return}
	dx, dy := c.mx - d.x, c.my - d.y
	if d.stroke.active {
		if !current_stroke(e, &d.stroke) {cancel_drag(e); return}
		if d.stroke.timing {
			note := e.grid.rows[d.row][d.col].top
			d.value = step_nudge(note, e.grid.pattern.length, dx, bar_ticks(e))
			return
		}
	}
	if abs(dx) + abs(dy) < 3 && !d.moved {return}
	d.moved = true
	l := layout(c, e)
	span := max(1, c.w - LEFT - PAD)
	#partial switch d.action.op {
	case .Ruler:
		d.value = min(ruler_tick(c, e, c.mx, d.col), d.row)
	case .ControlPoint:
		controller_move(c, e, d, l)
	case .NoteLevel:
		d.value = clamp((l.bottom - 11 - c.my) * 127 / max(1, l.bottom - l.velocity - 22), 1, 127)
	case .Toggle, .Velocity:
		col := step_at(&e.grid, c.mx - LEFT, span)
		st := &d.stroke
		v := default_velocity(e)
		if st.velocity {v = clamp((l.bottom - 11 - c.my) * 127 / (l.bottom - l.velocity - 22), 1, 127)}
		for i in min(d.col, col) ..= max(d.col, col) {
			if st.velocity && e.grid.rows[st.row][i].top == nil {continue}
			if i == d.col && d.col != col {continue}
			st.values[i] = v
		}
		e.grid.column = col
		d.col = col
	case .Pitch, .ResizeNote:
		drag_note(c, e, l)
	case .WaveLoop:
		w := envelope(e, e.grid.row)
		if w !=
		   nil {d.value = clamp((c.mx - d.action.row) * w.frames / max(1, d.action.col), 0, w.frames)}
	case .Automation:
		automation_motion(c, e)
	case .Move:
		drag_clip(c, e, l)
	case .Click:
		d.value = clamp(d.initial - dy / 2, CLICK_MIN_DB, 0)
		click_set(&e.rt, click_view(&e.rt).enabled, d.value)
	case .TempoMap, .Signature:
		d.value = ruler_tick(c, e, timeline_x(c, e, d.initial) + dx, d.col)
	case .Tempo:
		tempo_motion(d, c.my)
	case .Fader, .Pan:
		mixer_drag(e, c, l, d)
	case .MixDrag:
		mix_motion(c, e, d)
	}
}

mix_value :: proc(t: model.Track, op: Operation, value: int) -> (f64, f64) {
	if op == .Fader {return f64(value) / 10, t.pan}
	return t.gain_db, f64(value) / 100
}

monitor_mix :: proc(e: ^Editor, d: ^Drag) {
	s := e.current
	gain, pan := mix_value(s.project.tracks[d.row], d.action.op, d.value)
	target := audio.mix_target(s.plan, d.row, gain, pan, d.action.op == .Pan)
	sync.atomic_store(&s.mix_balance[d.row], target)
	sync.atomic_store(&s.mix_row, i32(d.row + 1))
}

cancel_drag :: proc(e: ^Editor) {
	d := e.drag
	#partial switch d.action.op {
	case .Key:
		end_typing_note(e, POINTER_KEY)
	case .Click:
		click_set(&e.rt, click_view(&e.rt).enabled, d.initial)
	case .SettingsAction:
		settings_set_value(e, Settings_Cmd(d.action.row), d.initial)
	case .ColorsAction:
		st := &e.space.colors
		pref.color_at(&st.current, st.index)^ = u32(d.initial)
	case .Split, .DockTab:
		end_dock(e, d, true)
	case .MixDrag:
		mix_finish(e, d, true)
	}
	if e.drag.action.op == .Seek {finish_scrub(e, true)}
	if e.drag.action.op == .Pan || e.drag.action.op == .Fader {
		sync.atomic_store(&e.current.mix_row, 0)
	}
	e.drag = {}
}

release :: proc(e: ^Editor) {
	if e.drag.action.op == .Seek {finish_scrub(e, false); return}
	d := e.drag
	e.drag = {}
	#partial switch d.action.op {
	case .Key:
		end_typing_note(e, POINTER_KEY)
	case .Click:
		if !d.moved {click_toggle(&e.rt)}
	case .DockTab, .Split:
		end_dock(e, d, false)
	case .MixDrag:
		mix_finish(e, d, false)
	case .Ruler:
		if d.moved && d.value != d.initial {
			select_section(e, min(d.initial, d.value), max(d.initial, d.value))
		} else {dispatch(e, {op = .Seek, delta = d.action.delta})}
	case .Automation:
		automation_finish(e, d)
	case .Move:
		finish_clip(e, d)
	case .WaveEditor:
		wave_finish(e, d)
	case .ControlPoint:
		controller_apply(e, &d, false)
	case .NoteLevel:
		if !active_roll(e) || d.row < 0 || d.row >= len(e.grid.pattern.notes) {return}
		n := e.grid.pattern.notes[d.row]
		if edit_busy(e) {
			q := step_intent(e, {op = .NoteLevel, row = e.grid.row, delta = d.value})
			q.note = mix_id(n.id)
			queue_edit(e, q)
			return
		}
		if n.velocity != d.value {
			edit_after(e, encode(struct {
					op, id, pattern, sample: string,
					tick, key, velocity:     int,
				} {
					"note.update",
					n.id,
					e.grid.pattern.id,
					n.sample,
					n.tick,
					n.key,
					d.value,
				}), Roll_Result{selection = e.roll.selection, focused = e.roll.focused}, roll_done)
		}
	case .Toggle, .Velocity:
		if !current_stroke(e, &d.stroke) {return}
		if d.stroke.timing {
			if d.value == d.initial {return}
			g := &e.grid
			n := g.rows[d.row][d.col].top
			for other in g.pattern.notes {
				if other.tick == d.value && other.key == n.key && other.sample == n.sample {
					notice(e, "Another note starts at this pitch and time", true)
					return
				}
			}
			value := phrase_note(n^)
			value.tick = d.value
			edit_after(
				e,
				note_cmd("note.update", n.id, g.pattern.id, n.sample, value),
				value.tick,
				step_moved,
			)
		} else {
			if edit_busy(e) {
				q := step_intent(e, d.action)
				q.stroke, q.erase, q.paint = true, d.stroke.forced_erase, d.stroke.values
				queue_edit(e, q)
			} else {edit(e, stroke_commands(&e.grid, e.current, d.stroke))}
		}
	case .Pitch, .ResizeNote:
		finish_note(e, d)
	case .WaveLoop:
		if !d.moved {preview(e, 60)} else if abs(d.value - d.initial) < 32 {notice(e, "Drag over at least 32 source frames", true)} else {set_wave_loop(e, min(d.value, d.initial), max(d.value, d.initial))}
	case .TempoMap, .Signature:
		conductor_drop(e, &d)
	case .Tempo:
		if !d.moved && d.value == d.initial {tempo_open(e, d.row); return}
		change := d.value - d.initial
		if change !=
		   0 {dispatch(e, {op = .Tempo, row = d.row + 1, delta = change / 1000, col = change % 1000})}
	case .Pan, .Fader:
		if automation_touch(e, d.action) || d.action.grip && d.value == d.action.delta {
			sync.atomic_store(&e.current.mix_row, 0)
			return
		}
		before := e.current
		dispatch(e, {op = d.action.op, row = d.row, delta = d.value})
		if before == e.current && !edit_busy(e) {sync.atomic_store(&before.mix_row, 0)}
	}
}

wheel :: proc(c: ^Canvas, e: ^Editor, direction: int) {
	if e.palette.active {palette_wheel(c, &e.palette, f64(direction), s.GetTicks()); return}
	if e.menu {return}
	l := layout(c, e)
	if c.my <
	   HEADER {if over(c, tempo_box()) {dispatch(e, {op = .Tempo, delta = direction})}; return}
	if c.mx < SIDE {dispatch(e, {op = .SamplePage, delta = -direction}); return}
	if c.my < l.split ||
	   e.view == .Mixer {dispatch(e, {op = .TrackPage, delta = -direction}); return}
	if e.view == .Roll {dispatch(e, {op = .Octave, delta = direction}); return}
	dispatch(e, {op = .Row, delta = -direction})
}

@(private)
step_moved :: proc(e: ^Editor, tick: int) {
	e.grid.column = step_column(tick, e.grid.pattern.length, bar_ticks(e))
}

automation_touch_hint :: proc(e: ^Editor, a: Action) -> string {
	if a.op == .Fader && e.drag.action.op == .Fader {
		limit := audio.preview_max_db(e.current.plan, a.row)
		if f64(e.drag.value) / 10 >
		   limit {return fmt.tprintf("Preview limited to %.1f dB by the routing gain limit", limit)}
	}
	if !automation_touch(e, a) {return ""}
	if e.drag.action.op == a.op {return "Auditioning   ·   Release to return to automation"}
	return "Automated   ·   Drag to audition   ·   Right click to edit the curve"
}
