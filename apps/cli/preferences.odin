package main

import "../../src/api"
import "../../src/config"
import "../../src/files"
import pref "../../src/preferences"
import ws "../../src/workspace"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// One short-lived command arena owns the decoded settings and response.
preference_input :: proc(path: string, limit: int) -> ([]byte, string) {
	if path != "-" {return files.read(path, limit)}
	buf := make([]byte, limit + 1)
	n := 0
	for n < len(buf) {
		got, err := os.read(os.stdin, buf[n:])
		if err != nil && err != .EOF {return nil, "could not read stdin"}
		n += got
		if err == .EOF || got == 0 {break}
	}
	if n > limit {return nil, "settings file is too large"}
	return buf[:n], ""
}

preference_error :: proc(machine: bool, err: string) -> int {
	if machine {
		data, _ := api.failure("settings", err)
		fmt.println(string(data))
	} else {fmt.eprintf("sig: %s\n", err)}
	return 1
}

settings_list :: proc(machine: bool, presets, custom: []string) -> int {
	if machine {
		data, _ := json.marshal(struct {
			ok:              bool,
			presets, custom: []string,
		}{true, presets, custom})
		fmt.println(string(data))
	} else {
		for name in presets {fmt.println(name)}
		for name in custom {fmt.printf("%s    (saved)\n", name)}
	}
	return 0
}

theme_command :: proc(args: []string, machine: bool) -> int {
	syntax :: "sig theme list | show [NAME] | use NAME | set FIELD '#rrggbb' | load FILE|- | reset"
	if len(args) < 1 {return usage(machine, syntax)}
	cmd := args[0]
	n := len(args)
	profile, why := config.load(pref.settings_dir())
	if why != "" {return preference_error(machine, why)}
	result: pref.Theme
	err: string
	switch {
	case cmd == "list" && n == 1:
		names: [pref.THEME_COUNT]string
		for &name, i in names {name = pref.theme_name(i)}
		return settings_list(machine, names[:], {})
	case cmd == "reset" && n == 1:
		result = pref.theme_default()
	case (cmd == "use" || cmd == "show") && n == 2:
		index := -1
		for i in 0 ..< pref.THEME_COUNT {
			if strings.equal_fold(pref.theme_name(i), args[1]) {index = i; break}
		}
		if index < 0 {return usage(machine, "unknown color scheme, see sig theme list")}
		result = pref.theme_preset(index)
	case cmd == "show" && n == 1:
		result, err = pref.load_theme_at(profile.dir, &profile.theme)
	case cmd == "load" && n == 2:
		data, issue := preference_input(args[1], pref.MAX_THEME_BYTES)
		if issue != "" {return preference_error(machine, issue)}
		result, err = pref.theme_decode(data)
	case cmd == "set" && n == 3:
		value, ok := pref.parse_color(args[2])
		if !ok {return usage(machine, "expected a quoted '#rrggbb' value")}
		result, err = pref.load_theme_at(profile.dir, &profile.theme)
		match := false
		for i in 0 ..< pref.COLOR_COUNT {
			if pref.color_name(i) ==
			   args[1] {pref.color_at(&result, i)^ = value; match = true; break}
		}
		if !match {return usage(machine, "unknown color field, see sig theme show")}
	case:
		return usage(machine, syntax)
	}
	if err != "" {return preference_error(machine, err)}
	if cmd != "show" {
		if issue := pref.save_theme_at(profile.dir, &result);
		   issue != "" {return preference_error(machine, issue)}
	}
	if machine {
		data, issue := pref.theme_encode(&result)
		if issue != "" {return preference_error(machine, issue)}
		fmt.println(string(data))
	} else if cmd == "show" {
		for i in 0 ..< pref.COLOR_COUNT {fmt.printf("%-12s #%06x\n", pref.color_name(i), pref.color_at(&result, i)^)}
	} else {fmt.println("Saved color scheme", pref.theme_file(profile.dir))}
	return 0
}

workspace_command :: proc(args: []string, machine: bool) -> int {
	syntax :: "sig workspace list | show [NAME] | use NAME | save NAME FILE|- | remove NAME | reset"
	if len(args) < 1 {return usage(machine, syntax)}
	profile, why := config.load(pref.settings_dir())
	if why != "" {return preference_error(machine, why)}
	root := profile.layouts
	cmd := args[0]
	n := len(args)
	name := args[1] if n >= 2 else pref.CURRENT
	layout: ws.Workspace
	err: string
	switch {
	case cmd == "list" && n == 1:
		items, issue := config.names(profile)
		if issue != "" {return preference_error(machine, issue)}
		saved := [dynamic]string{}
		for item in items {if item != pref.CURRENT {append(&saved, item)}}
		names: [len(ws.Preset)]string
		for preset in ws.Preset {names[int(preset)] = ws.preset_name(preset)}
		return settings_list(machine, names[:], saved[:])
	case cmd == "show" && n <= 2, cmd == "use" && n == 2:
		layout, err = config.resolve(profile, name)
	case cmd == "reset" && n == 1:
		layout = ws.preset(.Studio)
	case cmd == "save" && n == 3, cmd == "remove" && n == 2:
		if _, reserved := config.preset(profile.spec, name); reserved || name == pref.CURRENT {
			return usage(machine, "choose a name other than a preset or current")
		}
		if cmd == "remove" {
			if issue := pref.remove(root, name);
			   issue != "" {return preference_error(machine, issue)}
			if machine {fmt.println(`{"ok":true}`)} else {fmt.println("Removed", name)}
			return 0
		}
		data, issue := preference_input(args[2], ws.MAX_PRESET_BYTES)
		if issue != "" {return preference_error(machine, issue)}
		layout, err = ws.decode(data)
		if err == "" &&
		   !config.bound(
				   &layout,
				   profile.panels,
			   ) {return preference_error(machine, "custom panel is missing from config.lua")}
	case:
		return usage(machine, syntax)
	}
	if err != "" {return preference_error(machine, err)}
	if cmd != "show" {
		target := name if cmd == "save" else pref.CURRENT
		if issue := pref.save(root, target, &layout);
		   issue != "" {return preference_error(machine, issue)}
	}
	// Machine output is itself a portable layout, suitable for a pipe to save.
	if machine || cmd == "show" {
		data, issue := ws.encode(&layout)
		if issue != "" {return preference_error(machine, issue)}
		fmt.println(string(data))
	} else {fmt.println("Saved workspace", name if cmd == "save" else pref.CURRENT)}
	return 0
}
