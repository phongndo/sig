package plugin_tests

import "../../src/plugins"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(private)
make_macos_bundle :: proc(t: ^testing.T, bundle_dir: string) {
	testing.expect(t, os.mkdir(bundle_dir) == nil, bundle_dir)
	contents := fmt.aprintf("%s/Contents", bundle_dir)
	testing.expect(t, os.mkdir(contents) == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/MacOS", contents)) == nil)
	testing.expect(
		t,
		os.write_entire_file(
			fmt.aprintf("%s/Info.plist", contents),
			transmute([]byte)string("stub"),
		) ==
		nil,
	)
}

@(private)
make_arch_vst3_bundle :: proc(t: ^testing.T, bundle_dir, arch_dir: string) {
	testing.expect(t, os.mkdir(bundle_dir) == nil, bundle_dir)
	contents := fmt.aprintf("%s/Contents", bundle_dir)
	testing.expect(t, os.mkdir(contents) == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/%s", contents, arch_dir)) == nil)
}

@(test)
standard_os_roots_darwin_linux_and_windows :: proc(t: ^testing.T) {
	// Uses default tracking allocator to verify destroy_roots frees cleanly.
	mac := plugins.standard_roots_for(.Darwin, "/Users/alice/")
	defer plugins.destroy_roots(mac)
	if !testing.expect_value(t, len(mac), 6) {return}
	testing.expect_value(t, mac[0].path, "/Library/Audio/Plug-Ins/Components")
	testing.expect_value(t, mac[0].formats, plugins.Format_Set{.AU})
	testing.expect(t, mac[0].optional)
	testing.expect_value(t, mac[1].path, "/Library/Audio/Plug-Ins/VST3")
	testing.expect_value(t, mac[1].formats, plugins.Format_Set{.VST3})
	testing.expect_value(t, mac[2].path, "/Library/Audio/Plug-Ins/CLAP")
	testing.expect_value(t, mac[2].formats, plugins.Format_Set{.CLAP})
	testing.expect_value(t, mac[3].path, "/Users/alice/Library/Audio/Plug-Ins/Components")
	testing.expect_value(t, mac[4].path, "/Users/alice/Library/Audio/Plug-Ins/VST3")
	testing.expect_value(t, mac[5].path, "/Users/alice/Library/Audio/Plug-Ins/CLAP")

	lin := plugins.standard_roots_for(.Linux, "/home/bob")
	defer plugins.destroy_roots(lin)
	if !testing.expect_value(t, len(lin), 6) {return}
	testing.expect_value(t, lin[0].path, "/usr/lib/vst3")
	testing.expect_value(t, lin[1].path, "/usr/local/lib/vst3")
	testing.expect_value(t, lin[2].path, "/usr/lib/clap")
	testing.expect_value(t, lin[3].path, "/usr/local/lib/clap")
	testing.expect_value(t, lin[4].path, "/home/bob/.vst3")
	testing.expect_value(t, lin[5].path, "/home/bob/.clap")

	lin_sys := plugins.standard_roots_for(.Linux, "")
	defer plugins.destroy_roots(lin_sys)
	testing.expect_value(t, len(lin_sys), 4)

	// Explicit Windows Common Files + LocalAppData roots.
	win_roots := plugins.standard_roots_windows(
		`D:\Program Files\Common Files\`,
		`C:\Users\carol\AppData\Local\`,
	)
	defer plugins.destroy_roots(win_roots)
	if !testing.expect_value(t, len(win_roots), 4) {return}
	testing.expect_value(t, win_roots[0].path, `D:\Program Files\Common Files\VST3`)
	testing.expect_value(t, win_roots[0].formats, plugins.Format_Set{.VST3})
	testing.expect(t, win_roots[0].optional)
	testing.expect_value(t, win_roots[1].path, `D:\Program Files\Common Files\CLAP`)
	testing.expect_value(t, win_roots[1].formats, plugins.Format_Set{.CLAP})
	testing.expect_value(t, win_roots[2].path, `C:\Users\carol\AppData\Local\Programs\Common\VST3`)
	testing.expect_value(t, win_roots[2].formats, plugins.Format_Set{.VST3})
	testing.expect_value(t, win_roots[3].path, `C:\Users\carol\AppData\Local\Programs\Common\CLAP`)
	testing.expect_value(t, win_roots[3].formats, plugins.Format_Set{.CLAP})

	// Fallback default Common Files and OS_Layout.Windows with user home.
	win_default := plugins.standard_roots_for(.Windows, `C:\Users\carol`)
	defer plugins.destroy_roots(win_default)
	if !testing.expect_value(t, len(win_default), 4) {return}
	testing.expect_value(t, win_default[0].path, `C:\Program Files\Common Files\VST3`)
	testing.expect_value(t, win_default[1].path, `C:\Program Files\Common Files\CLAP`)
	testing.expect_value(
		t,
		win_default[2].path,
		`C:\Users\carol\AppData\Local\Programs\Common\VST3`,
	)
	testing.expect_value(
		t,
		win_default[3].path,
		`C:\Users\carol\AppData\Local\Programs\Common\CLAP`,
	)

	win_sys := plugins.standard_roots_windows("", "")
	defer plugins.destroy_roots(win_sys)
	testing.expect_value(t, len(win_sys), 2)
}

@(test)
discover_macos_linux_windows_bundles_filter_and_ordering :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig plugins test-*", context.allocator)
	assert(err == nil)
	defer os.remove_all(tmp)

	// Synthetic macOS, Linux, and Windows bundle layouts plus Unicode/spaces.
	make_macos_bundle(t, fmt.aprintf("%s/Alpha Synth.component", tmp))
	vendor := fmt.aprintf("%s/Vendor Ü", tmp)
	testing.expect(t, os.mkdir(vendor) == nil)
	make_macos_bundle(t, fmt.aprintf("%s/Klavier (v2).vst3", vendor))
	make_arch_vst3_bundle(t, fmt.aprintf("%s/LinuxVerb.VST3", vendor), "x86_64-linux")
	make_arch_vst3_bundle(t, fmt.aprintf("%s/WinVerb.vst3", vendor), "x86_64-win")
	make_macos_bundle(t, fmt.aprintf("%s/BundleClap.clap", tmp))
	testing.expect(
		t,
		os.write_entire_file(
			fmt.aprintf("%s/FlatClap.clap", vendor),
			transmute([]byte)string("binary-stub"),
		) ==
		nil,
	)
	testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/README.txt", tmp), transmute([]byte)string("hi")) ==
		nil,
	)
	// Nested plugin inside a valid bundle must NOT be descended into.
	make_macos_bundle(t, fmt.aprintf("%s/Alpha Synth.component/Contents/Hidden.vst3", tmp))

	cat := plugins.scan_directory(fmt.aprintf("%s/", tmp))
	testing.expect(t, !cat.truncated)
	testing.expect_value(t, len(cat.diagnostics), 0)
	if !testing.expect_value(t, len(cat.items), 6) {return}

	testing.expect_value(t, cat.items[0].format, plugins.Format.AU)
	testing.expect_value(t, cat.items[0].kind, plugins.Kind.Bundle)
	testing.expect_value(t, cat.items[0].name, "Alpha Synth")
	testing.expect_value(t, cat.items[0].extension, ".component")
	testing.expect_value(t, cat.items[0].basename, "Alpha Synth.component")

	testing.expect_value(t, cat.items[1].format, plugins.Format.VST3)
	testing.expect_value(t, cat.items[1].name, "Klavier (v2)")
	testing.expect_value(t, cat.items[2].format, plugins.Format.VST3)
	testing.expect_value(t, cat.items[2].name, "LinuxVerb")
	testing.expect_value(t, cat.items[3].format, plugins.Format.VST3)
	testing.expect_value(t, cat.items[3].name, "WinVerb")
	testing.expect_value(t, cat.items[4].format, plugins.Format.CLAP)
	testing.expect_value(t, cat.items[4].kind, plugins.Kind.Bundle)
	testing.expect_value(t, cat.items[4].name, "BundleClap")
	testing.expect_value(t, cat.items[5].format, plugins.Format.CLAP)
	testing.expect_value(t, cat.items[5].kind, plugins.Kind.File)
	testing.expect_value(t, cat.items[5].name, "FlatClap")

	vst_only := plugins.scan_directory(tmp, {.VST3})
	testing.expect_value(t, len(vst_only.items), 3)
	filtered := plugins.filter_catalog(cat.items, {.CLAP})
	testing.expect_value(t, len(filtered), 2)

	// Duplicate roots referring to the same directory must not duplicate descriptors.
	dup := plugins.scan(
		[]plugins.Root {
			{path = tmp, formats = plugins.ALL_FORMATS},
			{path = fmt.aprintf("%s/", tmp)},
		},
	)
	testing.expect_value(t, len(dup.items), 6)
}

@(test)
depth_bound_and_heap_destroy_leak_free :: proc(t: ^testing.T) {
	// Uses default tracking allocator (no arena) to verify plugins.destroy frees every allocation.
	tmp_arena: vm.Arena
	defer vm.arena_destroy(&tmp_arena)
	ta := vm.arena_allocator(&tmp_arena)

	tmp, err := os.mkdir_temp("", "sig plugins depth-*", ta)
	assert(err == nil)
	defer os.remove_all(tmp)

	cur := tmp
	for i in 0 ..< plugins.MAX_DEPTH + 2 {
		cur = fmt.aprintf("%s/d%d", cur, i, allocator = ta)
		testing.expect(t, os.mkdir(cur) == nil)
	}
	{
		context.allocator = ta
		make_macos_bundle(t, fmt.aprintf("%s/TooDeep.vst3", cur, allocator = ta))
		make_macos_bundle(t, fmt.aprintf("%s/Shallow.vst3", tmp, allocator = ta))
	}

	cat := plugins.scan_directory(tmp)
	defer plugins.destroy(&cat)
	testing.expect(t, cat.truncated)
	if !testing.expect_value(t, len(cat.items), 1) {return}
	testing.expect_value(t, cat.items[0].name, "Shallow")

	saw_depth := false
	for d in cat.diagnostics {
		if d.kind == .Depth_Limit {saw_depth = true}
	}
	testing.expect(t, saw_depth)
}
