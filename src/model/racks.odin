// First-class articulations, MIDI CC fan-out, macro control surfaces,
// persistent live plug-in slots, and portable .sigrack presets.
// Pure model layer with no DSP, file, or UI dependencies.
package model

import "core:math"
import "core:strconv"
import "core:strings"

MAX_TRACK_DELAY_MS :: 500.0
MAX_ARTICULATIONS :: 512
MAX_TRACK_ARTICULATIONS :: 32
MAX_CC_FANOUT :: 512
MAX_MACROS :: 128
MAX_MACRO_TARGETS :: 16
MAX_PLUGIN_SLOTS :: 256
MAX_SLOT_PARAMS :: 512
MAX_TRACK_GROUPS :: 64
MAX_NOTE_DETAILS :: MAX_NOTES

// Per-track display color (#rrggbb lowercase hex) for orchestral section visual grouping.
Track_Color :: struct {
	track: string,
	color: string,
}

// Collapsible orchestral folder group in the Mixer (e.g. Strings, Brass, Woodwinds).
Track_Group :: struct {
	id, name, color: string,
	collapsed:       bool,
	tracks:          []string,
}

// FL-style per-note expression details: per-note stereo pan (-1..+1), fine pitch
// (-1200..+1200 cents), and portamento slide flag (smooth pitch glide to this note).
Note_Detail :: struct {
	pattern, note: string,
	pan:           f64,
	fine_pitch:    f64,
	slide:         bool,
}

// Per-track native negative or positive timing offset (-500..+500 ms).
// Stored sparsely at the project level so Track stays schema-14 compatible
// and zero-delay tracks serialize with zero extra bytes.
Track_Delay :: struct {
	track:    string,
	delay_ms: f64,
}

// Per-track musical articulation mapping. Notes tagged with an articulation ID
// automatically route to its MIDI channel, emit an optional keyswitch before
// attack, and shift timing by delay_ms (added to the track's own delay_ms).
Articulation :: struct {
	track, id, name: string,
	midi_channel:    int, // 0 = inherit track channel, else 1..16
	keyswitch:       int, // -1 = none, else MIDI key 0..127
	delay_ms:        f64, // -500..+500 ms per-articulation pre/post delay
}

// Flat POD entry declaring that MIDI CC `cc` on `track` fans out to every
// active articulation channel on that track (replacing KSP / MIDI Out hacks).
CC_Fanout :: struct {
	track: string,
	cc:    int,
}

// One target driven by a Macro control. Replaces cryptic formula controllers
// with explicit, inspectable, deterministic curve mappings.
Macro_Target :: struct {
	kind:   string, // "track.gain", "track.pan", "track.delay", "effect.param", "plugin.param", "midi.cc"
	track:  string, // track ID ("" for master effect/plugin)
	target: string, // effect ID, plugin slot ID, or CC number ("0".."127")
	param:  string, // effect parameter name or plugin parameter decimal ID
	min:    f64,
	max:    f64,
	curve:  string, // "linear", "exp", "log", "step", "invert"
}

// Named control-surface macro knob or toggle switch.
Macro :: struct {
	id, name, track: string, // track == "" for project-level macro
	value:           f64, // normalized 0..1
	bipolar:         bool,
	targets:         []Macro_Target,
}

// Persistent live VST3 or CLAP instrument/effect slot on a track or Master.
// Headless by default: no native GUI window is allocated until explicitly opened.
Plugin_Slot :: struct {
	id, track, name: string, // track == "" for Master effect
	role:            string, // "instrument" or "effect"
	format:          string, // "vst3" or "clap"
	module_path:     string, // optional trusted local module path hint
	class_id:        string, // VST3 32-hex or CLAP descriptor ID
	preset:          string, // optional linked project Plugin_Preset ID
	bypassed:        bool,
	multi_out_bus:   int, // 0 = main stereo, 1..15 = aux stereo bus
	parameters:      []Parameter, // decimal param ID -> normalized/native value
}

// Portable reusable instrument + articulation + FX + plugin + macro container (.sigrack).
Rack_Preset :: struct {
	version:       int,
	name:          string,
	midi_channel:  int,
	delay_ms:      f64,
	cc_fanout:     []int `json:",omitempty"`,
	articulations: []Articulation `json:",omitempty"`,
	effects:       []Effect `json:",omitempty"`,
	plugin_slots:  []Plugin_Slot `json:",omitempty"`,
	macros:        []Macro `json:",omitempty"`,
}

valid_delay_ms :: proc(ms: f64) -> bool {
	return(
		!math.is_nan(ms) &&
		!math.is_inf(ms) &&
		ms >= -MAX_TRACK_DELAY_MS &&
		ms <= MAX_TRACK_DELAY_MS \
	)
}

// Parse a MIDI CC expression kind such as "cc:11" -> (11, true).
parse_cc_kind :: proc(kind: string) -> (int, bool) {
	if !strings.has_prefix(kind, "cc:") {return -1, false}
	rest := kind[3:]
	if len(rest) < 1 || len(rest) > 3 {return -1, false}
	for c in rest {
		if c < '0' || c > '9' {return -1, false}
	}
	if len(rest) > 1 && rest[0] == '0' {return -1, false}
	n, ok := strconv.parse_int(rest, 10)
	if !ok || n < 0 || n > 127 {return -1, false}
	return n, true
}

valid_macro_curve :: proc(curve: string) -> bool {
	switch curve {
	case "", "linear", "exp", "log", "step", "invert":
		return true
	}
	return false
}

// Deterministic curve evaluation mapping normalized macro value [0,1] -> [min, max].
eval_macro_target :: proc "contextless" (value: f64, t: Macro_Target) -> f64 {
	x := clamp(value, 0.0, 1.0)
	shaped: f64
	switch t.curve {
	case "invert":
		shaped = 1.0 - x
	case "exp":
		shaped = x * x
	case "log":
		shaped = math.sqrt(x)
	case "step":
		shaped = 1.0 if x >= 0.5 else 0.0
	case:
		shaped = x
	}
	return t.min + (t.max - t.min) * shaped
}

// Resolve a track's articulation by ID. Returns (articulation, true) if found.
find_articulation :: proc(p: ^Project, track_id, id: string) -> (Articulation, bool) {
	if p == nil || id == "" {return {}, false}
	for art in p.articulations {
		if art.track == track_id && art.id == id {return art, true}
	}
	return {}, false
}

// Lookup a track's native delay in milliseconds (0 if unset).
track_delay_ms :: proc(p: ^Project, track_id: string) -> f64 {
	if p == nil {return 0.0}
	for td in p.track_delays {
		if td.track == track_id {return td.delay_ms}
	}
	return 0.0
}

// Effective timing offset in milliseconds for a note on track t.
note_delay_ms :: proc(p: ^Project, t: Track, articulation_id: string) -> f64 {
	total := track_delay_ms(p, t.id)
	if art, ok := find_articulation(p, t.id, articulation_id); ok {
		total += art.delay_ms
	}
	return clamp(total, -MAX_TRACK_DELAY_MS, MAX_TRACK_DELAY_MS)
}

// Effective 1-based MIDI channel for a note on track t.
note_midi_channel :: proc(p: ^Project, t: Track, articulation_id: string) -> int {
	if art, ok := find_articulation(p, t.id, articulation_id); ok && art.midi_channel > 0 {
		return art.midi_channel
	}
	return export_channel(t)
}

// Collect the distinct 1-based MIDI channels a track's articulations use (including track default).
track_channels :: proc(p: ^Project, t: Track, out: ^[16]int) -> int {
	seen: [17]bool
	n := 0
	base := export_channel(t)
	if base >= 1 && base <= 16 {
		seen[base] = true
		out[n] = base
		n += 1
	}
	if p != nil {
		for art in p.articulations {
			if art.track != t.id {continue}
			ch := art.midi_channel if art.midi_channel > 0 else base
			if ch >= 1 && ch <= 16 && !seen[ch] {
				seen[ch] = true
				out[n] = ch
				n += 1
			}
		}
	}
	return n
}

// Return true if CC number should fan out across all channels of track_id.
cc_should_fanout :: proc(p: ^Project, track_id: string, cc: int) -> bool {
	if p == nil || cc < 0 || cc > 127 {return false}
	for entry in p.cc_fanout {
		if entry.track == track_id && entry.cc == cc {return true}
	}
	return false
}

validate_track_delays :: proc(tracks: []Track, delays: []Track_Delay) -> string {
	if len(delays) > MAX_ITEMS {return "too many track delays"}
	for td, i in delays {
		if index(tracks, td.track) < 0 {return "track delay refers to missing track"}
		if !valid_delay_ms(td.delay_ms) {return "track delay must be -500..500 ms"}
		for j in 0 ..< i {
			if delays[j].track == td.track {return "duplicate track delay"}
		}
	}
	return ""
}

validate_articulations :: proc(tracks: []Track, arts: []Articulation) -> string {
	if len(arts) > MAX_ARTICULATIONS {return "too many articulations"}
	counts: [MAX_ITEMS]int
	for a, i in arts {
		ti := index(tracks, a.track)
		if ti < 0 {return "articulation refers to missing track"}
		counts[ti] += 1
		if counts[ti] > MAX_TRACK_ARTICULATIONS {return "too many articulations on track"}
		if !valid_id(a.id) {return "invalid articulation ID"}
		if !valid_name(a.name) {return "invalid articulation name"}
		for j in 0 ..< i {
			if arts[j].track == a.track && arts[j].id == a.id {return "duplicate articulation ID"}
		}
		if !valid_midi_channel(a.midi_channel) {return "invalid articulation MIDI channel"}
		if a.keyswitch < -1 ||
		   a.keyswitch > 127 {return "articulation keyswitch must be -1 or 0..127"}
		if !valid_delay_ms(a.delay_ms) {return "articulation delay must be -500..500 ms"}
	}
	return ""
}

validate_cc_fanout :: proc(tracks: []Track, ccs: []CC_Fanout) -> string {
	if len(ccs) > MAX_CC_FANOUT {return "too many CC fan-out entries"}
	for entry, i in ccs {
		if index(tracks, entry.track) < 0 {return "CC fan-out refers to missing track"}
		if entry.cc < 0 || entry.cc > 127 {return "CC fan-out number must be 0..127"}
		for j in 0 ..< i {
			if ccs[j].track == entry.track &&
			   ccs[j].cc == entry.cc {return "duplicate CC fan-out entry"}
		}
	}
	return ""
}

validate_plugin_slots :: proc(p: ^Project) -> string {
	if len(p.plugin_slots) > MAX_PLUGIN_SLOTS {return "too many plug-in slots"}
	for slot, i in p.plugin_slots {
		if !valid_id(slot.id) {return "invalid plug-in slot ID"}
		if !valid_name(slot.name) {return "invalid plug-in slot name"}
		for j in 0 ..< i {
			if p.plugin_slots[j].id == slot.id {return "duplicate plug-in slot ID"}
		}
		if slot.role != "instrument" && slot.role != "effect" {
			return "plug-in slot role must be instrument or effect"
		}
		if slot.format != "vst3" && slot.format != "clap" {
			return "plug-in slot format must be vst3 or clap"
		}
		if slot.track == "" {
			if slot.role == "instrument" {return "instrument plug-in slot requires a track"}
		} else if index(p.tracks, slot.track) < 0 {
			return "plug-in slot refers to missing track"
		}
		if len(slot.class_id) == 0 || len(slot.class_id) > MAX_PLUGIN_CLASS_BYTES {
			return "invalid plug-in slot class ID"
		}
		if slot.preset != "" && index(p.plugin_presets, slot.preset) < 0 {
			return "plug-in slot refers to missing project preset"
		}
		if slot.multi_out_bus < 0 || slot.multi_out_bus > 15 {
			return "plug-in slot multi_out_bus must be 0..15"
		}
		if len(slot.parameters) > MAX_SLOT_PARAMS {return "too many plug-in slot parameters"}
		for param, pi in slot.parameters {
			if len(param.name) == 0 ||
			   len(param.name) > 16 {return "invalid plug-in slot parameter ID"}
			for c in param.name {
				if c < '0' ||
				   c > '9' {return "plug-in slot parameter ID must be a decimal integer"}
			}
			for pj in 0 ..< pi {
				if slot.parameters[pj].name ==
				   param.name {return "duplicate plug-in slot parameter"}
			}
			if math.is_nan(param.value) || math.is_inf(param.value) {
				return "non-finite plug-in slot parameter"
			}
		}
	}
	return ""
}

validate_macros :: proc(p: ^Project) -> string {
	if len(p.macros) > MAX_MACROS {return "too many macros"}
	for m, i in p.macros {
		if !valid_id(m.id) {return "invalid macro ID"}
		if !valid_name(m.name) {return "invalid macro name"}
		for j in 0 ..< i {
			if p.macros[j].id == m.id {return "duplicate macro ID"}
		}
		if m.track != "" && index(p.tracks, m.track) < 0 {
			return "macro refers to missing track"
		}
		if math.is_nan(m.value) || math.is_inf(m.value) || m.value < 0.0 || m.value > 1.0 {
			return "macro value must be 0..1"
		}
		if len(m.targets) > MAX_MACRO_TARGETS {return "too many targets on macro"}
		for tgt in m.targets {
			if math.is_nan(tgt.min) ||
			   math.is_inf(tgt.min) ||
			   math.is_nan(tgt.max) ||
			   math.is_inf(tgt.max) {
				return "macro target bounds must be finite"
			}
			if !valid_macro_curve(tgt.curve) {return "unknown macro curve"}
			switch tgt.kind {
			case "track.gain", "track.pan", "track.delay":
				if index(p.tracks, tgt.track) < 0 {return "macro target refers to missing track"}
			case "effect.param":
				ei := index(p.effects, tgt.target)
				if ei < 0 {return "macro target refers to missing effect"}
				specs := effect_parameters(p.effects[ei].kind)
				found := false
				for s in specs {if s.name == tgt.param {found = true; break}}
				if !found {return "macro target refers to unknown effect parameter"}
			case "plugin.param":
				if index(p.plugin_slots, tgt.target) <
				   0 {return "macro target refers to missing plug-in slot"}
				if len(tgt.param) == 0 {return "macro plugin target requires a parameter ID"}
			case "midi.cc":
				if index(p.tracks, tgt.track) <
				   0 {return "macro MIDI CC target refers to missing track"}
				cc, ok := strconv.parse_int(tgt.target, 10)
				if !ok || cc < 0 || cc > 127 {return "macro MIDI CC target must be 0..127"}
			case:
				return "unknown macro target kind"
			}
		}
	}
	return ""
}

valid_hex_color :: proc(s: string) -> bool {
	if len(s) != 7 || s[0] != '#' {return false}
	for ch in s[1:] {
		ok := (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F')
		if !ok {return false}
	}
	return true
}

track_color_hex :: proc(p: ^Project, track_id: string) -> string {
	if p == nil {return ""}
	for tc in p.track_colors {
		if tc.track == track_id {return tc.color}
	}
	return ""
}

note_detail :: proc(p: ^Project, pattern_id, note_id: string) -> (Note_Detail, bool) {
	if p == nil {return {}, false}
	for nd in p.note_details {
		if nd.pattern == pattern_id && nd.note == note_id {return nd, true}
	}
	return {}, false
}

validate_track_colors :: proc(tracks: []Track, colors: []Track_Color) -> string {
	if len(colors) > MAX_ITEMS {return "too many track colors"}
	for tc, i in colors {
		if index(tracks, tc.track) < 0 {return "track color refers to missing track"}
		if !valid_hex_color(tc.color) {return "track color must be #RRGGBB hex"}
		for j in 0 ..< i {
			if colors[j].track == tc.track {return "duplicate track color entry"}
		}
	}
	return ""
}

validate_track_groups :: proc(tracks: []Track, groups: []Track_Group) -> string {
	if len(groups) > MAX_TRACK_GROUPS {return "too many track groups"}
	for g, i in groups {
		if !valid_id(g.id) {return "invalid track group ID"}
		if !valid_name(g.name) {return "invalid track group name"}
		if g.color != "" &&
		   !valid_hex_color(g.color) {return "track group color must be #RRGGBB hex"}
		for j in 0 ..< i {
			if groups[j].id == g.id {return "duplicate track group ID"}
		}
		if len(g.tracks) > MAX_ITEMS {return "too many tracks in group"}
		for tid, ti in g.tracks {
			if index(tracks, tid) < 0 {return "track group refers to missing track"}
			for tj in 0 ..< ti {
				if g.tracks[tj] == tid {return "duplicate track in group"}
			}
		}
	}
	return ""
}

validate_note_details :: proc(p: ^Project) -> string {
	if len(p.note_details) > MAX_NOTE_DETAILS {return "too many note details"}
	for nd, i in p.note_details {
		pi := index(p.patterns, nd.pattern)
		if pi < 0 {return "note detail refers to missing pattern"}
		if index(p.patterns[pi].notes, nd.note) < 0 {return "note detail refers to missing note"}
		if math.is_nan(nd.pan) || math.is_inf(nd.pan, 0) || nd.pan < -1.0 || nd.pan > 1.0 {
			return "note detail pan must be -1..1"
		}
		if math.is_nan(nd.fine_pitch) ||
		   math.is_inf(nd.fine_pitch, 0) ||
		   nd.fine_pitch < -1200.0 ||
		   nd.fine_pitch > 1200.0 {
			return "note detail fine_pitch must be -1200..1200 cents"
		}
		for j in 0 ..< i {
			if p.note_details[j].pattern == nd.pattern && p.note_details[j].note == nd.note {
				return "duplicate note detail entry"
			}
		}
	}
	return ""
}
