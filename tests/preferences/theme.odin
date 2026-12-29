package preferences_test

import pref "../../src/preferences"
import "core:fmt"
import "core:os"
import "core:testing"

@(test)
theme_presets_and_roundtrip :: proc(t: ^testing.T) {
	testing.expect_value(t, pref.THEME_COUNT, 5)
	expected_names := [5]string{"Studio", "Graphite", "Fjord", "Violet", "Paper"}
	for i in 0 ..< pref.THEME_COUNT {
		testing.expect_value(t, pref.theme_name(i), expected_names[i])
		p := pref.theme_preset(i)
		raw, err := pref.theme_encode(&p)
		if !testing.expect_value(t, err, "") {continue}
		defer delete(raw)
		decoded, derr := pref.theme_decode(raw)
		testing.expect_value(t, derr, "")
		testing.expect_value(t, decoded, p)
	}
	testing.expect_value(t, pref.theme_name(-1), "")
	testing.expect_value(t, pref.theme_name(pref.THEME_COUNT), "")
	testing.expect_value(t, pref.theme_preset(-1), pref.theme_default())
	testing.expect_value(t, pref.theme_preset(99), pref.theme_default())

	// Studio default matches desktop paint.odin & interface.odin values.
	def := pref.theme_default()
	testing.expect_value(t, def.bg, u32(0x0a0b0c))
	testing.expect_value(t, def.accent, u32(0xff712e))
	testing.expect_value(t, def.disabled, u32(0x52555d))
	testing.expect_value(t, def.positive, u32(0x75c6a0))
	testing.expect_value(t, def.caution, u32(0xeadd75))
	testing.expect_value(t, def.playhead, u32(0xff712e))
	testing.expect_value(t, def.tracks[0], u32(0xd69a74))
	testing.expect_value(t, def.samples[0], u32(0xe3a17d))

	// Paper is a readable light palette (light bg, dark fg, light ink on accent).
	paper := pref.theme_preset(4)
	testing.expect(t, paper.bg > 0xe0e0e0 && paper.fg < 0x303030 && paper.ink > 0xe0e0e0)
}

@(test)
theme_partial_overrides_and_encode :: proc(t: ^testing.T) {
	// Playhead-only override without explicit base applies onto Studio default.
	only_playhead := `{"version":1,"playhead":"#00E5FF"}`
	th, err := pref.theme_decode(transmute([]byte)only_playhead)
	testing.expect_value(t, err, "")
	expected := pref.theme_default()
	expected.playhead = 0x00e5ff
	testing.expect_value(t, th, expected)

	// Re-encoding emits compact base + single override field.
	raw, eerr := pref.theme_encode(&th)
	testing.expect_value(t, eerr, "")
	defer delete(raw)
	testing.expect_value(t, string(raw), `{"version":1,"base":"studio","playhead":"#00e5ff"}`)

	// Override key before base key still applies override on top of selected base.
	reordered := `{"playhead":"#112233","accent":"#445566","base":"paper","version":1}`
	th2, err2 := pref.theme_decode(transmute([]byte)reordered)
	testing.expect_value(t, err2, "")
	exp2 := pref.theme_preset(4)
	exp2.playhead = 0x112233
	exp2.accent = 0x445566
	testing.expect_value(t, th2, exp2)

	// Full tracks/samples override roundtrips cleanly.
	custom := pref.theme_preset(2)
	custom.tracks = {
		0x111111,
		0x222222,
		0x333333,
		0x444444,
		0x555555,
		0x666666,
		0x777777,
		0x888888,
	}
	custom.samples[7] = 0xabcdef
	raw3, eerr3 := pref.theme_encode(&custom)
	testing.expect_value(t, eerr3, "")
	defer delete(raw3)
	th3, derr3 := pref.theme_decode(raw3)
	testing.expect_value(t, derr3, "")
	testing.expect_value(t, th3, custom)
}

@(test)
theme_decode_and_encode_validation :: proc(t: ^testing.T) {
	bad_cases := [?]string {
		``,
		`[]`,
		`{}`,
		`{"base":"studio"}`,
		`{"version":2,"base":"studio"}`,
		`{"version":1.0,"base":"studio"}`,
		`{"version":"1","base":"studio"}`,
		`{"version":1,"version":1}`,
		`{"version":1,"ver\u0073ion":1}`,
		`{"version":1,"base":"unknown"}`,
		`{"version":1,"base":"Studio"}`,
		`{"version":1,"base":"studio","base":"paper"}`,
		`{"version":1,"unknown":"#ffffff"}`,
		`{"version":1,"playhead":"#fff"}`,
		`{"version":1,"playhead":"#11223344"}`,
		`{"version":1,"playhead":"112233"}`,
		`{"version":1,"playhead":"#zzzzzz"}`,
		`{"version":1,"playhead":123456}`,
		`{"version":1,"playhead":"#112233","playhead":"#445566"}`,
		`{"version":1,"tracks":[]}`,
		`{"version":1,"tracks":["#111111","#222222"]}`,
		`{"version":1,"tracks":["#111111","#222222","#333333","#444444","#555555","#666666","#777777","#888888","#999999"]}`,
		`{"version":1,"samples":["#111111","#222222","#333333","#444444","#555555","#666666","#777777","bad"]}`,
		`{"version":1,"base":"studio"} trailing`,
		`{"version":1,"base":"studio",}`,
	}
	for input in bad_cases {
		_, err := pref.theme_decode(transmute([]byte)input)
		testing.expectf(t, err != "", "expected error for %s", input)
	}

	// Oversized theme (> 16 KiB) rejected cleanly.
	big := make([]byte, pref.MAX_THEME_BYTES + 1)
	defer delete(big)
	prefix := `{"version":1,"base":"studio"}`
	copy(big, prefix)
	for i in len(prefix) ..< len(big) {big[i] = ' '}
	_, berr := pref.theme_decode(big)
	testing.expect(t, berr != "")

	// Out-of-range >24-bit color rejected by theme_encode without allocating.
	invalid := pref.theme_default()
	invalid.playhead = 0x1000000
	out, eerr := pref.theme_encode(&invalid)
	testing.expect(t, out == nil && eerr != "")
	out_nil, nerr := pref.theme_encode(nil)
	testing.expect(t, out_nil == nil && nerr != "")
}

@(test)
theme_save_load_missing_and_malformed :: proc(t: ^testing.T) {
	base, ok := make_temp_dir(t, "sig-theme-io-*")
	if !ok {return}
	defer {os.remove_all(base); delete(base)}

	use_test_env()
	orig_sig, had_sig := os.lookup_env("SIG_CONFIG_HOME", context.allocator)
	defer {
		if had_sig {os.set_env("SIG_CONFIG_HOME", orig_sig)} else {os.unset_env("SIG_CONFIG_HOME")}
		delete(orig_sig)
	}

	cfg := join_path(base, "cfg")
	defer delete(cfg)
	os.set_env("SIG_CONFIG_HOME", cfg)

	// theme_path is sibling to preferences.root() workspaces dir.
	tp := pref.theme_path()
	defer delete(tp)
	expected_path := join_path(cfg, "theme.json")
	defer delete(expected_path)
	testing.expect_value(t, tp, expected_path)

	// Missing directory and missing file return default theme with no error.
	t0, err0 := pref.load_theme()
	testing.expect_value(t, err0, "")
	testing.expect_value(t, t0, pref.theme_default())
	testing.expect(t, !os.exists(cfg))

	// Save custom theme atomically and reload.
	custom := pref.theme_preset(3)
	custom.playhead = 0x33ffaa
	testing.expect_value(t, pref.save_theme(&custom), "")
	testing.expect(t, !has_temp_files(cfg))
	loaded, err1 := pref.load_theme()
	testing.expect_value(t, err1, "")
	testing.expect_value(t, loaded, custom)

	// Failed save does not clobber existing valid theme.json.
	bad_t := custom
	bad_t.bg = 0xdeadbeef
	testing.expect(t, pref.save_theme(&bad_t) != "")
	still, err2 := pref.load_theme()
	testing.expect_value(t, err2, "")
	testing.expect_value(t, still, custom)

	// Malformed theme.json on disk reports an error and returns default theme.
	testing.expect(
		t,
		os.write_entire_file(
			expected_path,
			transmute([]byte)string(`{"version":1,"playhead":"bad"}`),
		) ==
		nil,
	)
	fallback, err3 := pref.load_theme()
	testing.expect(t, err3 != "")
	testing.expect_value(t, fallback, pref.theme_default())

	// Missing file in existing directory returns default with no error.
	testing.expect(t, os.remove(expected_path) == nil)
	t_again, err4 := pref.load_theme()
	testing.expect_value(t, err4, "")
	testing.expect_value(t, t_again, pref.theme_default())
	_ = fmt.tprintf
}
