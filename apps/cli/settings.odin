package main

import "../../src/config"
import lib "../../src/library"
import pref "../../src/preferences"
import "core:encoding/json"
import "core:fmt"
import "core:os"

// User preferences are local to this machine. This command never opens an
// audio device, connects MIDI, scans folders or starts a plug-in.
settings_command :: proc(args: []string, machine: bool) -> int {
	syntax :: "sig settings show | set KEY VALUE [KEY VALUE ...] | reset KEY [KEY ...]"
	if len(args) < 1 {return usage(machine, syntax)}
	profile, profile_err := config.load(pref.settings_dir())
	if profile_err != "" {return preference_error(machine, profile_err)}
	s: pref.Settings
	err: string
	if args[0] == "show" && len(args) == 1 {
		s, err = pref.load_settings_at(profile.dir, &profile.settings)
	} else {
		width := 2 if args[0] == "set" else 1
		n := len(args) - 1
		if args[0] != "set" && args[0] != "reset" ||
		   n < width ||
		   n % width != 0 ||
		   n / width > len(pref.SETTING_KEYS) {
			return usage(machine, syntax)
		}
		changes := make([]pref.Setting_Change, n / width)
		for &c, i in changes {
			c.key = args[1 + i * width]
			if width == 2 {
				c.value = args[2 + i * width]
				if c.value ==
				   "" {return usage(machine, "use settings reset KEY to restore a default")}
			}
		}
		draft := pref.settings_default()
		if why := pref.change_settings(&draft, changes); why != "" {return usage(machine, why)}
		s, err = pref.patch_settings_at(profile.dir, changes, nil, &profile.settings)
	}
	if err != "" {return preference_error(machine, err)}
	path := pref.settings_file(profile.dir)
	effective := pref.settings_object(&s)
	sources := make(json.Object)
	for key in ([2]string{"sample_library", "plugin_folder"}) {
		env := "SIG_SAMPLE_LIBRARY" if key == "sample_library" else "SIG_PLUGIN_DIR"
		if value := os.get_env(env, context.allocator); value != "" {
			effective[key] = lib.root() if key == "sample_library" else value
			sources[key] = env
		} else if pref.get(&s, key) != "" {
			sources[key] = "user"
		} else {
			sources[key] = "default"
			if key == "sample_library" {effective[key] = lib.root()}
		}
	}
	if machine {
		data, issue := json.marshal(struct {
			ok:                           bool,
			path:                         string,
			settings, effective, sources: json.Object,
		}{true, path, pref.settings_object(&s), effective, sources}, {sort_maps_by_key = true})
		if issue != nil {return preference_error(machine, "cannot encode settings")}
		fmt.println(string(data))
		return 0
	}
	fmt.printf("Settings  %s\n", path)
	for key in pref.SETTING_KEYS {
		value := pref.get(&s, key)
		if source, ok := sources[key].(string); ok {
			actual := effective[key].(string)
			if key == "plugin_folder" && actual == "" {actual = "Standard plug-in folders"}
			fmt.printf("  %-23s %s  (%s)\n", key, actual, source)
		} else {
			if key == "audio_output" && value == "" {value = "System default"}
			if key == "midi_input" && value == "" {value = "Not connected"}
			fmt.printf("  %-23s %s\n", key, value)
		}
	}
	return 0
}
