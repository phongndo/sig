#+build darwin, linux
package plugin_tests

import "../../src/plugins"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
malformed_bundles_and_symlink_safety :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	tmp, err := os.mkdir_temp("", "sig plugins safety-*", context.allocator)
	assert(err == nil)
	defer os.remove_all(tmp)

	scan_dir := fmt.aprintf("%s/scan", tmp)
	outside_dir := fmt.aprintf("%s/outside", tmp)
	testing.expect(t, os.mkdir(scan_dir) == nil)
	testing.expect(t, os.mkdir(outside_dir) == nil)

	// Valid plugin placed OUTSIDE the scan root to verify symlinks never escape into it.
	make_macos_bundle(t, fmt.aprintf("%s/Escaped.vst3", outside_dir))

	// 1. Symlinked subdirectory pointing outside scan_dir.
	testing.expect(
		t,
		posix.symlink(
			strings.clone_to_cstring(outside_dir),
			strings.clone_to_cstring(fmt.aprintf("%s/link-dir", scan_dir)),
		) ==
		.OK,
	)
	// 2. Symlinked plugin bundle pointing directly at Escaped.vst3.
	testing.expect(
		t,
		posix.symlink(
			strings.clone_to_cstring(fmt.aprintf("%s/Escaped.vst3", outside_dir)),
			strings.clone_to_cstring(fmt.aprintf("%s/LinkPlugin.vst3", scan_dir)),
		) ==
		.OK,
	)
	// 3. Symlinked root itself must be refused with Root_Symlink diagnostic.
	sym_root := fmt.aprintf("%s/sym-root", tmp)
	testing.expect(
		t,
		posix.symlink(strings.clone_to_cstring(outside_dir), strings.clone_to_cstring(sym_root)) ==
		.OK,
	)

	// 4. Malformed bundles and files inside scan_dir.
	testing.expect(
		t,
		os.write_entire_file(
			fmt.aprintf("%s/File.vst3", scan_dir),
			transmute([]byte)string("x"),
		) ==
		nil,
	)
	testing.expect(
		t,
		os.write_entire_file(
			fmt.aprintf("%s/File.component", scan_dir),
			transmute([]byte)string("x"),
		) ==
		nil,
	)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/Empty.clap", scan_dir), nil) == nil)
	make_macos_bundle(t, fmt.aprintf("%s/.vst3", scan_dir))
	testing.expect(t, os.mkdir(fmt.aprintf("%s/NoContents.component", scan_dir)) == nil)
	sym_bundle := fmt.aprintf("%s/SymContents.vst3", scan_dir)
	testing.expect(t, os.mkdir(sym_bundle) == nil)
	testing.expect(
		t,
		posix.symlink(
			strings.clone_to_cstring(fmt.aprintf("%s/Escaped.vst3/Contents", outside_dir)),
			strings.clone_to_cstring(fmt.aprintf("%s/Contents", sym_bundle)),
		) ==
		.OK,
	)
	no_plist := fmt.aprintf("%s/NoPlist.component", scan_dir)
	testing.expect(t, os.mkdir(no_plist) == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/Contents", no_plist)) == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/Contents/MacOS", no_plist)) == nil)

	// One valid bundle inside scan_dir should still be discovered cleanly.
	make_macos_bundle(t, fmt.aprintf("%s/Good.vst3", scan_dir))

	missing_explicit := fmt.aprintf("%s/does-not-exist", tmp)
	missing_optional := fmt.aprintf("%s/optional-missing", tmp)
	cat := plugins.scan(
		[]plugins.Root {
			{path = scan_dir, optional = false},
			{path = sym_root, optional = false},
			{path = missing_explicit, optional = false},
			{path = missing_optional, optional = true},
			{path = "", optional = false},
		},
	)

	if !testing.expect_value(t, len(cat.items), 1) {return}
	testing.expect_value(t, cat.items[0].name, "Good")

	saw_root_sym := false
	saw_root_missing := false
	saw_root_invalid := false
	sym_skipped := 0
	malformed := 0
	for d in cat.diagnostics {
		testing.expect(t, d.path != missing_optional)
		#partial switch d.kind {
		case .Root_Symlink:
			saw_root_sym = true
		case .Root_Missing:
			saw_root_missing = true
		case .Root_Invalid:
			saw_root_invalid = true
		case .Symlink_Skipped:
			sym_skipped += 1
		case .Malformed_Bundle:
			malformed += 1
		}
	}
	testing.expect(t, saw_root_sym)
	testing.expect(t, saw_root_missing)
	testing.expect(t, saw_root_invalid)
	testing.expect_value(t, sym_skipped, 2)
	testing.expect_value(t, malformed, 7)
}
