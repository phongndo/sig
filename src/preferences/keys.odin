package preferences

import "core:fmt"
import "core:strings"

Key_Mod :: enum {
	Primary,
	Shift,
	Alt,
}
Chord :: struct {
	key: u8, // printable ASCII (upper case), or a key below
	mod: bit_set[Key_Mod;u8],
}
KEY_DELETE :: 127
KEY_HOME :: 128
KEY_F1 :: 129
KEY_LIMIT :: KEY_F1 + 12
Keymap :: [Key_Command]Chord

key_defaults :: proc() -> (keys: Keymap) {
	for cmd in Key_Command {keys[cmd] = key_info(cmd).default}
	return
}

// These defaults were introduced after v1 profiles shipped. A musician may
// already have assigned one of them. In that case leave the new action in the
// menu without a key. Explicit duplicates still fail normal validation.
key_keep_assignments :: proc(keys: ^Keymap, explicit: [Key_Command]bool) {
	for cmd in ([]Key_Command{.FileTemplate, .FileSaveTemplate, .FileReference, .ViewFitSong, .ViewFitSelection, .ClipSplit, .FileImportAudio, .TransportRecord, .TransportClick, .MeasureMix}) {
		if explicit[cmd] {continue}
		for other in Key_Command {
			if explicit[other] && keys[other] == keys[cmd] {
				keys[cmd] = {}
				break
			}
		}
	}
}

key_find :: proc(id: string) -> (Key_Command, bool) {
	for cmd in Key_Command {
		if id == key_info(cmd).id {return cmd, true}
	}
	return {}, false
}

Key_Label :: [32]byte

key_text :: proc(ch: Chord, out: ^Key_Label, portable := false) -> string {
	if ch.key == 0 {return ""}
	n := 0
	sep := "+" if portable else " "
	if .Primary in ch.mod {
		n += copy(out[n:], "Mod" if portable else ("Cmd" if ODIN_OS == .Darwin else "Ctrl"))
		n += copy(out[n:], sep)
	}
	if .Shift in ch.mod {n += copy(out[n:], "Shift"); n += copy(out[n:], sep)}
	if .Alt in ch.mod {n += copy(out[n:], "Alt"); n += copy(out[n:], sep)}
	switch ch.key {
	case ' ':
		n += copy(out[n:], "Space")
	case KEY_DELETE:
		n += copy(out[n:], "Delete")
	case KEY_HOME:
		n += copy(out[n:], "Home")
	case KEY_F1 ..< KEY_LIMIT:
		k := ch.key - KEY_F1 + 1
		out[n] = 'F'; n += 1
		if k >= 10 {out[n] = '1'; n += 1}
		out[n] = '0' + k % 10; n += 1
	case:
		out[n] = ch.key; n += 1
	}
	return string(out[:n])
}

// Mod means Command on macOS and Control elsewhere. Labels from either
// platform can be pasted into the CLI. Unknown/repeated modifiers fail.
parse_chord :: proc(text: string) -> (Chord, bool) {
	if len(text) == 0 || len(text) > 32 {return {}, false}
	ch: Chord
	rest := text
	for {
		i := strings.index_any(rest, "+ ")
		if i < 0 {break}
		part := rest[:i]; rest = rest[i + 1:]
		mod: Key_Mod
		switch {
		case strings.equal_fold(part, "Mod"),
		     strings.equal_fold(part, "Ctrl"),
		     strings.equal_fold(part, "Cmd"):
			mod = .Primary
		case strings.equal_fold(part, "Shift"):
			mod = .Shift
		case strings.equal_fold(part, "Alt"), strings.equal_fold(part, "Option"):
			mod = .Alt
		case:
			return {}, false
		}
		if mod in ch.mod {return {}, false}
		ch.mod += {mod}
	}
	switch {
	case len(rest) == 1:
		k := rest[0]
		if k >= 'a' && k <= 'z' {k -= 'a' - 'A'}
		if !(k >= 'A' && k <= 'Z' ||
			   k >= '0' && k <= '9' ||
			   strings.index_byte(",=[]-", k) >= 0) {return {}, false}
		ch.key = k
	case strings.equal_fold(rest, "Space"):
		ch.key = ' '
	case strings.equal_fold(rest, "Home"):
		ch.key = KEY_HOME
	case strings.equal_fold(rest, "Delete"):
		ch.key = KEY_DELETE
	case len(rest) >= 2 && (rest[0] == 'f' || rest[0] == 'F'):
		for i in 0 ..< 12 {
			key := Chord {
				key = KEY_F1 + u8(i),
			}
			buf: Key_Label
			if strings.equal_fold(rest, key_text(key, &buf)) {ch.key = key.key; return ch, true}
		}
		return {}, false
	case:
		return {}, false
	}
	return ch, true
}

key_fixed :: proc(cmd: Key_Command) -> bool {
	return cmd == .ViewCommands || cmd == .ViewSettings
}

@(private)
key_allowed :: proc(cmd: Key_Command, ch: Chord) -> string {
	if ch == key_info(cmd).default {return ""}
	if key_fixed(cmd) {return "This shortcut is always available"}
	if ch == {} {return ""}
	if ch.key > KEY_F1 && ch.key < KEY_LIMIT && (ch.mod == {} || ch.mod == {.Shift}) {return ""}
	if .Primary not_in ch.mod ||
	   !(ch.key >= 'A' && ch.key <= 'Z' || ch.key >= '0' && ch.key <= '9') {
		return "Use Cmd or Ctrl with a letter or digit, or F2–F12"
	}
	// Keep native window commands, common text operations, screenshot
	// chords and the alternate command-search shortcut available.
	if .Alt not_in ch.mod &&
	   (ch.mod == {.Primary} && strings.index_byte("AHKMQCXVW", ch.key) >= 0 ||
			   .Shift in ch.mod &&
				   strings.index_byte("345PHQW", ch.key) >=
					   0) {return "Reserved by the system, text input or command search"}
	return ""
}

key_set :: proc(keys: ^Keymap, cmd: Key_Command, ch: Chord) -> string {
	if err := key_allowed(cmd, ch); err != "" {return err}
	if ch != {} && ch.key != KEY_DELETE {
		for other in Key_Command {
			if cmd != other &&
			   keys[other] ==
				   ch {return fmt.tprintf("Already assigned to %s", key_info(other).title)}
		}
	}
	keys[cmd] = ch
	return ""
}
