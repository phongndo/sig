package main

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "core:time"
import s "vendor:sdl3"

Editor :: struct {
	takes:                                       Take_Group,
	blend_rows:                                  [dynamic]u16,
	writes:                                      Editor_Writes,
	file_target:                                 File_Target,
	automation:                                  Automation,
	assets:                                      audio.Asset_Cache,
	starter:                                     Starter,
	nav:                                         Navigation,
	wave_steps:                                  bool,
	arranged_ticks:                              int,
	recording_view:                              bool,
	signature:                                   Signature_Edit,
	tempo:                                       Tempo_Edit,
	channel:                                     Channel_Choice,
	freezes:                                     Freeze_Cache,
	freeze_cursor:                               int,
	recorder:                                    Recorder,
	measurement:                                 ^Measurement,
	settings:                                    Settings_State,
	shortcuts:                                   Shortcuts,
	outputs:                                     Audio_Devices,
	listen:                                      Listen_State,
	space:                                       Studio,
	browser:                                     Browser,
	mix:                                         Mixer_State,
	marks:                                       Arrangement_Marks,
	midi:                                        Midi_Device,
	plugin:                                      Plugin_Browser,
	monitor:                                     Monitor,
	level_ui:                                    Levels_UI,
	roll:                                        Roll,
	menu_index:                                  int,
	palette:                                     Palette,
	visible_keys:                                int,
	hold, short_keys:                            bool,
	channels:                                    [model.MAX_ITEMS][2]f32,
	root, manifest:                              string,
	owned_root:                                  bool,
	modified:                                    time.Time,
	inode:                                       u128,
	// Two additional reservations cover the punch-in source and placement
	// worker while a live instrument retires and playback crossfades.
	// A mix measurement can retain one more revision through cancellation.
	slots:                                       ^Snapshot_Pool,
	swap:                                        Compare,
	sound_rows:                                  int,
	current:                                     ^Snapshot,
	rt:                                          Playback,
	grid:                                        Grid,
	device:                                      bool,
	meters:                                      [2]f32,
	using report:                                Report,
	job:                                         Export_Job,
	window:                                      ^s.Window,
	view:                                        View,
	drag:                                        Drag,
	waves:                                       [model.MAX_ITEMS]^Cached_Wave,
	clip_waves:                                  [model.MAX_ITEMS]^Clip_Wave,
	bars, start, first_track, first_sound, base: int,
	frame, tick, preview_row:                    int,
	menu, typing, hide_guides, sketch:           bool,
	octave, take_size:                           int,
	take:                                        Take,
	rename:                                      Rename,
}

View :: enum {
	Steps,
	Roll,
	Mixer,
}
Report :: struct {
	hint:      [384]byte,
	hint_size: int,
	error:     bool,
}
Operation :: enum {
	None,
	Settings,
	SettingsAction,
	ShortcutAction,
	Workspace,
	WorkspaceAction,
	DockTab,
	Split,
	ClosePanel,
	OpenLibrary,
	BrowserAction,
	Colors,
	ColorsAction,
	Listen,
	MixAction,
	MixDrag,
	MidiDevice,
	Plugin,
	PluginAction,
	Play,
	Record,
	Click,
	Signature,
	TempoMap,
	Undo,
	Redo,
	Export,
	Reload,
	Tempo,
	Gain,
	Bar,
	Clip,
	Row,
	Column,
	Select,
	Toggle,
	Velocity,
	First,
	SourceMenu,
	AddKeys,
	AddMidi,
	SeedStep,
	SeedPitch,
	Stop,
	Back,
	Loop,
	Seek,
	Pan,
	Fader,
	Mute,
	Solo,
	Menu,
	Commands,
	RollAction,
	New,
	Templates,
	Recent,
	SaveTemplate,
	Reference,
	StarterAction,
	Open,
	Import,
	ImportAudio,
	ImportMidi,
	ImportExpression,
	MidiChannel,
	ShowFreeze,
	FreezeBypass,
	Thaw,
	ExportMidi,
	ExportArea,
	Ruler,
	LoopClip,
	ClearArea,
	RepeatArea,
	ClipMute,
	SplitAudio,
	UseTake,
	View,
	Preview,
	Key,
	Pitch,
	Move,
	Variation,
	Zoom,
	FitTime,
	Scroll,
	Track,
	Octave,
	TrackPage,
	Automation,
	SamplePage,
	Typing,
	KeyRange,
	TakeSize,
	Keep,
	Phrase,
	Quantize,
	NoteLevel,
	ControlPoint,
	PointEditor,
	Guides,
	ScaleToggle,
	ToggleSlide,
	CycleArticulation,
	Sketch,
	ResizeNote,
	RollMenu,
	RollOption,
	Expand,
	DuplicateNotes,
	EraseNotes,
	ToShot,
	Hold,
	WaveLoop,
	WaveEditor,
	ClearLoop,
	Swap,
	CompareSound,
	UseSound,
	CancelSwap,
}
Action :: struct {
	op:              Operation,
	delta, row, col: int,
	seek:            Seek_Source,
	audio_edge:      Audio_Edge,
	grip:            bool,
	take_header:     bool,
	blend:           bool,
}
Drag :: struct {
	control:                        Controller_Drag,
	automation:                     Automation_Drag,
	clip:                           Clip_Drag,
	scrub:                          Scrub,
	roll:                           Roll_Drag,
	action:                         Action,
	x, y, value, row, col, initial: int,
	stroke:                         Stroke,
	moved:                          bool,
}
Layout :: struct {
	split, lane, track_count, pad_top, pad_height, velocity, bottom, keys, height: int,
}

arrangement_layout :: proc(e: ^Editor, height: int) -> Layout {
	split := height - automation_height(e, height)
	available := max(1, split - LANES)
	total := len(e.current.project.tracks)
	rows := clamp(total, 1, max(1, available / 44))
	limit := 420 if recording_lane(e) else 86
	// While scrolling, reveal another partial lane instead of stretching
	// every lane whenever the panel crosses a whole-row boundary.
	lane := 44 if total > rows else clamp(available / rows, 28, limit)
	return {split = split, track_count = rows, lane = lane, bottom = height}
}

detail_layout :: proc(e: ^Editor, height: int, view: View) -> Layout {
	top := TABS + 30
	if view == .Roll {top += 34}
	velocity := height - clamp((height - top) / 4, 42, 115)
	pad := clamp((velocity - top - 4) / max(len(e.grid.rows), 1), 19, 38)
	key_height := clamp((velocity - top) / 16, 13, 20)
	return {
		TABS - 48,
		0,
		0,
		top,
		pad,
		velocity,
		height,
		clamp((velocity - top) / key_height, 1, 128),
		key_height,
	}
}

layout :: proc(c: ^Canvas, e: ^Editor) -> Layout {
	if c.local {
		if c.oy == HEADER {return arrangement_layout(e, c.h)}
		return detail_layout(e, c.h, e.view)
	}
	count := clamp(len(e.current.project.tracks), 3, clamp((c.h - 516) / 64, 4, 7))
	if e.view == .Mixer {count = min(count, max(1, (c.w - SIDE - 184) / 130))}
	height := clamp((c.h - 523) / count, 38, 72)
	// Keep a chord spanning a ninth visible beside its arrangement.
	if e.view == .Roll && !e.roll.expanded {
		count = min(count, clamp((c.h - 585) / 38, 2, 7))
		height = clamp((c.h - 708) / count, 38, 68)
	}
	split := LANES + count * height
	if e.view == .Roll && e.roll.expanded {split = HEADER}
	top, bottom := split + 78, c.h - FOOT
	if e.view == .Roll {top += 34}
	velocity := bottom - clamp((bottom - top) / 4, 62, 114)
	pad := clamp((velocity - top - 4) / max(len(e.grid.rows), 1), 22, 37)
	key_height := clamp((velocity - top) / 16, 15, 19)
	return {
		split,
		height,
		count,
		top,
		pad,
		velocity,
		bottom,
		clamp((velocity - top) / key_height, 1, 128),
		key_height,
	}
}

over :: proc(c: ^Canvas, b: Box) -> bool {return inside(b, c.mx, c.my)}
tool :: proc(c: ^Canvas, b: Box, i: Icon, on := false, enabled := true) -> bool {
	hot := enabled && over(c, b)
	if hot {fill(c, b, c.theme.armed if c.pressed else c.theme.focus)}
	color: u32 = c.theme.accent if on || hot && c.pressed else (c.theme.fg if hot else c.theme.dim)
	icon(c, b, i, color if enabled else c.theme.disabled)
	return hot
}

action_button :: proc(c: ^Canvas, b: Box, i: Icon, title: string, primary := false) -> bool {
	hot := over(c, b)
	bg: u32 = c.theme.fg if hot else c.theme.accent
	col: u32 = c.theme.ink if primary else c.theme.fg
	fill(c, b, bg if primary else (c.theme.hover if hot else c.theme.rule))
	icon(c, {b.x + 6, b.y, 24, b.h}, i, col)
	label(c, {b.x + 34, b.y, b.w - 36, b.h}, title, col, .Bold)
	return hot
}

meter :: proc(c: ^Canvas, b: Box, peak: f32) {
	fill(c, b, c.theme.bg)
	amount := clamp((20 * math.log10(max(peak, 0.001)) + 54) / 54, 0, 1)
	n := int(f32(b.w) * amount)
	for i in 0 ..< n / 4 {
		col: u32 = c.theme.positive
		if i * 4 > b.w * 3 / 4 {col = c.theme.caution}
		if i * 4 > b.w * 9 / 10 {col = c.theme.warn}
		fill(c, {b.x + 4 * i, b.y, 3, b.h}, col)
	}
}

Cached_Wave :: struct {
	id:         string,
	generation: u64,
	data:       audio.Waveform,
	clip:       Clip_Wave,
}
clear_waves :: proc(e: ^Editor) {
	e.clip_waves = {}
	for &w in e.waves {if w != nil {delete(w.id); delete(w.clip.storage); free(w); w = nil}}
}
envelope :: proc(e: ^Editor, i: int) -> ^audio.Waveform {
	if e.root == "" {return nil}
	sample := e.current.project.samples[i]
	if sample.kind != "" {return nil}
	id := sample.id
	w := e.waves[i]
	if w == nil {w = new(Cached_Wave); e.waves[i] = w}
	generation := audio.sample_generation(e.current.plan, id)
	if w.id != id || generation != 0 && w.generation != generation {
		delete(w.id)
		w.id = strings.clone(id)
		w.generation = generation
		if data, ok := audio.plan_waveform(e.current.plan, id); ok {
			w.data = data
		} else {w.data, _ = audio.waveform(e.root, id)}
	}
	return &w.data if w.data.frames > 0 else nil
}

wave :: proc(c: ^Canvas, b: Box, w: ^audio.Waveform, col: u32) {
	if w == nil {label(c, b, "Missing", c.theme.soft, .Small, true); return}
	rects: [256]s.FRect
	n := min(b.w, len(rects))
	d := c.scale
	factor := f32(b.h) * 0.49 / max(0.001, w.peak)
	for i in 0 ..< n {
		lo, hi := f32(0), f32(0)
		for j in i * 1024 / n ..< (i + 1) * 1024 / n {lo = min(lo, w.low[j]); hi = max(hi, w.high[j])}
		y := f32(b.y + b.h / 2) - hi * factor
		rects[i] = {f32(b.x + i) * d, y * d, d, max(d, (hi - lo) * factor * d)}
	}
	s.SetRenderDrawColor(c.renderer, u8(col >> 16), u8(col >> 8), u8(col), 255)
	s.RenderFillRects(c.renderer, &rects[0], i32(n))
}

sample_color :: proc(c: ^Canvas, i: int) -> u32 {return(
		c.theme.samples[max(0, i) % len(c.theme.samples)] \
	)}
sample_name :: proc(s: string) -> string {return strings.trim_suffix(
		strings.trim_suffix(s, ".wav"),
		".WAV",
	)}

sample_inspector :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	p := e.current.project
	if len(p.samples) == 0 {
		label(c, {8, 0, c.w - 44, 28}, "Electric keys", c.theme.fg, .Bold)
		if tool(c, {c.w - 34, 0, 28, 28}, .Play) {a^ = {
				op    = .Key,
				delta = 60,
			}}
		instrument_inspector(c, e, a)
		return
	}
	if e.swap.active {compare_controls(c, e, a); return}
	i := clamp(e.grid.row, 0, len(p.samples) - 1)
	w, h := c.w, c.h
	if p.samples[i].kind == model.SOUND_MIDI {midi_inspector(c, e, a, p.samples[i].name); return}
	head := Box{8, 0, w - 48, 28}
	fitted_label(c, head, sample_name(p.samples[i].name), c.theme.fg, .Bold)
	kind := p.samples[i].kind
	if tool(c, {w - 34, 0, 28, 28}, .Play) {a^ = {
			op    = .Preview,
			row   = i,
			delta = 60,
		}}
	if kind != "" {
		instrument_inspector(c, e, a)
		return
	}
	data := envelope(e, i)
	wavebox := Box{8, 29, w - 16, max(4, h - 93)}
	fill(c, wavebox, c.theme.bg)
	if data == nil {return}
	b := inset(wavebox, 4)
	from, to := p.samples[i].loop_start, p.samples[i].loop_end
	if e.drag.action.op == .WaveLoop &&
	   e.drag.moved {from, to = min(e.drag.initial, e.drag.value), max(e.drag.initial, e.drag.value)}
	if to > from && to <= data.frames {
		start, end := b.x + from * b.w / data.frames, b.x + to * b.w / data.frames
		fill(c, {start, b.y, max(1, end - start), b.h}, tint(c.theme.bg, c.theme.accent, 16))
		for edge in ([2]int{start, end}) {fill(c, {edge, b.y, 1, b.h}, c.theme.accent)}
	}
	wave(c, b, data, sample_color(c, i))
	if over(c, wavebox) && b.w > 0 {a^ = {
			op    = .WaveLoop,
			delta = clamp((c.mx - b.x) * data.frames / b.w, 0, data.frames),
			row   = b.x,
			col   = b.w,
		}}
	if at := sync.atomic_load(&e.rt.preview_frame); at > 0 && e.preview_row == i {
		pos := clamp(at * data.rate * b.w / RATE / data.frames, 0, b.w)
		fill(c, {b.x + pos, b.y, 1, b.h}, c.theme.playhead)
	}
	label(
		c,
		{9, h - 62, 87, 25},
		fmt.tprintf("%.1f kHz", f64(data.rate) / 1000),
		c.theme.dim,
		.Small,
	)
	figures(
		c,
		{w - 106, h - 62, 79, 25},
		fmt.tprintf("%.3f", f64(data.frames) / f64(data.rate)),
		c.theme.fg,
	)
	label(c, {w - 23, h - 62, 14, 25}, "s", c.theme.dim, .Small)
	hold_switch(c, e, a)
	if p.samples[i].loop_end > 0 {
		clear := Box{w - 88, h - 34, 80, 26}
		if over(c, clear) {fill(c, clear, c.theme.hover); a^ = {
				op = .ClearLoop,
			}}
		label(c, clear, "Clear loop", c.theme.accent, .Caption, true)
	} else {
		level_readout(
			c,
			{w - 83, h - 34, 70, 26},
			f64(20 * math.log10(max(0.00001, data.peak))),
			c.theme.dim,
		)
	}
}

draw :: proc(c: ^Canvas, e: ^Editor) -> Action {
	a: Action
	if e.space.colors.loaded {c.theme = e.space.colors.current}
	mx, my := c.mx, c.my
	if e.starter.active ||
	   e.channel.track.n > 0 ||
	   e.roll.form.active ||
	   e.tempo.open ||
	   e.signature.open {c.mx, c.my = -10000, -10000}
	if e.settings.active {c.theme = e.settings.theme; c.mx, c.my = -10000, -10000}
	p := e.current.project
	e.frame = display_frame(e)
	e.tick = frame_to_tick(e.frame, model.clock(p))
	// Hit-test the press before playhead follow can page the display.
	// Once captured, the drag itself suppresses follow as usual.
	if c.pressed && e.drag.action.op == .None {
		restore_time(e, .Arrangement)
		restore_time(e, .Roll)
		restore_time(e, .Sequencer)
	} else {
		follow_position(e)
	}
	e.nav.pending = {}
	update_levels(e, time.tick_now())
	// Header, tiled workspace and footer cover the entire frame.
	header(c, e, &a)
	draw_panels(c, e, &a)
	if e.menu {draw_menu(c, e, &a)}
	if e.palette.active {
		items := command_items(e)
		palette_draw(c, &e.palette, items, &a)
	}
	workspace_menu(c, e, &a)
	if e.midi.menu {draw_midi_menu(c, e, &a)}
	if e.signature.open {c.mx, c.my = mx, my; signature_draw(c, e, &a)}
	if e.tempo.open {c.mx, c.my = mx, my; tempo_draw(c, e, &a)}
	if e.plugin.active {plugin_draw(c, e, &a)}
	fill(c, {0, c.h - FOOT, c.w, FOOT}, c.theme.bg)
	fill(c, {0, c.h - FOOT, c.w, 1}, c.theme.rule)
	hint := help(a)
	if (a.op == .TempoMap || a.op == .Signature) && a.grip {hint = conductor_hint(e, a)}
	if a.op == .None && wave_visible(e) && !navigation_overlay(e) {hint = WAVE_HINT}
	if trim_locked(e, a.audio_edge) ||
	   a.op == .SplitAudio && pair_at(e, e.grid.clip_index) != nil {
		hint = LOCKED_TAKE_HINT
	} else if a.blend {
		if pair_selected(e, a.col) {
			hint = "Click to choose this take   ·   Enter   Hard cut   ·   Esc   Clear group"
		} else if b := pair_at(e, a.col); b != nil {
			hint = fmt.tprintf(
				"%d ms crossfade   ·   Click to select both takes and loop the exact range",
				b.milliseconds,
			)
		}
	} else if a.op == .UseTake ||
	   take_focus(e) && (a.op == .None || a.op == .Ruler || a.take_header) {
		hint = take_hint(e, a.op == .UseTake && a.delta == TAKE_FADE)
	}
	if (a.op == .Pan || a.op == .Fader) &&
	   automation_touch(e, a) {hint = automation_touch_hint(e, a)}
	if a.op == .Toggle || a.op == .Velocity {hint = step_hint(e, a)}
	col: u32 = c.theme.dim
	if e.typing &&
	   a.op ==
		   .None {hint = "Z  S  X  D  C  V  G  B • play     Q • next octave     K • exit Keys     Keep take • add a track"}
	if e.hint_size > 0 &&
	   (e.error ||
			   a.op != .UseTake &&
				   !a.take_header &&
				   a.op != .WaveEditor &&
				   !(a.op == .Seek && a.seek == .Waveform) &&
				   a.op != .MidiChannel &&
				   a.op != .Tempo &&
				   a.op != .TempoMap &&
				   a.op != .Signature &&
				   a.op != .ShowFreeze &&
				   a.op != .FreezeBypass &&
				   a.op != .Thaw &&
				   a.op != .ControlPoint &&
				   !(a.op == .Plugin && a.grip)) {
		hint = string(e.hint[:e.hint_size])
		if e.error {col = c.theme.warn}
	}
	if e.current.problem != "" && !e.error {hint = e.current.problem; col = c.theme.warn}
	if e.swap.active && !e.error {
		hint = "↑ ↓   Try sound     ·     A / B   Compare     ·     Enter   Keep B     ·     Esc   Cancel"
		if e.swap.silent {hint = "↑ ↓   Choose sound     ·     Enter   Keep B     ·     Esc   Cancel     ·     No preview"}
		col = c.theme.accent
	}
	if e.drag.action.op != .None {
		hint = "Release to apply   ·   Esc to cancel"
		if e.drag.action.op == .Key {
			hint = "Drag across keys to play    ·    Release to finish"
			if e.typing {hint = "Capturing take    ·    Drag across keys to play"}
			if e.drag.value >=
			   0 {hint = fmt.tprintf("%s    ·    %s", key_name(e.drag.value), hint)}
		}
		if e.drag.action.op ==
		   .Click {hint = fmt.tprintf("Metronome    %d dB    ·    Drag vertically to adjust", e.drag.value)}
		if e.drag.action.op == .Automation {hint = automation_feedback(e)}
		if e.drag.action.op == .Fader || e.drag.action.op == .Pan {
			if msg := automation_touch_hint(e, e.drag.action); msg != "" {hint = msg}
		}
		if e.drag.stroke.timing {hint = step_drag_hint(e)}
		if e.drag.action.op == .Seek {hint = "Drag to seek   ·   Esc restores position and loop"}
		if e.drag.roll.mode != .None {hint = roll_feedback(e)}
		if e.drag.clip.mode != .None {
			hint = clip_feedback(e, &e.drag)
			if e.drag.action.blend && !e.drag.moved {
				hint = "Release to select the pair and its range   ·   Esc   Cancel"
				if pair_selected(
					e,
					e.drag.action.col,
				) {hint = "Release to choose this take   ·   Esc   Cancel"}
			}
			col = c.theme.warn if e.drag.clip.length < e.drag.clip.minimum else c.theme.fg
		}
		if e.drag.action.op ==
		   .WaveLoop {hint = fmt.tprintf("Loop    %d – %d frames    ·    Release to save    ·    Esc to cancel", min(e.drag.initial, e.drag.value), max(e.drag.initial, e.drag.value))}
	}
	if e.file_target.valid {
		hint, col = drop_hint(e), c.theme.fg
		if e.file_target.layer && e.file_target.track.n == 0 {col = c.theme.warn}
	}
	if record_busy(e) {record_footer(c, e)} else {
		label(c, {12, c.h - FOOT, c.w - 428, FOOT}, hint, col, .Caption)
	}
	label(
		c,
		{c.w - 412, c.h - FOOT, 108, FOOT},
		"Saving…" if edit_busy(e) else fmt.tprintf("Saved   r%d", e.current.revision),
		c.theme.soft,
		.Small,
		true,
	)
	if !listen_footer(c, e, &a) {
		for n, i in ([2]int{len(p.tracks), len(p.clips)}) {
			x := c.w - 300 + i * 90
			figures(c, {x, c.h - FOOT, 32, FOOT}, fmt.tprint(n), c.theme.dim, .Caption)
			noun := "track" if i == 0 else "clip"
			if n != 1 {noun = "tracks" if i == 0 else "clips"}
			label(c, {x + 37, c.h - FOOT, 41, FOOT}, noun, c.theme.dim, .Caption)
		}
		label(c, {c.w - 221, c.h - FOOT, 14, FOOT}, "/", c.theme.soft, .Caption, true)
	}
	label(
		c,
		{c.w - 132, c.h - FOOT, 120, FOOT},
		"48 kHz   Stereo" if e.device || e.window == nil else "Audio offline",
		c.theme.dim,
		.Caption,
		true,
	)
	if e.channel.track.n > 0 {c.mx, c.my = mx, my; channel_draw(c, e, &a)}
	if e.roll.form.active {c.mx, c.my = mx, my; point_editor_draw(c, e, &a)}
	if e.settings.active {c.mx, c.my = mx, my; draw_settings(c, e, &a)}
	if e.starter.active {c.mx, c.my = mx, my; starter_draw(c, e, &a)}
	return a
}
