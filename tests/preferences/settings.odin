package preferences_test

import "../../src/files"
import "../../src/library"
import "../../src/plugins"
import pref "../../src/preferences"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
settings_validation :: proc(t: ^testing.T) {
	def := pref.settings_default()
	s, err := pref.settings_decode(
		transmute([]byte)string(
			`{"version":1,"show_guides":false,"midi_input":"🎹","clip_snap":"off"}`,
		),
	)
	testing.expect(
		t,
		err == "" && !s.show_guides && s.buffer_frames == 256 && s.preview_gain_db == -6,
	)
	testing.expect_value(t, pref.get(&s, "midi_input"), "🎹")
	testing.expect_value(t, pref.get(&s, "clip_snap"), "off")
	testing.expect_value(t, s.wheel_glide, .Normal)
	for input in ([3]string{`{"version":1,"wheel_glide":false}`, `{"version":1,"wheel_glide":""}`, `{"version":1,"wheel_glide":"fast"}`}) {
		value, bad := pref.settings_decode(transmute([]byte)input)
		testing.expect(t, bad != "" && value == def)
	}
	for input in ([]string{`{}`, `[]`, `null`, `{"version":2}`, `{"version":1,"version":1}`, `{"version":1,"unknown":false}`, `{"version":1,"buffer_frames":48}`, `{"version":1,"audio_output":"line\nfeed"}`, `{"version":1,"new_velocity":0}`, `{"version":1,"new_velocity":128}`, `{"version":1,"preview_gain_db":-61}`, `{"version":1,"preview_gain_db":1}`, `{"version":1,"new_velocity":87.5}`, `{"version":1,"show_guides":"true"}`, `{"version":1,"follow_playhead":1}`, `{"version":1,"midi_input":"a\u0000b"}`, `{"version":1,"audio_output":0}`, `{"version":1,"clip_snap":"note"}`, `{"version":1,"clip_snap":""}`, `{"version":1,"sample_library":"relative"}`, `{"version":1,"plugin_folder":"/a/../b"}`}) {
		value, bad := pref.settings_decode(transmute([]byte)input)
		testing.expectf(t, bad != "" && value == def, "accepted invalid settings %s", input)
	}
	long := strings.repeat("x", 513)
	defer delete(long)
	original := s
	for change in ([]pref.Setting_Change{{"audio_output", long}, {"midi_input", long}, {"show_guides", "yes"}, {"buffer_frames", "1_28"}, {"sample_library", "/"}, {"buffer_frames", "-0"}, {"audio_output", "bad\x00name"}, {"clip_snap", "n/a"}}) {
		why := pref.change_settings(&s, []pref.Setting_Change{{"new_velocity", "1"}, change})
		testing.expect(t, why != "" && s == original)
	}
}

@(test)
settings_storage :: proc(t: ^testing.T) {
	use_test_env()
	base, ok := make_temp_dir(t, "sig-settings-*")
	if !ok {return}
	defer {os.remove_all(base); delete(base)}
	cfg := join_path(base, "cfg")
	defer delete(cfg)
	old_cfg, had_cfg := os.lookup_env("SIG_CONFIG_HOME", context.allocator)
	old_lib, had_lib := os.lookup_env("SIG_SAMPLE_LIBRARY", context.allocator)
	old_plugs, had_plugs := os.lookup_env("SIG_PLUGIN_DIR", context.allocator)
	defer {
		if had_cfg {os.set_env("SIG_CONFIG_HOME", old_cfg)} else {os.unset_env("SIG_CONFIG_HOME")}
		if had_lib {os.set_env("SIG_SAMPLE_LIBRARY", old_lib)} else {os.unset_env("SIG_SAMPLE_LIBRARY")}
		if had_plugs {os.set_env("SIG_PLUGIN_DIR", old_plugs)} else {os.unset_env("SIG_PLUGIN_DIR")}
		delete(old_cfg); delete(old_lib); delete(old_plugs)
	}
	if !testing.expect(t, os.set_env("SIG_CONFIG_HOME", cfg) == nil) {return}
	os.unset_env("SIG_SAMPLE_LIBRARY")
	os.unset_env("SIG_PLUGIN_DIR")
	path := pref.settings_path()
	defer delete(path)
	s, why := pref.load_settings()
	testing.expect(t, why == "" && s == pref.settings_default() && !os.exists(cfg))
	changes := []pref.Setting_Change {
		{"buffer_frames", "512"},
		{"audio_output", "Studio pair"},
		{"sample_library", base},
		{"plugin_folder", cfg},
	}
	s, why = pref.patch_settings(changes)
	if !testing.expect(t, why == "" && os.exists(path), why) {return}
	testing.expect_value(t, pref.get(&s, "audio_output"), "Studio pair")
	testing.expect_value(t, s.buffer_frames, 512)
	roots, rerr := plugins.user_roots()
	defer plugins.destroy_roots(roots)
	testing.expect(t, rerr == "" && len(roots) > 1 && roots[0].path == cfg)
	root, lerr := library.user_root()
	defer delete(root)
	testing.expect(t, lerr == "" && root == base)
	{
		lock, lock_err := files.acquire(cfg)
		if !testing.expect(t, lock_err == "", lock_err) {return}
		defer files.close(lock)
		_, why = pref.patch_settings([]pref.Setting_Change{{"clip_snap", "bar"}})
		testing.expect(t, why != "")
	}
	loaded, read_error := pref.load_settings()
	testing.expect(t, read_error == "" && loaded == s)
	loaded, why = pref.patch_settings(
		[]pref.Setting_Change{{"buffer_frames", ""}, {"new_velocity", "127"}},
	)
	testing.expect(
		t,
		why == "" &&
		loaded.buffer_frames == 256 &&
		loaded.new_velocity == 127 &&
		loaded.audio_output == s.audio_output,
	)
	_, why = pref.patch_settings(
		[]pref.Setting_Change{{"new_velocity", "54"}, {"new_velocity", "44"}},
	)
	testing.expect(t, why != "")
	s, why = pref.load_settings()
	testing.expect(t, why == "" && s == loaded)
	draft := s
	_, why = pref.patch_settings(
		[]pref.Setting_Change{{"clip_snap", "step"}, {"buffer_frames", "64"}},
	)
	testing.expect_value(t, why, "")
	rejected, issue := pref.patch_settings(
		[]pref.Setting_Change{{"audio_output", "@offline"}, {"buffer_frames", "1024"}},
		&draft,
	)
	testing.expect(
		t,
		issue != "" && rejected.buffer_frames == 64 && rejected.audio_output == draft.audio_output,
	)
	latest, problem := pref.patch_settings(
		[]pref.Setting_Change{{"follow_playhead", "true"}},
		&draft,
	)
	testing.expect(
		t,
		problem == "" &&
		latest.follow_playhead &&
		latest.buffer_frames == 64 &&
		pref.get(&latest, "clip_snap") == "step",
	)
	_, why = pref.patch_settings([]pref.Setting_Change{{"clip_snap", "bar"}}, &draft)
	testing.expect(t, why != "")
	s, why = pref.load_settings()
	testing.expect(t, why == "" && s == latest)

}
