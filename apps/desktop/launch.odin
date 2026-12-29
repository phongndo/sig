package main

import pref "../../src/preferences"
import "core:fmt"
import "core:os"
import "core:strings"

// Start once, then reopen the same writable project. Never overwrite a
// partial project, a renamed example or the user's edits on relaunch.
default_project :: proc(home: string, example := false) -> string {
	if home == "" {return ""}
	folder := fmt.tprintf("%s/Music/Sig", home)
	if err := os.mkdir_all(folder); err != nil && err != .Exist {return ""}
	if info, err := os.stat(folder, context.temp_allocator);
	   err != nil || info.type != .Directory {return ""}
	name := "Afterglow" if example else "Sketchpad"
	root := fmt.aprintf("%s/%s.sigproj", folder, name)
	if _, err := os.lstat(root, context.temp_allocator); err == .Not_Exist {
		report: Report
		if !send(root, &report, "studio" if example else "new", encode(struct {
				name: string,
			}{name})) {
			fmt.eprintln(string(report.hint[:report.hint_size]))
			delete(root)
			return ""
		}
	}
	return root
}

// An explicit command-line project always wins. Only a bare desktop launch
// considers a previous path. A missing disk never recreates that project.
launch_project :: proc(e: ^Editor, explicit, home, mode: string) -> bool {
	if explicit != "" {
		e.root = explicit
		e.manifest = fmt.aprintf("%s/project.json", explicit)
		return refresh(e, true)
	}
	e.owned_root = true
	missing := false
	if mode == "resume" {
		list := new(pref.Recent_Projects, context.temp_allocator)
		if pref.load_recent(e.space.loader.home, list) == "" && list.count > 0 {
			e.root = strings.clone(pref.recent_path(list, 0))
			e.manifest = fmt.aprintf("%s/project.json", e.root)
			if refresh(e, true) {return true}
			delete(e.root)
			delete(e.manifest)
			e.root, e.manifest = "", ""
			missing = true
		}
	}
	e.root = default_project(home, mode == "example")
	if e.root == "" {
		notice(e, "Cannot initialize the Music/Sig project directory", true)
		return false
	}
	e.manifest = fmt.aprintf("%s/project.json", e.root)
	if !refresh(e, true) {return false}
	if missing {notice(e, "Last project unavailable   ·   Opened Sketchpad", true)}
	return true
}

recent_available :: proc(e: ^Editor) -> bool {
	when WATCH_BUILD {return false} else {
		l := &e.space.loader
		return !l.hidden && !l.preview && l.home != ""
	}
}

// Only successful interactive opens contribute. Agent runs, headless
// rendering, layout previews and development reloads leave this list alone.
remember_project :: proc(e: ^Editor) {
	if e.window == nil || !recent_available(e) {return}
	if err := pref.change_recent(e.space.loader.home, e.root);
	   err != "" {notice(e, fmt.tprintf("Recent projects   ·   %s", err), true)}
}
