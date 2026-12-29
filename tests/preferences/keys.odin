package preferences_test

import pref "../../src/preferences"
import "core:os"
import "core:testing"

@(test)
shortcut_catalog :: proc(t: ^testing.T) {
	keys := pref.key_defaults()
	for cmd in pref.Key_Command {
		info := pref.key_info(cmd)
		id, found := pref.key_find(info.id)
		testing.expect(t, found && id == cmd && info.title != "" && info.id != "")
		if info.default.key != 0 {
			for portable in ([2]bool{false, true}) {
				buf: pref.Key_Label
				s := pref.key_text(info.default, &buf, portable)
				ch, ok := pref.parse_chord(s)
				testing.expect(t, ok && ch == info.default, s)
			}
		}
		testing.expect(t, pref.key_set(&keys, cmd, info.default) == "")
	}
	for input in ([]string{"", "Ctrl+", "Cmd Shift", "Mod++E", "Ctrl+Cmd+X", "F13", "F01", " F7", "Shift+Shift+F5", "K+F2", "Mod+v "}) {
		_, ok := pref.parse_chord(input)
		testing.expect(t, !ok, input)
	}
	for input in ([]string{"Cmd+Q", "Ctrl+H", "Mod+W", "Mod+Shift+P", "F1", "Alt+M", "D", "Space", "Ctrl+V", "Ctrl+E"}) {
		ch, ok := pref.parse_chord(input)
		testing.expect(t, ok && pref.key_set(&keys, .KeysKeepTake, ch) != "", input)
	}
	testing.expect(t, pref.key_set(&keys, .ViewCommands, {}) != "")
	testing.expect(t, pref.key_set(&keys, .ViewSettings, {}) != "")
	testing.expect_value(t, keys, pref.key_defaults())
}

@(test)
preserve_earlier_shortcuts :: proc(t: ^testing.T) {
	data := `{"version":1,"bindings":{"notes.legato":"Mod+Shift+N","notes.reverse":"Mod+Shift+S","view.roll":"Mod+Shift+O"}}`
	keys, why := pref.key_decode(transmute([]byte)data)
	if !testing.expect(t, why == "", why) {return}
	before := pref.key_defaults()
	testing.expect(t, keys[.NotesLegato] == before[.FileTemplate] && keys[.FileTemplate] == {})
	testing.expect(
		t,
		keys[.NotesReverse] == before[.FileSaveTemplate] && keys[.FileSaveTemplate] == {},
	)
	testing.expect(t, keys[.ViewRoll] == before[.FileReference] && keys[.FileReference] == {})
	testing.expect(t, pref.key_set(&keys, .FileReference, before[.FileReference]) != "")
	zoom := `{"version":1,"bindings":{"notes.legato":"Mod+0","notes.reverse":"Mod+Shift+0"}}`
	keys, why = pref.key_decode(transmute([]byte)zoom)
	if !testing.expect(t, why == "", why) {return}
	testing.expect(t, keys[.NotesLegato] == before[.ViewFitSong] && keys[.ViewFitSong] == {})
	testing.expect(
		t,
		keys[.NotesReverse] == before[.ViewFitSelection] && keys[.ViewFitSelection] == {},
	)
	bad := `{"version":1,"bindings":{"file.reference":"Mod+Shift+O","notes.reverse":"Mod+Shift+O"}}`
	_, issue := pref.key_decode(transmute([]byte)bad)
	testing.expect(t, issue != "")
}

@(test)
shortcut_files :: proc(t: ^testing.T) {
	for s in ([]string{`{}`, `{"version":1,"bindings":[]}`, `{"version":2,"bindings":{}}`, `{"version":1,"bindings":{"notes.legato":"Cmd+N"}}`, `{"version":1,"bindings":{"bad":"F6"}}`, `{"version":1,"bindings":{"notes.legato":"F6","notes.legato":"F7"}}`, `{"version":1,"bindings":{"view.settings":""}}`, `{"version":1,"bindings":{"notes.legato":null}}`, `{"version":1,"bindings":{"notes.legato":"F6","notes.reverse":"F6"}}`, `{"version":1,"bindings":{},"other":0}`}) {
		keys, err := pref.key_decode(transmute([]byte)s)
		testing.expect(t, err != "" && keys == pref.key_defaults(), s)
	}
	dir, err := os.mkdir_temp("", "sig-key-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	path := pref.key_path(dir)
	defer delete(path)
	def, why := pref.load_keys(dir)
	testing.expect(t, def == pref.key_defaults() && why == "" && !os.exists(path))
	ch, _ := pref.parse_chord("Ctrl Shift Y")
	keys, issue := pref.update_keys(dir, .ViewMixer, ch)
	testing.expect(t, issue == "" && keys[.ViewMixer] == ch, issue)
	_, conflict := pref.update_keys(dir, .FileImportMidi, ch)
	testing.expect(t, conflict != "")
	_, clear_err := pref.update_keys(dir, .ViewRoll, {})
	loaded, load_err := pref.load_keys(dir)
	testing.expect(
		t,
		clear_err == "" && load_err == "" && loaded[.ViewMixer] == ch && loaded[.ViewRoll] == {},
	)
	testing.expect(t, os.write_entire_file(path, "incompatible") == nil)
	_, bad := pref.update_keys(dir, .ViewMixer, {})
	testing.expect(t, bad != "")
	raw, read_err := os.read_entire_file(path, context.allocator)
	defer delete(raw)
	testing.expect(t, read_err == nil && string(raw) == "incompatible")
	reset, reset_err := pref.update_keys(dir, {}, {}, reset_all = true)
	testing.expect(t, reset_err == "" && reset == def)
}
