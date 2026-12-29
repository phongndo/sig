package files_tests

import "../../src/files"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

// Also part of the standalone Windows files.exe suite. A link/rename
// and final handle close may change the writer's pre-commit timestamps.
@(test)
committed_reader_stamp :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	path, err := os.mkdir_temp("", "sig-stamp-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(path)
	dir, why := files.open_dir(path)
	if !testing.expect_value(t, why, "") {return}
	defer files.close(dir)
	leaf := "Take.wav"
	data := []byte{1, 2, 3, 4}
	for wrong_leaf in ([2]bool{false, true}) {
		w, problem := files.begin("Other.wav" if wrong_leaf else leaf, dir)
		if !testing.expect_value(t, problem, "") {return}
		defer files.discard(&w)
		if !testing.expect(t, files.write(&w, data)) {return}
		stamp, msg := files.commit_stamped(&w, leaf, len(data))
		if !testing.expect_value(t, msg, "") {return}
		if wrong_leaf {
			testing.expect(t, stamp == {})
			continue
		}
		r, issue := files.open_leaf_reader(dir, leaf, len(data))
		if !testing.expect_value(t, issue, "") {return}
		defer files.close_reader(&r)
		actual, ok := files.reader_stamp(&r)
		testing.expect(t, ok && stamp != {} && actual == stamp)
	}
}

@(test)
replace_only_expected_bytes :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	path, err := os.mkdir_temp("", "sig-replace-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(path)
	dir, why := files.open_dir(path)
	if !testing.expect_value(t, why, "") {return}
	defer files.close(dir)
	old, other := make([]byte, 65539), make([]byte, 65539)
	old[len(old) - 1], other[len(other) - 1] = 5, 6
	out := transmute([]byte)string("new version")
	name :: "project.json"
	if !testing.expect_value(t, files.publish_leaf(dir, name, old), "") {return}
	if !testing.expect_value(t, files.publish_leaf(dir, name, other, true), "") {return}
	// Equal size and first 64 KiB, different final bytes.
	testing.expect_value(t, files.publish_leaf(dir, name, out, true, old), files.LEAF_CHANGED)
	saved, read_err := files.read_leaf(dir, name, len(other))
	testing.expect(t, read_err == "" && string(saved) == string(other))
	testing.expect_value(t, files.publish_leaf(dir, name, out, true, other), "")
	testing.expect_value(t, files.publish_leaf(dir, name, other, true, old), files.LEAF_CHANGED)
	check, again := files.read_leaf(dir, name, len(out))
	testing.expect(t, again == "" && string(check) == string(out))
	files.remove_leaf(dir, name)
	testing.expect_value(t, files.publish_leaf(dir, name, other, true, out), files.LEAF_CHANGED)
	_, missing := files.read_leaf(dir, name, len(other))
	testing.expect(t, missing != "")
}
