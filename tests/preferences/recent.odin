package preferences_test

import pref "../../src/preferences"
import "core:fmt"
import "core:os"
import "core:testing"

@(test)
recent_projects :: proc(t: ^testing.T) {
	root, err := os.mkdir_temp("", "sig-recent-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(root)
	defer os.remove_all(root)
	dir := fmt.tprintf("%s/config", root)
	r := new(pref.Recent_Projects)
	defer free(r)
	if !testing.expect_value(t, pref.load_recent(dir, r), "") {return}
	testing.expect(t, r.count == 0 && !os.exists(dir))
	folders: [pref.RECENT_LIMIT + 2]string
	defer {for p in folders {delete(p)}}
	for &p, i in folders {
		folder := fmt.tprintf("%s/Étude %d.sigproj", root, i)
		if !testing.expect(t, os.mkdir(folder) == nil) {return}
		p, err = os.get_absolute_path(folder, context.allocator)
		if !testing.expect(t, err == nil) {return}
		if !testing.expect_value(t, pref.change_recent(dir, p), "") {return}
	}
	if !testing.expect_value(t, pref.load_recent(dir, r), "") {return}
	testing.expect(
		t,
		r.count == pref.RECENT_LIMIT &&
		pref.recent_path(r, r.count) == "" &&
		pref.recent_path(r, -1) == "",
	)
	for i in 0 ..< r.count {testing.expect_value(t, pref.recent_path(r, i), folders[len(folders) - 1 - i])}
	if !testing.expect_value(t, pref.change_recent(dir, folders[3]), "") {return}
	if !testing.expect_value(t, pref.load_recent(dir, r), "") {return}
	testing.expect(t, r.count == pref.RECENT_LIMIT && pref.recent_path(r, 0) == folders[3])
	testing.expect_value(t, pref.change_recent(dir, folders[3], true), "")
	testing.expect_value(t, pref.load_recent(dir, r), "")
	testing.expect(t, r.count == pref.RECENT_LIMIT - 1 && os.exists(folders[3]))
	for i in 0 ..< r.count {testing.expect_value(t, pref.recent_path(r, i) == folders[3], false)}
	testing.expect(t, pref.change_recent(dir, root) != "")
	testing.expect(t, pref.change_recent(dir, "../malformed.sigproj", true) != "")
	testing.expect(t, pref.change_recent(dir, fmt.tprintf("%s/../bad.sigproj", root), true) != "")
	path := fmt.tprintf("%s/recent.json", dir)
	for invalid in ([]string{`null`, `{}`, `{"version":1,"projects":[7]}`, `{"version":2,"projects":[]}`, `{"version":1,"projects":["relative.sigproj"]}`}) {
		if !testing.expect(t, os.write_entire_file(path, transmute([]byte)invalid) == nil) {return}
		testing.expect(t, pref.load_recent(dir, r) != "" && r.count == 0)
		testing.expect(t, pref.change_recent(dir, folders[5]) != "")
		data, problem := os.read_entire_file(path, context.allocator)
		if !testing.expect(t, problem == nil) {return}
		defer delete(data)
		testing.expect(t, string(data) == invalid)
	}
}
