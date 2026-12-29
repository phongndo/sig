package preferences

import "../files"
import "../wire"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"

KEY_FILE :: "keys.json"
KEY_FILE_LIMIT :: 8192

// The caller owns the nonempty directory and path strings. Loaded maps
// contain no pointers into the file. Only explicit edits create the folder.
key_dir :: proc() -> string {return theme_config_dir()}

key_path :: proc(dir: string) -> string {
	if dir == "" {return ""}
	when ODIN_OS == .Windows {return fmt.aprintf(`%s\%s`, dir, KEY_FILE)}
	return fmt.aprintf("%s/%s", dir, KEY_FILE)
}

key_decode :: proc(data: []byte) -> (Keymap, string) {
	def := key_defaults()
	if len(data) > KEY_FILE_LIMIT || !wire.safe(data) {return def, "Invalid keys.json"}
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	val, err := json.parse(data, .JSON, true)
	obj, ok := val.(json.Object)
	if err != nil ||
	   !ok ||
	   len(obj) != 2 {return def, "Expected version and bindings in keys.json"}
	version, valid := obj["version"].(i64)
	if !valid || version != 1 {return def, "Unsupported shortcut format"}
	rows, good := obj["bindings"].(json.Object)
	if !good {return def, "Expected bindings object in keys.json"}
	keys := def
	explicit: [Key_Command]bool
	for id, value in rows {
		cmd, known := key_find(id)
		text, legal := value.(string)
		if !known || !legal {return def, "Invalid shortcut entry"}
		ch: Chord
		if text != "" {
			ch, legal = parse_chord(text)
			if !legal {return def, "Invalid shortcut chord"}
		}
		keys[cmd] = ch
		explicit[cmd] = true
	}
	key_keep_assignments(&keys, explicit)
	// Validate the final map so swapping chords is independent of JSON order.
	for cmd in Key_Command {
		if why := key_set(&keys, cmd, keys[cmd]); why != "" {return def, why}
	}
	return keys, ""
}

@(private)
key_base :: proc(initial: ^Keymap) -> Keymap {
	if initial != nil {return initial^}
	return key_defaults()
}

@(private)
key_read :: proc(fd: files.Directory, dir: string, initial: ^Keymap) -> (Keymap, string) {
	exists, err := settings_regular(dir, fd, KEY_FILE)
	if err != "" || !exists {return key_base(initial), err}
	data, why := files.read_leaf(fd, KEY_FILE, KEY_FILE_LIMIT)
	if why != "" {return key_defaults(), "Cannot read keys.json"}
	return key_decode(data)
}

load_keys :: proc(dir: string, initial: ^Keymap = nil) -> (Keymap, string) {
	if dir == "" {return key_base(initial), ""}
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	fd, why := settings_open(dir, false)
	if why != "" || fd == files.INVALID {return key_base(initial), why}
	defer files.close(fd)
	return key_read(fd, dir, initial)
}

// Re-read under the directory writer lock. A second running editor must not
// silently lose another command's just-saved binding. Only a full reset can
// replace an incompatible preferences file.
update_keys :: proc(
	dir: string,
	cmd: Key_Command,
	ch: Chord,
	reset_all := false,
	initial: ^Keymap = nil,
) -> (
	Keymap,
	string,
) {
	if dir == "" {return {}, "No user configuration directory available"}
	if !reset_all {if err := key_allowed(cmd, ch); err != "" {return {}, err}}
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	fd, why := settings_open(dir, true)
	if why != "" {return {}, why}
	defer files.close(fd)
	keys := key_defaults()
	if reset_all {
		if _, err := settings_regular(dir, fd, KEY_FILE); err != "" {return {}, err}
	} else {
		keys, why = key_read(fd, dir, initial)
		if why != "" {return {}, why}
		if err := key_set(&keys, cmd, ch); err != "" {return {}, err}
	}
	rows := make(json.Object)
	labels: [Key_Command]Key_Label
	for id in Key_Command {
		item := key_info(id)
		if keys[id] != item.default {rows[item.id] = key_text(keys[id], &labels[id], true)}
	}
	data, err := json.marshal(struct {
		version:  int,
		bindings: json.Object,
	}{1, rows}, {sort_maps_by_key = true})
	if err != nil || len(data) > KEY_FILE_LIMIT {return {}, "Cannot encode keys.json"}
	if issue := files.publish_leaf(fd, KEY_FILE, data, true);
	   issue != "" {return {}, "Cannot save keys.json"}
	return keys, ""
}
