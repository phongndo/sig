#+build darwin, linux
package preferences_test

import pref "../../src/preferences"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
theme_posix_modes_and_symlinks :: proc(t: ^testing.T) {
	base, ok := make_temp_dir(t, "sig-theme-sec-*")
	if !ok {return}
	defer {os.remove_all(base); delete(base)}

	use_test_env()
	orig_sig, had_sig := os.lookup_env("SIG_CONFIG_HOME", context.allocator)
	defer {
		if had_sig {os.set_env("SIG_CONFIG_HOME", orig_sig)} else {os.unset_env("SIG_CONFIG_HOME")}
		delete(orig_sig)
	}

	cfg := fmt.aprintf("%s/sig-cfg", base)
	defer delete(cfg)
	os.set_env("SIG_CONFIG_HOME", cfg)

	th := pref.theme_preset(2)
	testing.expect_value(t, pref.save_theme(&th), "")

	// Verify 0700 directory and 0600 file permissions.
	ccfg := strings.clone_to_cstring(cfg)
	defer delete(ccfg)
	st: posix.stat_t
	testing.expect(
		t,
		posix.lstat(ccfg, &st) == .OK &&
		posix.S_ISDIR(st.st_mode) &&
		(st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}) == {},
	)
	tf := fmt.aprintf("%s/theme.json", cfg)
	defer delete(tf)
	ctf := strings.clone_to_cstring(tf)
	defer delete(ctf)
	testing.expect(
		t,
		posix.lstat(ctf, &st) == .OK &&
		posix.S_ISREG(st.st_mode) &&
		(st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}) == {},
	)

	// Reject symlinked theme.json on both load and save.
	other := fmt.aprintf("%s/other.json", base)
	defer delete(other)
	testing.expect(t, os.write_entire_file(other, transmute([]byte)string(`{"version":1}`)) == nil)
	testing.expect(t, os.remove(tf) == nil)
	cother := strings.clone_to_cstring(other)
	defer delete(cother)
	testing.expect(t, posix.symlink(cother, ctf) == .OK)

	_, lerr := pref.load_theme()
	testing.expect(t, lerr != "")
	testing.expect(t, pref.save_theme(&th) != "")

	// Reject symlinked config directory.
	sym_cfg := fmt.aprintf("%s/sym-cfg", base)
	defer delete(sym_cfg)
	csym := strings.clone_to_cstring(sym_cfg)
	defer delete(csym)
	testing.expect(t, posix.symlink(ccfg, csym) == .OK)
	os.set_env("SIG_CONFIG_HOME", sym_cfg)
	_, sd_err := pref.load_theme()
	testing.expect(t, sd_err != "")
	testing.expect(t, pref.save_theme(&th) != "")
}
