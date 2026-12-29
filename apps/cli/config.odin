#+feature dynamic-literals
package main

import "../../src/api"
import cfg "../../src/config"
import pref "../../src/preferences"
import "core:encoding/json"
import "core:fmt"
import "core:slice"

@(private = "file")
CONFIG_USAGE :: "use sig config path | example | schema | show | check [FILE|-] | install FILE|- [--expect HASH] [--dry-run] | export"

@(private = "file")
config_error :: proc(machine: bool, why: string, code := "invalid", current := "") -> int {
	kind := "busy" if why == "busy" else code
	if machine {
		data, _ := api.reply(struct {
				ok:       bool,
				error:    struct {
					code, message: string,
				},
				revision: string,
			}{false, {kind, why}, current}, false)
		fmt.println(string(data))
	} else {
		fmt.eprintf("sig: %s\n", why)
		if current != "" {fmt.eprintf("Current revision %s\n", current)}
	}
	if kind == "busy" || kind == "conflict" {return 3}
	return 2 if kind == "invalid" else 1
}

@(private = "file")
config_json :: proc(value: json.Object) -> int {
	data, ok := api.reply(value)
	fmt.println(string(data))
	return 0 if ok else 1
}

@(private = "file")
config_source :: proc(source: string, machine: bool) -> int {
	if !machine {fmt.print(source); return 0}
	return config_json(
		json.Object {
			"ok" = true,
			"source" = source,
			"revision" = pref.source_revision(transmute([]byte)source),
		},
	)
}

@(private = "file")
config_schema :: proc(machine: bool) -> int {
	schema := cfg.schema()
	if machine {return config_json(schema)}
	fmt.printf("Sig Lua configuration v%d\n", cfg.VERSION)
	fmt.println("Run sig config example for a complete script.")
	for key in ([]string{"fields", "panels", "workspaces"}) {
		fmt.printf("  %-20s", key)
		for name in schema[key].(json.Array) {fmt.print(" ", name.(string))}
		fmt.println()
	}
	groups := [?][2]string {
		{"helpers", "Constructors"},
		{"sources", "Live sources"},
		{"theme", "Color options"},
		{"settings", "Setting defaults"},
		{"constraints", "Values and ranges"},
		{"limits", "Limits"},
		{"shortcuts", "Keyboard shortcuts"},
	}
	for group in groups {
		fmt.printf("\n%s\n", group[1])
		fields := schema[group[0]].(json.Object)
		names := make([dynamic]string, 0, len(fields))
		for key in fields {append(&names, key)}
		slice.sort(names[:])
		for name in names {
			value := fields[name]
			if arr, ok := value.(json.Array); ok {
				fmt.printf("  %-20s", name)
				for item in arr {
					if text, is_string := item.(string);
					   is_string {fmt.printf(" %s", text)} else {encoded, _ := api.reply(item); fmt.printf(" %s", string(encoded))}
				}
				fmt.println()
			} else {
				encoded, _ := api.reply(value)
				fmt.printf("  %-20s %s\n", name, string(encoded))
			}
		}
	}
	fmt.println("\nActions")
	for action in schema["actions"].(json.Array) {
		a := action.(json.Object)
		fmt.printf(
			"  %-24s %-16s %s\n",
			a["id"].(string),
			a["default"].(string),
			a["title"].(string),
		)
	}
	return 0
}

@(private = "file")
valid_expected :: proc(s: string) -> bool {
	if s == "none" {return true}
	if len(s) != 64 {return false}
	for ch in s {if !(ch >= '0' && ch <= '9' || ch >= 'a' && ch <= 'f') {return false}}
	return true
}

@(private = "file")
config_summary :: proc(
	p: ^cfg.Profile,
	c: ^cfg.Config,
	path, action, previous: string,
	dry, machine: bool,
) -> int {
	panels := make(json.Array, 0, len(c.panels))
	layouts := make(json.Array, 0, len(c.workspaces))
	for panel in c.panels {append(&panels, json.Object{"id" = panel.id, "title" = panel.title})}
	for &item in c.workspaces {append(&layouts, item.name)}
	theme, err := cfg.theme_object(&c.theme)
	if err != "" {return config_error(machine, err)}
	if machine {
		settings := pref.settings_object(&c.settings)
		delete_key(&settings, "version")
		return config_json(
			json.Object {
				"ok" = true,
				"version" = i64(cfg.VERSION),
				"path" = path,
				"revision" = p.revision,
				"state_dir" = p.dir,
				"settings" = settings,
				"theme" = theme,
				"keys" = cfg.keys_object(&c.keys),
				"panels" = panels,
				"workspaces" = layouts,
				"workspace" = c.workspace,
				"dry_run" = dry,
				"previous_revision" = previous,
			},
		)
	}
	if action == "install" {
		fmt.println("Validated without installing" if dry else "Installed", path)
	} else if action == "check" {
		if p.revision ==
		   "none" {fmt.println("No config.lua installed. Native preferences are valid.")} else {fmt.println("Configuration valid", path)}
	} else {fmt.println("Configuration", path)}
	fmt.printf("Revision   %s\n", p.revision)
	fmt.printf("Theme      %s\n", theme["base"].(string))
	fmt.printf("Workspace  %s\n", c.workspace)
	for &item in c.workspaces {fmt.printf("  %s\n", item.name)}
	for panel in c.panels {fmt.printf("Panel      %s  %s\n", panel.id, panel.title)}
	if action == "show" {
		fmt.println("Settings")
		for key in pref.SETTING_KEYS {
			text := pref.get(&c.settings, key)
			fmt.printf("  %-23s %s\n", key, text if text != "" else "(default)")
		}
		fmt.println("Custom shortcuts")
		changes := 0
		for cmd in pref.Key_Command {
			info := pref.key_info(cmd)
			if c.keys[cmd] == info.default {continue}
			label: pref.Key_Label
			chord := pref.key_text(c.keys[cmd], &label, true)
			fmt.printf("  %-24s %s\n", info.id, chord if chord != "" else "(cleared)")
			changes += 1
		}
		if changes == 0 {fmt.println("  (defaults)")}
	}
	return 0
}

config_command :: proc(args: []string, options: json.Object, machine: bool) -> int {
	if len(args) < 1 {return usage(machine, CONFIG_USAGE)}
	cmd := args[0]
	install := cmd == "install"
	input := install || cmd == "check" && len(args) == 2
	if len(args) != (2 if input else 1) ||
	   (!install && len(options) > 0) {return usage(machine, CONFIG_USAGE)}
	for key in options {if key != "dry-run" && key != "expect" {return usage(machine, CONFIG_USAGE)}}
	switch cmd {
	case "example":
		return config_source(#load("../../examples/config.lua", string), machine)
	case "schema":
		return config_schema(machine)
	case "path", "show", "check", "install", "export":
	case:
		return usage(machine, CONFIG_USAGE)
	}
	home := pref.settings_dir()
	path := pref.source_path(home)
	if path == "" {return config_error(machine, "no user configuration directory available", "io")}
	if cmd == "path" {
		if !machine {fmt.println(path); return 0}
		_, rev, why := pref.read_source(home, cfg.MAX_BYTES)
		if why != "" {return config_error(machine, why, "io")}
		return config_json(
			json.Object{"ok" = true, "path" = path, "revision" = rev, "installed" = rev != "none"},
		)
	}
	expected := options["expect"].(string) or_else "none"
	if !valid_expected(
		expected,
	) {return usage(machine, "--expect requires none or the full lowercase revision from sig config path --json")}
	dry := "dry-run" in options
	p: ^cfg.Profile
	data: []byte
	err: string
	if input {
		if args[1] == "" {return usage(machine, CONFIG_USAGE)}
		why: string; data, why = preference_input(args[1], cfg.MAX_BYTES)
		if why != "" {return config_error(machine, why, "io")}
		p, err = cfg.from_source(home, data)
		if !install {path = args[1]}
	} else {
		p, err = cfg.load(home)
	}
	if err != "" {return config_error(machine, err)}
	c, why := cfg.effective(p)
	if why != "" {return config_error(machine, why)}
	if cmd == "export" {
		source, problem := cfg.export_lua(c)
		if problem != "" {return config_error(machine, problem)}
		return config_source(source, machine)
	}
	previous := ""
	if install {
		_, current, issue := pref.read_source(home, cfg.MAX_BYTES)
		if issue != "" {return config_error(machine, issue, "io")}
		if current != expected {
			return config_error(
				machine,
				"config.lua changed or already exists. Verify its revision before replacing it.",
				"conflict",
				current,
			)
		}
		previous = current
		if !dry {
			rev, problem := pref.publish_source(home, data, expected, cfg.MAX_BYTES)
			if problem != "" {
				return config_error(
					machine,
					problem,
					"conflict" if rev != "" && rev != expected else "io",
					rev,
				)
			}
		}
	}
	return config_summary(p, c, path, cmd, previous, dry, machine)
}
