package core_tests

import "../../src/api"
import "../../src/audio"
import "../../src/model"
import "../../src/session"
import "../../src/store"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// Schema 14 and earlier lack the required head and history field.
pre_freeze_fixture :: proc(data: []byte) -> []byte {
	text, _ := strings.replace_all(string(data), `,"freezes":[],"blends":[]`, "")
	text, _ = strings.replace(text, `"schema":19`, `"schema":14`, 1)
	return transmute([]byte)text
}

// One stereo frame, payload bytes 01 02 03 04 after the Sig header.
@(private = "file")
PRINT_HASH :: "835eb1d5360ccfcfabd46954bdbcc985599c1dd713d1f61146f977c7a79a2319"

@(test)
frozen_manifest_history :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	root, err := os.mkdir_temp("", "sig-frozen-store-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	path := fmt.aprintf("%s/project.json", root)
	s := session.create("Frozen")
	s.revision = 2
	s.project.tracks = []model.Track{{id = "t", name = "Track", midi_channel = 16}}
	s.project.samples = []model.Sample{{id = "m", name = "Score", kind = model.SOUND_MIDI}}
	s.undo = []session.Snapshot{{project = s.project}}
	s.redo = []session.Snapshot{{project = s.project}}
	data, ok := store.encode(store.compress(&s))
	if !testing.expect(t, ok && store.manifest(data)) {return}
	legacy := pre_freeze_fixture(data)
	if !testing.expect(t, os.write_entire_file(path, legacy) == nil) {return}
	loaded, why := store.load(root)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, loaded.schema, session.SCHEMA)
	for p in ([3]model.Project{loaded.project, loaded.undo[0].project, loaded.redo[0].project}) {
		testing.expect(t, len(p.freezes) == 0 && p.tracks[0].midi_channel == 16)
	}
	before, read_err := os.read_entire_file(path, context.allocator)
	testing.expect(t, read_err == nil && slice.equal(before, legacy))
	// Only redo has a freeze. It is stale and bypassed with no file on
	// disk. All metadata must survive without resolving the asset.
	f := model.Frozen_Lane{"t", "m", strings.repeat("a", 64), PRINT_HASH, 1, true}
	loaded.redo[0].project.freezes = []model.Frozen_Lane{f}
	if !testing.expect_value(t, store.save(root, loaded), "") {return}
	reopened, problem := store.load(root)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect_value(t, reopened.redo[0].project.freezes[0], f)
	disk := store.compress(reopened)
	data, ok = store.encode(disk)
	canonical, marshal_err := json.marshal(disk, {})
	testing.expect(t, ok && marshal_err == nil && slice.equal(data, canonical))
	invalid := [][2]string {
		{`"schema":19`, `"schema":14`},
		{`,"freezes":[]`, ``},
		{`"freezes":[]`, `"freezes":[],"freezes":[]`},
		{`"freezes":[]`, `"freezes":null`},
		{`"frames":1`, `"frames":1.0`},
		{`"frames":1`, `"frames":"1"`},
		{`"frames":1`, `"frames":1,"path":"foreign.wav"`},
		{`,"bypassed":true`, ``},
		{`"bypassed":true`, `"bypassed":null`},
	}
	for pair in invalid {
		bad, changed := strings.replace(string(data), pair[0], pair[1], 1)
		testing.expectf(t, changed && !store.manifest(transmute([]byte)bad), "allowed %s", pair[1])
	}
	for pair in ([][2]string{{PRINT_HASH, "bad"}, {`"frames":1`, `"frames":28800001`}, {`"sample":"m"`, `"sample":"missing"`}}) {
		bad, changed := strings.replace(string(data), pair[0], pair[1], 1)
		if !testing.expect(t, changed && os.write_entire_file(path, bad) == nil) {return}
		_, invalid_row := store.load(root)
		testing.expect(t, invalid_row != "")
	}
	disk.redo[0].project.freezes = make([]model.Frozen_Lane, model.MAX_FREEZES + 1)
	excess, json_err := json.marshal(disk, {})
	testing.expect(t, json_err == nil && !store.manifest(excess))
	_, encoded := store.encode(disk)
	_, expanded := store.expand(&disk)
	testing.expect(t, !encoded && expanded != "")
}

@(test)
frozen_history_and_diff :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	root, err := os.mkdir_temp("", "sig-frozen-diff-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	s := session.create("Takes")
	s.revision = 2
	s.project.tracks = []model.Track{{id = "t", name = "Track"}, {id = "u", name = "Other"}}
	s.project.samples = []model.Sample {
		{id = "m", name = "Score", kind = model.SOUND_MIDI},
		{id = "n", name = "Other", kind = model.SOUND_MIDI},
	}
	first := model.Frozen_Lane{"t", "m", strings.repeat("a", 64), PRINT_HASH, 1, true}
	other := first
	other.track = "u"
	changed := first
	changed.bypassed = false
	added := first
	added.sample = "n"
	s.project.freezes = []model.Frozen_Lane{changed, added}
	cmds := []session.Command {
		session.Lane_Thaw{"t", "n"},
		session.Lane_Bypass{"t", "m", true},
		session.Lane_Freeze{other},
	}
	if !testing.expect_value(t, session.apply(&s, {commands = cmds}), "") {return}
	if !testing.expect_value(t, store.save(root, &s), "") {return}
	response, ok := api.call(root, "history_list", transmute([]byte)string("{}"), "cli")
	if !testing.expect(t, ok && strings.contains(string(response), `"freezes":2`)) {return}
	reply, success := api.call(root, "diff", transmute([]byte)string(`{"undo":1}`), "cli")
	if !testing.expect(t, success, string(reply)) {return}
	result, why := json.parse(reply, .JSON, true)
	if !testing.expect(t, why == nil) {return}
	items := result.(json.Object)["items"].(json.Array)
	if !testing.expect_value(t, len(items), 3) {return}
	for pair, i in ([3][2]string{{"u/m", "removed"}, {"t/m", "updated"}, {"t/n", "added"}}) {
		item := items[i].(json.Object)
		testing.expect_value(t, item["kind"].(string), "freeze")
		testing.expect_value(t, item["id"].(string), pair[0])
		testing.expect_value(t, item["change"].(string), pair[1])
	}
	testing.expect(t, !items[1].(json.Object)["after"].(json.Object)["bypassed"].(bool))
	if !testing.expect_value(t, session.travel(&s, false, 3, "undo"), "") {return}
	testing.expect(t, slice.equal(s.project.freezes, []model.Frozen_Lane{changed, added}))
	if !testing.expect_value(t, store.save(root, &s), "") {return}
	loaded, problem := store.load(root)
	if !testing.expect_value(t, problem, "") {return}
	if !testing.expect_value(t, session.travel(loaded, true, 4, "redo"), "") {return}
	testing.expect(t, slice.equal(loaded.project.freezes, []model.Frozen_Lane{first, other}))
}

@(test)
frozen_template_assets :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	tmp, err := os.mkdir_temp("", "sig-frozen-copy-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	config := fmt.aprintf("%s/config", tmp)
	src := fmt.aprintf("%s/Source.sigproj", tmp)
	dst := fmt.aprintf("%s/Copy.sigproj", tmp)
	if !testing.expect_value(t, store.create(src, "Source"), "") {return}
	s := session.create("Source")
	s.project.tracks = []model.Track{{id = "b", name = "Bass"}, {id = "a", name = "Lead"}}
	s.project.samples = []model.Sample{{id = "m", name = "Score", kind = model.SOUND_MIDI}}
	s.project.freezes = []model.Frozen_Lane {
		{"b", "m", strings.repeat("a", 64), PRINT_HASH, 1, false},
		{"a", "m", strings.repeat("b", 64), PRINT_HASH, 1, true},
	}
	if !testing.expect_value(t, store.save(src, &s), "") {return}
	asset := fmt.aprintf("assets/%s.freeze.wav", PRINT_HASH)
	source := fmt.aprintf("%s/%s", src, asset)
	dest := fmt.aprintf("%s/%s", dst, asset)
	full := fmt.aprintf("%s/templates/Full.sigtemplate", config)
	// Missing media is harmless for a setup, fatal for a full copy.
	testing.expect_value(t, api.template_save(config, src, "Setup", false), "")
	testing.expect_value(t, api.template_new(config, "Setup", dst), "")
	blank, why := store.load(dst)
	if !testing.expect_value(t, why, "") {return}
	testing.expect(t, len(blank.project.freezes) == 0 && !os.exists(dest))
	testing.expect(t, os.remove_all(dst) == nil)
	testing.expect(t, api.template_save(config, src, "Full") != "" && !os.exists(full))
	wav := make([]byte, 48)
	h := audio.header(model.FREEZE_RATE, 2, 1)
	copy(wav, h[:])
	copy(wav[44:], []byte{1, 2, 3, 4})
	if !testing.expect(t, os.write_entire_file(source, wav) == nil) {return}
	if !testing.expect_value(t, api.template_save(config, src, "Full"), "") {return}
	testing.expect_value(t, api.template_info(config, "Full").freezes, 2)
	testing.expect(t, os.remove(source) == nil)
	if !testing.expect_value(t, api.template_new(config, "Full", dst), "") {return}
	reopened, problem := store.load(dst)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect(t, slice.equal(reopened.project.freezes, s.project.freezes))
	data, read_err := os.read_entire_file(dest, context.allocator)
	testing.expect(t, read_err == nil && slice.equal(wav, data))
	template := fmt.aprintf("%s/%s", full, asset)
	when ODIN_OS != .Windows {
		testing.expect(t, os.symlink(dest, source) == nil)
		testing.expect(t, api.template_save(config, src, "Link") != "")
	}
	testing.expect(t, os.remove_all(dst) == nil)
	wav[47] = 5
	for bytes in ([2][]byte{wav, wav[:47]}) {
		testing.expect(t, os.write_entire_file(template, bytes) == nil)
		testing.expect(t, api.template_new(config, "Full", dst) != "" && !os.exists(dst))
	}
	// A well-formed WAV with the correct SHA but the wrong rate fails too.
	h = audio.header(44100, 2, 1)
	copy(wav, h[:])
	wav[47] = 4
	for &f in s.project.freezes {
		f.wav_sha256 = "ae0f449fded600ebf2dfea86876a6d2541ef3e20034e8e9aaa54077c4336ea64"
	}
	wrong := fmt.aprintf("%s/assets/%s.freeze.wav", src, s.project.freezes[0].wav_sha256)
	testing.expect(t, os.write_entire_file(wrong, wav) == nil)
	testing.expect_value(t, store.save(src, &s), "")
	testing.expect(
		t,
		api.template_save(config, src, "Bad") != "" &&
		!os.exists(fmt.aprintf("%s/templates/Bad.sigtemplate", config)),
	)
}

@(test)
frozen_unmute_respects_plan_budget :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	root, err := os.mkdir_temp("", "sig-frozen-budget-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	if !testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", root)) == nil) {return}

	s := session.create("Takes")
	p := &s.project
	p.samples = []model.Sample{{id = "m", name = "MIDI", kind = model.SOUND_MIDI, preset = "p"}}
	p.plugin_presets = []model.Plugin_Preset {
		{
			id = "p",
			name = "Tone",
			format = "clap",
			class_id = "org.test.tone",
			bytes = 96,
			sha256 = PRINT_HASH,
		},
	}
	p.patterns = []model.Pattern {
		{
			id = "a",
			name = "Phrase",
			length = 960,
			notes = []model.Note{{"n", "m", 0, 60, 90, 240, ""}},
		},
	}
	p.tracks = make([]model.Track, 4)
	p.clips = make([]model.Clip, 4)
	p.freezes = make([]model.Frozen_Lane, 4)
	for id, i in ([4]string{"a", "b", "c", "d"}) {
		p.tracks[i] = {
			id   = id,
			name = id,
		}
		p.clips[i] = {fmt.aprintf("take%d", i), id, "a", 0, false}
		h, why := model.freeze_hash(p, id, "m")
		if !testing.expect_value(t, why, "") {return}
		p.freezes[i] = {id, "m", h, strings.repeat(id, 64), model.MAX_FREEZE_FRAMES, false}
	}
	// No multi-hundred-MiB fixtures. The preflight must reject these
	// four distinct prints before opening the first WAV.
	testing.expect(t, audio.frozen_budget(p) > audio.MAX_PROJECT_WAVE)
	p.clips[0].muted = true
	testing.expect(t, audio.frozen_budget(p) < audio.MAX_PROJECT_WAVE)
	if !testing.expect_value(t, store.save(root, &s), "") {return}
	req := `{"version":1,"commands":[{"op":"clip.mute","id":"take0","value":false}]}`
	resp, ok := api.call(root, "apply", transmute([]byte)string(req), "cli")
	testing.expectf(t, !ok && strings.contains(string(resp), audio.WAVE_BUDGET_ERROR), "%s", resp)
	reloaded, why := store.load(root)
	if testing.expect_value(t, why, "") {
		testing.expect(t, reloaded.revision == s.revision && reloaded.project.clips[0].muted)
	}
}
