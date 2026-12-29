package model

Project :: struct {
	name:           string,
	tempo_milli:    int,
	tracks:         []Track,
	patterns:       []Pattern,
	clips:          []Clip,
	samples:        []Sample,
	routes:         []Route,
	effects:        []Effect,
	audio_clips:    []Audio_Clip,
	meter:          Meter,
	automation:     []Automation_Lane,
	plugin_presets: []Plugin_Preset,
	freezes:        []Frozen_Lane,
	blends:         []Blend,
	prints:         []Channel_Print `json:",omitempty"`,
	tempo_points:   []Tempo_Point `json:",omitempty"`,
	meter_points:   []Meter_Point `json:",omitempty"`,
	track_delays:   []Track_Delay `json:",omitempty"`,
	articulations:  []Articulation `json:",omitempty"`,
	cc_fanout:      []CC_Fanout `json:",omitempty"`,
	macros:         []Macro `json:",omitempty"`,
	plugin_slots:   []Plugin_Slot `json:",omitempty"`,
	track_colors:   []Track_Color `json:",omitempty"`,
	track_groups:   []Track_Group `json:",omitempty"`,
	note_details:   []Note_Detail `json:",omitempty"`,
}

Track :: struct {
	id, name:       string,
	gain_db, pan:   f64,
	muted, solo:    bool,
	output_gain_db: f64, // Primary path only, including the implicit Master output.
	midi_channel:   int, // MIDI export and scheduled plug-ins. Zero defaults to channel one.
}

valid_midi_channel :: proc(channel: int) -> bool {
	return channel >= 0 && channel <= 16
}

// Return a 1-based MIDI channel for a validated track.
export_channel :: proc(track: Track) -> int {
	return 1 if track.midi_channel == 0 else track.midi_channel
}

Pattern :: struct {
	id, name:   string,
	length:     int,
	notes:      []Note,
	expression: []Expression_Event `json:",omitempty"`,
}

// Controller identity and tie order belong to the pattern, like notes.
// The destination track supplies the channel at each placement.
Expression_Event :: struct {
	id, kind, phase: string,
	tick, value:     int,
}

MAX_EXPRESSION_EVENTS :: 16384

// Interleave with note-offs (1) and note-ons (3). At adjacent clip
// boundaries finish the earlier placement before starting the next.
expression_order :: proc(phase: string) -> int {
	switch phase {
	case "before":
		return 0
	case "attack":
		return 2
	case "after":
		return 4
	}
	return -1
}

expression_neutral :: proc(kind: string) -> int {
	return 8192 if kind == "bend" else 0
}

valid_expression :: proc(e: Expression_Event) -> bool {
	if e.tick < 0 || e.tick > MAX_TICK || e.value < 0 {return false}
	if expression_order(e.phase) < 0 {return false}
	switch e.kind {
	case "bend":
		return e.value <= 16383
	case "sustain", "mod", "pressure":
		return e.value <= 127
	}
	if _, ok := parse_cc_kind(e.kind); ok {return e.value <= 127}
	return false
}

Note :: struct {
	id, sample:          string,
	tick, key, velocity: int,
	duration:            int, // ticks, zero plays the entire sample once
	articulation:        string `json:",omitempty"`,
}
Clip :: struct {
	id, track, pattern: string,
	tick:               int,
	muted:              bool,
}

// A stable sample ID can also address a built-in voice or a silent MIDI lane.
// Empty kind is the original WAV-backed representation.
SOUND_KEYS :: "keys-v1"
SOUND_MIDI :: "midi"

// An editor or device can retain this small discriminant past the lifetime
// of its project snapshot. Only the versioned string is written to disk.
Sound_Class :: enum u8 {
	Wave,
	Keys,
	Midi,
	Unknown,
}

sound_class :: proc(kind: string) -> Sound_Class {
	switch kind {
	case "":
		return .Wave
	case SOUND_KEYS:
		return .Keys
	case SOUND_MIDI:
		return .Midi
	case:
		return .Unknown
	}
}

valid_sound :: proc(kind: string) -> bool {
	c := sound_class(kind)
	return c == .Keys || c == .Midi
}

Sample :: struct {
	id, name:             string,
	loop_start, loop_end: int, // optional source frames [start, end) for held notes
	kind:                 string `json:",omitempty"`,
	preset:               string `json:",omitempty"`, // Inert project preset ID for MIDI sounds.
}

PPQ :: 960
BAR :: 4 * PPQ // Common time only. Use bar_ticks for project positions.
MAX_TICK :: 1_000_000_000

// Absolute tick -> absolute sample frame. Round half up, never accumulate deltas.
frame :: proc {
	frame_constant,
	frame_clock,
}

@(private)
frame_constant :: proc "contextless" (tick, tempo_milli, rate: int) -> int {
	if tick < 0 ||
	   tick > MAX_TICK ||
	   tempo_milli < 20_000 ||
	   tempo_milli > 400_000 ||
	   rate < 8000 ||
	   rate > 192000 {return -1}
	denom := i128(tempo_milli) * PPQ
	return int((i128(tick) * 60000 * i128(rate) + denom / 2) / denom)
}

// Last tick whose rounded frame has started, including exact half-frame
// ties. Inverting round-half-up requires a strict upper bound on tick.
tick_at_frame :: proc {
	tick_at_frame_constant,
	tick_at_frame_clock,
}

@(private)
tick_at_frame_constant :: proc "contextless" (sample_frame, tempo_milli, rate: int) -> int {
	if sample_frame < 0 || frame(0, tempo_milli, rate) < 0 {return -1}
	n := (2 * i128(sample_frame) + 1) * i128(tempo_milli) * PPQ - 1
	return int(min(n / (2 * 60000 * i128(rate)), MAX_TICK))
}

// Bar and beat are one-based. Sub-beat tick is zero-based.
position :: proc "contextless" (bar, beat, tick: int, m := Meter{}) -> int {
	meter := resolved_meter(m)
	length := bar_ticks(meter)
	unit := beat_ticks(meter)
	if length <= 0 ||
	   bar < 1 ||
	   bar > 1 + MAX_TICK / length ||
	   beat < 1 ||
	   beat > meter.numerator ||
	   tick < 0 ||
	   tick >= unit {return -1}
	n := (bar - 1) * length + (beat - 1) * unit + tick
	return n if n <= MAX_TICK else -1
}
