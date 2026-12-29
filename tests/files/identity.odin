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
