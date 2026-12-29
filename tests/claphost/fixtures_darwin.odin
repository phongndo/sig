package claphost_tests

import "base:runtime"
import "core:c/libc"
import "core:testing"

// Each freshly built image registers another set of thread-local
// cleaners. Loading distinct images can exhaust Odin's fixed slots.
@(private)
fixture_cache: [2]Fixture_Handle

// Odin's test executable skips @(fini). The C exit hook owns only
// images built in this process and never the supplied fixture paths.
@(private)
cleanup_fixtures :: proc "c" () {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	for &fh in fixture_cache {destroy_fixture(&fh)}
}

@(private)
cached_fixture :: proc(t: ^testing.T, kind: string) -> (Fixture_Handle, bool) {
	slot := &fixture_cache[1 if kind == "vst3" else 0]
	if slot.path == "" {
		// Cached paths must outlive the acquiring test's allocator.
		context.allocator = runtime.heap_allocator()
		built, ready := build_fixture(t, kind)
		if !ready {return {}, false}
		if fixture_cache[0].path == "" && fixture_cache[1].path == "" {
			if !testing.expect(t, libc.atexit(cleanup_fixtures) == 0) {
				destroy_fixture(&built)
				return {}, false
			}
		}
		slot^ = built
	}
	return Fixture_Handle{path = slot.path}, true
}
