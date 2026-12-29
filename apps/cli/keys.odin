package main

import "../../src/config"
import pref "../../src/preferences"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

@(private)
Key_Row :: struct {
	id, group, title, chord, default: string,
	fixed, changed:                   bool,
}

keys_command :: proc(args: []string, machine: bool) -> int {
	syntax :: "sig keys list [SEARCH] | set ID CHORD | clear ID | reset [ID]"
	if len(args) == 0 {return usage(machine, syntax)}
	command, n := args[0], len(args)
	profile, why := config.load(pref.settings_dir())
	if why != "" {return preference_error(machine, why)}
	dir := profile.dir
	keys: pref.Keymap
	id: pref.Key_Command
	err: string
	filter := ""
	one := false
	switch {
	case command == "list" && n <= 2:
		keys, err = pref.load_keys(dir, &profile.keys)
		if n == 2 {filter = strings.to_lower(args[1])}
	case command == "reset" && n == 1:
		keys, err = pref.update_keys(dir, {}, {}, reset_all = true, initial = &profile.keys)
	case command == "set" && n == 3, (command == "reset" || command == "clear") && n == 2:
		id, one = pref.key_find(args[1])
		if !one {return usage(machine, "unknown command ID, see sig keys list")}
		ch: pref.Chord
		if command == "set" {
			ok: bool
			ch, ok = pref.parse_chord(args[2])
			if !ok {return usage(machine, "expected a shortcut such as Mod+Shift+Y or F6")}
		} else if command == "reset" {ch = pref.key_info(id).default}
		keys, err = pref.update_keys(dir, id, ch, initial = &profile.keys)
	case:
		return usage(machine, syntax)
	}
	if err != "" {return preference_error(machine, err)}
	rows: [dynamic]Key_Row
	labels, defaults: [pref.Key_Command]pref.Key_Label
	for cmd in pref.Key_Command {
		if one && cmd != id {continue}
		info := pref.key_info(cmd)
		chord := pref.key_text(keys[cmd], &labels[cmd], true)
		factory := pref.key_text(info.default, &defaults[cmd], true)
		if filter != "" {
			buf: pref.Key_Label
			display := pref.key_text(keys[cmd], &buf)
			hay := strings.to_lower(
				fmt.tprint(info.id, info.group, info.title, info.keywords, chord, display),
			)
			if !strings.contains(hay, filter) {continue}
		}
		append(
			&rows,
			Key_Row {
				info.id,
				info.group,
				info.title,
				chord,
				factory,
				pref.key_fixed(cmd),
				chord != factory,
			},
		)
	}
	if machine {
		data, issue := json.marshal(struct {
				ok:    bool,
				path:  string,
				items: []Key_Row,
			}{true, pref.key_path(dir), rows[:]})
		if issue != nil {return preference_error(machine, "could not encode shortcuts")}
		fmt.println(string(data))
	} else {
		for row in rows {
			flag := "  (fixed)" if row.fixed else ("  (custom)" if row.changed else "")
			fmt.printf(
				"%-24s %-16s %s%s\n",
				row.id,
				row.chord if row.chord != "" else "—",
				row.title,
				flag,
			)
		}
	}
	return 0
}
