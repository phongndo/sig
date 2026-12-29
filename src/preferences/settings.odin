// Per-user engine, editor and media preferences. Settings own their strings
// by value so editor snapshots never borrow the request or parsing arena.
package preferences

import "../files"
import "../wire"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

Setting_Text :: [512]byte
Setting_Path :: [4096]byte

Wheel_Glide :: enum u8 {
	Normal,
	Short,
	Off,
}
@(private, rodata)
WHEEL_GLIDES := [Wheel_Glide]string {
	.Normal = "normal",
	.Short  = "short",
	.Off    = "off",
}

Mixer_Density :: enum u8 {
	Normal,
	Compact,
	Wide,
}
@(private, rodata)
MIXER_DENSITIES := [Mixer_Density]string {
	.Normal  = "normal",
	.Compact = "compact",
	.Wide    = "wide",
}

Guide_Mode :: enum u8 {
	Off,
	Pattern,
	Arrangement,
}
@(private, rodata)
GUIDE_MODES := [Guide_Mode]string {
	.Off         = "off",
	.Pattern     = "pattern",
	.Arrangement = "arrangement",
}

Scale_Mode :: enum u8 {
	None,
	Major,
	Minor,
	Dorian,
	Phrygian,
	Lydian,
	Mixolydian,
	Pentatonic,
	Blues,
	Harmonic_Minor,
}
@(private, rodata)
SCALE_MODES := [Scale_Mode]string {
	.None           = "none",
	.Major          = "major",
	.Minor          = "minor",
	.Dorian         = "dorian",
	.Phrygian       = "phrygian",
	.Lydian         = "lydian",
	.Mixolydian     = "mixolydian",
	.Pentatonic     = "pentatonic",
	.Blues          = "blues",
	.Harmonic_Minor = "harmonic_minor",
}

scale_mode_name :: proc(m: Scale_Mode) -> string {
	return SCALE_MODES[m]
}

scale_root_name :: proc(root: int) -> string {
	names := [12]string{"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}
	return names[((root % 12) + 12) % 12]
}

// Return true if MIDI key belongs to the selected scale (or true when scale is None).
scale_contains :: proc "contextless" (root: int, mode: Scale_Mode, midi_key: int) -> bool {
	if mode == .None {return true}
	semi := ((midi_key - root) % 12 + 12) % 12
	masks := [Scale_Mode]u16 {
		.None           = 0b1111_1111_1111,
		.Major          = 0b1010_1011_0101, // 0,2,4,5,7,9,11
		.Minor          = 0b0101_1010_1101, // 0,2,3,5,7,8,10
		.Dorian         = 0b0110_1010_1101, // 0,2,3,5,7,9,10
		.Phrygian       = 0b0101_1010_1011, // 0,1,3,5,7,8,10
		.Lydian         = 0b1010_1101_0101, // 0,2,4,6,7,9,11
		.Mixolydian     = 0b0110_1011_0101, // 0,2,4,5,7,9,10
		.Pentatonic     = 0b0100_1010_1001, // 0,3,5,7,10 (minor pent)
		.Blues          = 0b0100_1110_1001, // 0,3,5,6,7,10
		.Harmonic_Minor = 0b1001_1010_1101, // 0,2,3,5,7,8,11
	}
	return (masks[mode] & (u16(1) << uint(semi))) != 0
}

// One second in either direction at the desktop capture rate.
MAX_RECORDING_OFFSET :: 48_000
Settings :: struct {
	audio_output, midi_input:       Setting_Text,
	buffer_frames, preview_gain_db: int,
	recording_count_in_bars:        int,
	recording_offset_frames:        int,
	follow_playhead, show_guides:   bool,
	guide_mode:                     Guide_Mode,
	mixer_density:                  Mixer_Density,
	scale_mode:                     Scale_Mode,
	scale_root:                     int,
	new_velocity:                   int,
	clip_snap:                      [4]byte,
	wheel_glide:                    Wheel_Glide,
	on_launch:                      [9]byte,
	sample_library, plugin_folder:  Setting_Path,
}
Setting_Change :: struct {
	key, value: string,
}

SETTING_KEYS :: [?]string {
	"audio_output",
	"buffer_frames",
	"recording_count_in_bars",
	"recording_offset_frames",
	"midi_input",
	"preview_gain_db",
	"follow_playhead",
	"show_guides",
	"guide_mode",
	"mixer_density",
	"scale_mode",
	"scale_root",
	"new_velocity",
	"clip_snap",
	"wheel_glide",
	"on_launch",
	"sample_library",
	"plugin_folder",
}
MAX_SETTINGS_BYTES :: 32 << 10
@(private)
SETTINGS_FILE :: "settings.json"

settings_default :: proc() -> Settings {
	return {
		buffer_frames = 256,
		preview_gain_db = -6,
		show_guides = false,
		guide_mode = .Off,
		mixer_density = .Normal,
		new_velocity = 108,
		clip_snap = {'b', 'e', 'a', 't'},
		on_launch = {'r', 'e', 's', 'u', 'm', 'e', 0, 0, 0},
	}
}

@(private)
text_field :: proc(s: ^Settings, key: string) -> []byte {
	switch key {
	case "audio_output":
		return s.audio_output[:]
	case "midi_input":
		return s.midi_input[:]
	case "on_launch":
		return s.on_launch[:]
	case "clip_snap":
		return s.clip_snap[:]
	case "sample_library":
		return s.sample_library[:]
	case "plugin_folder":
		return s.plugin_folder[:]
	}
	return nil
}

// Text borrows s. Number formatting uses context.temp_allocator.
get :: proc(s: ^Settings, key: string) -> string {
	switch key {
	case "buffer_frames":
		return fmt.tprintf("%d", s.buffer_frames)
	case "recording_count_in_bars":
		return fmt.tprintf("%d", s.recording_count_in_bars)
	case "recording_offset_frames":
		return fmt.tprintf("%d", s.recording_offset_frames)
	case "preview_gain_db":
		return fmt.tprintf("%d", s.preview_gain_db)
	case "new_velocity":
		return fmt.tprintf("%d", s.new_velocity)
	case "follow_playhead":
		return "true" if s.follow_playhead else "false"
	case "wheel_glide":
		return WHEEL_GLIDES[s.wheel_glide]
	case "mixer_density":
		return MIXER_DENSITIES[s.mixer_density]
	case "guide_mode":
		return GUIDE_MODES[s.guide_mode]
	case "scale_mode":
		return SCALE_MODES[s.scale_mode]
	case "scale_root":
		return fmt.tprintf("%d", s.scale_root)
	case "show_guides":
		return "true" if s.show_guides else "false"
	}
	buf := text_field(s, key)
	n := strings.index_byte(string(buf), 0)
	return string(buf[:n]) if n >= 0 else string(buf)
}

@(private)
setting_text :: proc(s: ^Settings, key, value: string) -> string {
	if key == "wheel_glide" {
		for name, mode in WHEEL_GLIDES {
			if value == name {s.wheel_glide = mode; return ""}
		}
		return "wheel_glide must be normal, short or off"
	}
	if key == "mixer_density" {
		for name, mode in MIXER_DENSITIES {
			if value == name {s.mixer_density = mode; return ""}
		}
		return "mixer_density must be normal, compact or wide"
	}
	if key == "guide_mode" {
		for name, mode in GUIDE_MODES {
			if value == name {
				s.guide_mode = mode
				s.show_guides = mode != .Off
				return ""
			}
		}
		return "guide_mode must be off, pattern or arrangement"
	}
	if key == "scale_mode" {
		for name, mode in SCALE_MODES {
			if value == name {s.scale_mode = mode; return ""}
		}
		return(
			"scale_mode must be none, major, minor, dorian, phrygian, lydian, mixolydian, pentatonic, blues or harmonic_minor" \
		)
	}
	buf := text_field(s, key)
	if len(buf) == 0 {return "unknown setting"}
	if len(value) > len(buf) ||
	   !utf8.valid_string(value) {return "invalid or oversized setting text"}
	for c in value {if c < 32 || c == 127 {return "control characters are not allowed"}}
	text := value
	when ODIN_OS == .Windows {win_buf: [512]byte}
	if key == "on_launch" {
		if text != "resume" &&
		   text != "sketchpad" &&
		   text != "example" {return "on_launch must be resume, sketchpad or example"}
	} else if key == "clip_snap" {
		if text != "bar" &&
		   text != "beat" &&
		   text != "step" &&
		   text != "off" {return "clip_snap must be bar, beat, step or off"}
	} else if (key == "sample_library" || key == "plugin_folder") && text != "" {
		valid: bool
		when ODIN_OS == .Windows {text, valid = valid_windows_abs_dir(text, &win_buf)} else {text, valid = valid_posix_abs_dir(text)}
		if !valid {return "choose an absolute folder below the drive root"}
	}
	for &byte_value in buf {byte_value = 0}
	copy(buf, text)
	return ""
}

@(private)
setting_number :: proc(s: ^Settings, key: string, n: int) -> string {
	switch key {
	case "buffer_frames":
		if n != 64 &&
		   n != 128 &&
		   n != 256 &&
		   n != 512 &&
		   n != 1024 {return "buffer_frames must be 64, 128, 256, 512 or 1024"}
		s.buffer_frames = n
	case "recording_count_in_bars":
		if n < 0 || n > 2 {return "recording_count_in_bars must be 0, 1 or 2"}
		s.recording_count_in_bars = n
	case "recording_offset_frames":
		if n < -MAX_RECORDING_OFFSET || n > MAX_RECORDING_OFFSET {
			return "recording_offset_frames must be -48000..48000"
		}
		s.recording_offset_frames = n
	case "preview_gain_db":
		if n < -60 || n > 0 {return "preview_gain_db must be -60..0"}
		s.preview_gain_db = n
	case "new_velocity":
		if n < 1 || n > 127 {return "new_velocity must be 1..127"}
		s.new_velocity = n
	case "scale_root":
		if n < 0 || n > 11 {return "scale_root must be 0..11"}
		s.scale_root = n
	case:
		return "unknown numeric setting"
	}
	return ""
}

// Empty values restore a single default. Validate the whole batch before
// replacing the caller's copy, including paired output and buffer changes.
change_settings :: proc(s: ^Settings, changes: []Setting_Change) -> string {
	if len(changes) < 1 ||
	   len(changes) > len(SETTING_KEYS) {return "expected one change per setting"}
	draft := s^
	defaults := settings_default()
	for c, i in changes {
		for earlier in changes[:i] {if earlier.key == c.key {return "duplicate setting"}}
		value := c.value
		if value == "" {value = get(&defaults, c.key)}
		switch c.key {
		case "buffer_frames",
		     "preview_gain_db",
		     "new_velocity",
		     "scale_root",
		     "recording_offset_frames",
		     "recording_count_in_bars":
			if len(value) > 6 {return "expected a decimal integer"}
			for ch, j in value {
				if j == 0 &&
				   (ch == '-' || (ch == '+' && c.key == "recording_offset_frames")) {continue}
				if ch < '0' || ch > '9' {return "expected a decimal integer"}
			}
			n, ok := strconv.parse_int(value, 10)
			if !ok {return "expected a decimal integer"}
			if err := setting_number(&draft, c.key, n); err != "" {return err}
		case "follow_playhead", "show_guides":
			if value != "true" && value != "false" {return "expected true or false"}
			if c.key == "follow_playhead" {
				draft.follow_playhead = value == "true"
			} else {
				draft.show_guides = value == "true"
				draft.guide_mode = .Pattern if draft.show_guides else .Off
			}
		case:
			if err := setting_text(&draft, c.key, value); err != "" {return err}
		}
	}
	s^ = draft
	return ""
}

// Expose typed values to the CLI without serializing fixed string storage.
settings_object :: proc(s: ^Settings) -> json.Object {
	obj := make(json.Object)
	obj["version"] = i64(1)
	for k in SETTING_KEYS {
		switch k {
		case "buffer_frames":
			obj[k] = i64(s.buffer_frames)
		case "recording_count_in_bars":
			obj[k] = i64(s.recording_count_in_bars)
		case "recording_offset_frames":
			obj[k] = i64(s.recording_offset_frames)
		case "preview_gain_db":
			obj[k] = i64(s.preview_gain_db)
		case "new_velocity":
			obj[k] = i64(s.new_velocity)
		case "scale_root":
			obj[k] = i64(s.scale_root)
		case "show_guides":
			obj[k] = s.show_guides
		case "follow_playhead":
			obj[k] = s.follow_playhead
		case:
			obj[k] = get(s, k)
		}
	}
	return obj
}

settings_decode :: proc(data: []byte) -> (Settings, string) {
	s := settings_default()
	if len(data) > MAX_SETTINGS_BYTES ||
	   !wire.safe(data) {return s, "invalid or oversized settings JSON"}
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	raw, err := json.parse(data, .JSON, true)
	obj, ok := raw.(json.Object)
	if err != nil || !ok {return s, "invalid settings JSON"}
	version, vok := obj["version"].(i64)
	if !vok || version != 1 {return s, "unsupported settings version"}
	for key, value in obj {
		switch key {
		case "version":
		case "buffer_frames",
		     "new_velocity",
		     "scale_root",
		     "preview_gain_db",
		     "recording_offset_frames",
		     "recording_count_in_bars":
			n, valid := value.(i64)
			if !valid {return settings_default(), "expected a JSON integer"}
			if why := setting_number(&s, key, int(n)); why != "" {return settings_default(), why}
		case "show_guides", "follow_playhead":
			enabled, valid := value.(bool)
			if !valid {return settings_default(), "expected a JSON boolean"}
			if key == "show_guides" {
				s.show_guides = enabled
				if !enabled {s.guide_mode = .Off} else if s.guide_mode == .Off {s.guide_mode = .Pattern}
			} else {s.follow_playhead = enabled}
		case:
			text, valid := value.(string)
			if !valid {return settings_default(), "expected a JSON string"}
			if why := setting_text(&s, key, text); why != "" {return settings_default(), why}
		}
	}
	return s, ""
}

// A long-lived client binds a profile once. Short-lived invocations may
// use the default wrappers and resolve the environment on each call.
settings_dir :: proc() -> string {return theme_config_dir()}

settings_path :: proc() -> string {
	dir := settings_dir()
	defer delete(dir)
	return settings_file(dir)
}

settings_file :: proc(dir: string) -> string {
	if dir == "" {return ""}
	when ODIN_OS == .Windows {return fmt.aprintf("%s\\%s", dir, SETTINGS_FILE)} else {return fmt.aprintf("%s/%s", dir, SETTINGS_FILE)}
}

@(private)
read_settings :: proc(dir: string, fd: files.Directory, initial: ^Settings) -> (Settings, string) {
	exists, why := settings_regular(dir, fd)
	if why != "" || !exists {return settings_base(initial), why}
	data, err := files.read_leaf(fd, SETTINGS_FILE, MAX_SETTINGS_BYTES)
	if err != "" {return settings_default(), "cannot read settings.json"}
	return settings_decode(data)
}

load_settings :: proc() -> (Settings, string) {
	dir := settings_dir()
	defer delete(dir)
	return load_settings_at(dir)
}

@(private)
settings_base :: proc(initial: ^Settings) -> Settings {
	if initial != nil {return initial^}
	return settings_default()
}

load_settings_at :: proc(dir: string, initial: ^Settings = nil) -> (Settings, string) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	if dir == "" {return settings_base(initial), ""}
	fd, why := settings_open(dir, false)
	if fd == files.INVALID {return settings_base(initial), why}
	defer files.close(fd)
	return read_settings(dir, fd, initial)
}

// Read under the writer lock so two clients editing different fields cannot
// overwrite each other's changes. A malformed file is never silently reset.
patch_settings :: proc(
	changes: []Setting_Change,
	expected: ^Settings = nil,
) -> (
	Settings,
	string,
) {
	dir := settings_dir()
	defer delete(dir)
	return patch_settings_at(dir, changes, expected)
}

patch_settings_at :: proc(
	dir: string,
	changes: []Setting_Change,
	expected: ^Settings = nil,
	initial: ^Settings = nil,
) -> (
	Settings,
	string,
) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	context.temp_allocator = context.allocator
	check := settings_default()
	if why := change_settings(&check, changes); why != "" {return settings_default(), why}
	if dir == "" {return settings_default(), "no user configuration directory available"}
	fd, why := settings_open(dir, true)
	if why != "" {return settings_default(), why}
	defer files.close(fd)
	s, err := read_settings(dir, fd, initial)
	if err != "" {return s, err}
	if expected != nil {
		// Reject the whole batch if another writer changed any edited field.
		// Unrelated edits remain in the current copy and survive this patch.
		for change in changes {
			if get(&s, change.key) !=
			   get(
				   expected,
				   change.key,
			   ) {return s, "Settings changed elsewhere. Reload before applying."}
		}
	}
	if err = change_settings(&s, changes); err != "" {return s, err}
	// Version 1 fills missing fields from defaults. Older readers reject
	// unknown keys, so omit newer fields at their defaults. CLI output
	// and Lua exports still include all settings.
	obj := settings_object(&s)
	if s.wheel_glide == .Normal {delete_key(&obj, "wheel_glide")}
	if s.mixer_density == .Normal {delete_key(&obj, "mixer_density")}
	if s.guide_mode == .Off {delete_key(&obj, "guide_mode")}
	if s.scale_mode == .None {delete_key(&obj, "scale_mode")}
	if s.scale_root == 0 {delete_key(&obj, "scale_root")}
	if get(&s, "on_launch") == "resume" {delete_key(&obj, "on_launch")}
	if s.recording_count_in_bars == 0 {delete_key(&obj, "recording_count_in_bars")}
	if s.recording_offset_frames == 0 {delete_key(&obj, "recording_offset_frames")}
	data, issue := json.marshal(obj, {sort_maps_by_key = true})
	if issue != nil ||
	   len(data) > MAX_SETTINGS_BYTES {return settings_default(), "cannot encode settings"}
	if !files.matches(fd, dir) {return settings_default(), "configuration directory changed"}
	if problem := files.publish_leaf(fd, SETTINGS_FILE, data, true);
	   problem != "" {return settings_default(), problem}
	return s, ""
}
