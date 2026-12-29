package main

import "../../src/api"
import pref "../../src/preferences"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

@(private = "file")
template_error :: proc(machine: bool, why: string, revision := -1, conflict := false) -> int {
	code := "conflict" if conflict else ("busy" if why == "busy" else "project")
	if machine {
		data, _ := api.failure(code, why, revision)
		fmt.println(string(data))
	} else {fmt.eprintf("sig: %s\n", why)}
	return 3 if code != "project" else 1
}

template_command :: proc(
	args: []string,
	options: json.Object,
	root: string,
	machine: bool,
) -> int {
	syntax :: "use sig template list | save NAME [--setup-only] [--expected-revision N] | new NAME DEST"
	if len(args) == 0 {return usage(machine, syntax)}
	opts := options
	config := pref.settings_dir()
	if config == "" {return template_error(machine, "no user configuration directory")}
	if args[0] == "list" {
		if len(args) != 1 || len(options) > 0 || root != "" {return usage(machine, syntax)}
		names, why := api.template_list(config)
		if why != "" {return template_error(machine, why)}
		items := make([]api.Template_Info, len(names))
		for &item, i in items {item = api.template_info(config, names[i])}
		if machine {
			data, _ := api.reply(struct {
				ok:        bool,
				templates: []api.Template_Info,
			}{true, items})
			fmt.println(string(data))
		} else {
			if len(items) ==
			   0 {fmt.println("No templates yet. Save one from a project with sig template save NAME.")}
			for t in items {
				if t.error != "" {fmt.printf("%s   %s\n", t.name, t.error); continue}
				fmt.printf(
					"%s   %.3f BPM   %d tracks   %d sounds   %d effects   %d notes",
					t.name,
					f64(t.tempo_milli) / 1000,
					t.tracks,
					t.samples,
					t.effects,
					t.notes,
				)
				if t.prints != 0 {fmt.printf("   Channel prints %d", t.prints)}
				fmt.println()
			}
		}
		return 0
	}
	if len(args) < 2 ||
	   !api.valid_template_name(
			   args[1],
		   ) {return usage(machine, "expected a template name without path separators")}
	name := args[1]
	switch args[0] {
	case "save":
		if len(args) != 2 || root == "" {return usage(machine, syntax)}
		setup := opts["setup_only"].(bool) or_else false
		delete_key(&opts, "setup_only")
		expected := -1
		if v, has := opts["expected-revision"]; has {
			n, ok := v.(i64)
			if !ok || n < 0 {return usage(machine, "expected-revision must be nonnegative")}
			expected = int(n)
			delete_key(&opts, "expected-revision")
		}
		if len(opts) > 0 {return usage(machine, syntax)}
		revision := -1
		err := api.template_save(config, root, name, !setup, expected, &revision)
		if err !=
		   "" {return template_error(machine, err, revision, expected >= 0 && revision >= 0 && expected != revision)}
		if machine {
			path := fmt.aprintf("%s/templates/%s%s", config, name, api.TEMPLATE_SUFFIX)
			data, _ := api.reply(struct {
				ok:         bool,
				name, path: string,
				revision:   int,
				setup_only: bool,
			}{true, name, path, revision, setup})
			fmt.println(string(data))
		} else {fmt.printf("Saved template %q from revision %d\n", name, revision)}
	case "new":
		if len(args) != 3 ||
		   args[2] == "" ||
		   len(options) != 0 ||
		   root != "" {return usage(machine, syntax)}
		path := args[2]
		if !strings.has_suffix(path, ".sigproj") {path = fmt.aprintf("%s.sigproj", path)}
		if err := api.template_new(config, name, path);
		   err != "" {return template_error(machine, err)}
		if machine {
			data, _ := api.reply(struct {
				ok:         bool,
				name, path: string,
				revision:   int,
			}{true, name, path, 0})
			fmt.println(string(data))
		} else {fmt.printf("Created %s from template %q\n", path, name)}
	case:
		return usage(machine, syntax)
	}
	return 0
}
